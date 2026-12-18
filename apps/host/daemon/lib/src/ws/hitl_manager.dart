/// Host-side Human-in-the-Loop (HITL) approval queue with privilege separation.
///
/// Supports:
///  - Local operator approval via `GET /api/hitl/pending` + `POST /api/hitl/resolve` (#43/#44)
///  - Cryptographically signed remote approval ONLY via the distinct host-only `hitlSecret`
///    (NEVER the client-held `pairing_token`), disabled entirely in `strict`/`zero_trust` modes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:ainet_core/crypto.dart' show constantTimeEquals;
import 'package:crypto/crypto.dart' as crypto_pkg;

class PendingHitlRequest {
  PendingHitlRequest({
    required this.approvalId,
    required this.challengeNonce,
    required this.command,
    required this.reason,
    required this.sessionId,
    required this.createdAtSec,
    required this.expiresAtSec,
    required this.completer,
    this.timer,
  });

  final String approvalId;
  final String challengeNonce;
  final String command;
  final String reason;
  final String? sessionId;
  final int createdAtSec;
  final int expiresAtSec;
  final Completer<bool> completer;
  Timer? timer;

  void cancelTimer() {
    timer?.cancel();
    timer = null;
  }

  Map<String, dynamic> toPublicJson() => <String, dynamic>{
        'approvalId': approvalId,
        'command': command,
        'reason': reason,
        'createdAt': createdAtSec,
        'expiresAt': expiresAtSec,
      };
}

class HitlManager {
  static const int maxPending = 64;

  HitlManager({
    required this.hitlSecret,
    this.defaultTimeout = const Duration(seconds: 30),
    Random? random,
  }) : _rng = random ?? Random.secure();

  final String hitlSecret;
  final Duration defaultTimeout;
  final Random _rng;
  final Map<String, PendingHitlRequest> _pending =
      <String, PendingHitlRequest>{};

  void _evictExpiredOrOldest() {
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final List<String> expired = _pending.entries
        .where((MapEntry<String, PendingHitlRequest> e) =>
            e.value.completer.isCompleted || nowSec > e.value.expiresAtSec)
        .map((MapEntry<String, PendingHitlRequest> e) => e.key)
        .toList();
    for (final String id in expired) {
      final PendingHitlRequest? r = _pending.remove(id);
      r?.cancelTimer();
      if (r != null && !r.completer.isCompleted) r.completer.complete(false);
    }
    while (_pending.length >= maxPending) {
      final PendingHitlRequest? oldest = _pending.remove(_pending.keys.first);
      oldest?.cancelTimer();
      if (oldest != null && !oldest.completer.isCompleted) {
        oldest.completer.complete(false);
      }
    }
  }

  String _randomHex(int bytes) {
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < bytes; i++) {
      sb.write(_rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Creates a new pending HITL challenge. Caller awaits [request.completer.future].
  PendingHitlRequest createChallenge({
    required String command,
    required String reason,
    String? sessionId,
    Duration? timeout,
  }) {
    _evictExpiredOrOldest();
    final Duration ttl = timeout ?? defaultTimeout;
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final String approvalId = _randomHex(12);
    final String challengeNonce = _randomHex(16);
    final Completer<bool> completer = Completer<bool>();
    final PendingHitlRequest req = PendingHitlRequest(
      approvalId: approvalId,
      challengeNonce: challengeNonce,
      command: command,
      reason: reason,
      sessionId: sessionId,
      createdAtSec: nowSec,
      expiresAtSec: nowSec + ttl.inSeconds,
      completer: completer,
    );
    _pending[approvalId] = req;

    req.timer = Timer(ttl, () {
      final PendingHitlRequest? existing = _pending.remove(approvalId);
      existing?.cancelTimer();
      if (existing != null && !existing.completer.isCompleted) {
        existing.completer.complete(false);
      }
    });

    return req;
  }

  /// Lists currently active (non-expired) pending HITL requests for local operator UI.
  List<Map<String, dynamic>> listPendingJson() {
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final List<String> expired = <String>[];
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    for (final PendingHitlRequest req in _pending.values) {
      if (req.completer.isCompleted || nowSec > req.expiresAtSec) {
        expired.add(req.approvalId);
      } else {
        out.add(req.toPublicJson());
      }
    }
    for (final String id in expired) {
      final PendingHitlRequest? r = _pending.remove(id);
      r?.cancelTimer();
      if (r != null && !r.completer.isCompleted) r.completer.complete(false);
    }
    return out;
  }

  /// Trusted local host resolution (called by `POST /api/hitl/resolve` or local UI).
  /// Returns `true` if found and resolved, `false` if unknown/expired.
  bool resolveLocal(String approvalId, {required bool approved}) {
    final PendingHitlRequest? req = _pending.remove(approvalId);
    if (req == null) return false;
    req.cancelTimer();
    if (req.completer.isCompleted) return false;
    req.completer.complete(approved);
    return true;
  }

  /// Remote WS `OP_HITL` resolution with strict session binding & separate `hitlSecret` HMAC.
  /// Never accepts the pairing token. Returns error message if rejected, or `null` if accepted/denied cleanly.
  String? resolveRemote({
    required String approvalId,
    required bool approved,
    required String providedSignatureHex,
    required String securityProfile,
    String? sessionId,
  }) {
    final PendingHitlRequest? req = _pending[approvalId];
    if (req == null || req.completer.isCompleted) return null;
    if (sessionId != null &&
        req.sessionId != null &&
        req.sessionId != sessionId) {
      return 'Cross-session HITL approval blocked';
    }
    if (!approved) {
      _pending.remove(approvalId);
      req.cancelTimer();
      req.completer.complete(false);
      return null;
    }
    if (securityProfile == 'strict' || securityProfile == 'zero_trust') {
      return 'Host is in $securityProfile mode: approve this command directly on the PC desktop prompt.';
    }

    final List<int> proofMsg =
        utf8.encode('${req.approvalId}:${req.challengeNonce}:${req.command}');
    final crypto_pkg.Hmac hmac =
        crypto_pkg.Hmac(crypto_pkg.sha256, utf8.encode(hitlSecret));
    final String expectedHex = hmac.convert(proofMsg).toString().toLowerCase();
    final bool sigOk = providedSignatureHex.isNotEmpty &&
        constantTimeEquals(
          utf8.encode(providedSignatureHex.trim().toLowerCase()),
          utf8.encode(expectedHex),
        );
    if (!sigOk) {
      return 'HITL requires local host operator approval or a valid distinct HITL authority signature.';
    }

    _pending.remove(approvalId);
    req.cancelTimer();
    req.completer.complete(true);
    return null;
  }

  /// Denies and removes all pending requests belonging to a disconnected session.
  void cancelForSession(String sessionId) {
    final List<String> toCancel = _pending.entries
        .where((MapEntry<String, PendingHitlRequest> e) =>
            e.value.sessionId == sessionId)
        .map((MapEntry<String, PendingHitlRequest> e) => e.key)
        .toList();
    for (final String id in toCancel) {
      final PendingHitlRequest? r = _pending.remove(id);
      r?.cancelTimer();
      if (r != null && !r.completer.isCompleted) r.completer.complete(false);
    }
  }

  void cancelAll() {
    for (final PendingHitlRequest r in List<PendingHitlRequest>.from(_pending.values)) {
      r.cancelTimer();
      if (!r.completer.isCompleted) r.completer.complete(false);
    }
    _pending.clear();
  }
}
