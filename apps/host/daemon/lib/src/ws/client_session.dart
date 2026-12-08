/// Per-client WebSocket session with ONE strictly ordered TX queue.
///
/// Guarantees monotonic `tx_seq` allocation, AEAD nonce progression, and wire
/// transmission order (tx_seq = N+1 can NEVER overtake tx_seq = N).
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';

class PendingPairState {
  PendingPairState({
    required this.pairKey,
    required this.aad,
    required this.clientNonce,
    required this.hostNonce,
    required this.issuedAtMs,
  });

  final Uint8List pairKey;
  final Uint8List aad;
  final Uint8List clientNonce;
  final Uint8List hostNonce;
  final int issuedAtMs;

  void scrub() {
    zeroBytes(pairKey);
  }
}

class _TxItem {
  _TxItem(this.execute, this.completer);
  final FutureOr<int> Function() execute;
  final Completer<int> completer;
}

/// Encapsulates all state and outbound framing for a single connected peer.
class ClientSession {
  ClientSession({
    required this.id,
    required this.remoteIp,
    required this.remotePort,
    required this.socket,
    required this.authNonce,
    required this.authNonceIssuedAtMs,
  }) : connectedAtMs = DateTime.now().millisecondsSinceEpoch;

  final String id;
  final String remoteIp;
  final int remotePort;
  final WebSocket socket;
  final int connectedAtMs;

  Uint8List? authNonce;
  int authNonceIssuedAtMs;

  bool authenticated = false;
  String deviceLabel = '';
  String? clientSecret;
  PendingPairState? pendingPair;
  CryptoVaultSession? vault;
  final SlidingWindowReplayGuard replayGuard = SlidingWindowReplayGuard();

  bool streamPaused = false;
  bool needsKeyframe = true;
  bool explicitSyncRequested = false;
  int _outboundSeq = 0;

  final Set<String> heldMouseButtons = <String>{};
  Map<String, dynamic> helloCaps = <String, dynamic>{};

  // Reusable 18-byte FrameEnvelope scratch header (eliminates per-frame allocs)
  final Uint8List _envelopeScratch = Uint8List(kFrameEnvelopeHeaderSize);

  // Single strictly-ordered TX queue per client
  final Queue<_TxItem> _txQueue = Queue<_TxItem>();
  bool _draining = false;
  bool _closed = false;

  bool get isClosed => _closed || socket.readyState != WebSocket.open;
  bool get isVaultEstablished => vault != null && vault!.isEstablished;

  int nextOutboundSeq() {
    _outboundSeq++;
    if (_outboundSeq > 0x7FFFFFFE) _outboundSeq = 1;
    return _outboundSeq;
  }

  /// Enqueues an action on the single ordered TX queue so all writes execute FIFO.
  Future<int> _enqueue(FutureOr<int> Function() action) {
    if (_closed) {
      return Future<int>.value(0);
    }
    final Completer<int> c = Completer<int>();
    _txQueue.add(_TxItem(action, c));
    if (!_draining) {
      unawaited(_drainQueue());
    }
    return c.future;
  }

  Future<void> _drainQueue() async {
    _draining = true;
    try {
      while (_txQueue.isNotEmpty) {
        final _TxItem item = _txQueue.removeFirst();
        if (_closed) {
          if (!item.completer.isCompleted) item.completer.complete(0);
          continue;
        }
        try {
          final int seq = await item.execute();
          if (!item.completer.isCompleted) item.completer.complete(seq);
        } catch (e, st) {
          if (!item.completer.isCompleted) item.completer.completeError(e, st);
        }
      }
    } finally {
      _draining = false;
    }
  }

  /// Sends a raw text JSON frame in order.
  Future<void> sendText(String text) async {
    await _enqueue(() {
      if (_closed) return 0;
      socket.add(text);
      return 0;
    });
  }

  /// Sends a JSON object encoded as UTF-8 text in order.
  Future<void> sendJsonText(Map<String, dynamic> obj) =>
      sendText(jsonEncode(obj));

  /// Sends raw pre-framed binary bytes in order (e.g. plaintext OP_AUTH challenge).
  Future<void> sendRawBinary(Uint8List frame) async {
    await _enqueue(() {
      if (_closed) return 0;
      socket.add(frame);
      return 0;
    });
  }

  /// Atomically allocates `seq`, encrypts via AEAD if the vault is established,
  /// and writes the canonical 12B-framed packet onto the WebSocket in strict FIFO order.
  Future<int> sendPacket(
    int opcode,
    List<int> payload, {
    int seq = 0,
    int extraFlags = 0,
  }) {
    final Uint8List payloadBytes =
        payload is Uint8List ? payload : Uint8List.fromList(payload);
    final int wireExtra = extraFlags & 0xFF;

    return _enqueue(() {
      if (_closed) return 0;
      final CryptoVaultSession? v = vault;
      if (v != null && v.isEstablished) {
        final int hdrSeq = seq > 0
            ? seq
            : ((opcode == BinaryOpcode.auth || opcode == BinaryOpcode.ping)
                ? 0
                : nextOutboundSeq());
        final Uint8List out = v.encryptWirePacketWithHeaderSeq(
          opcode,
          payloadBytes,
          extraFlags: wireExtra,
          headerSeq: hdrSeq,
        );
        socket.add(out);
        return hdrSeq > 0 ? hdrSeq : v.txSeq;
      }

      int outSeq = seq;
      if (outSeq <= 0 &&
          opcode != BinaryOpcode.auth &&
          opcode != BinaryOpcode.ping) {
        outSeq = nextOutboundSeq();
      }
      final Uint8List packet = packPacket(
        opcode,
        payloadBytes,
        flags: wireExtra,
        seq: outSeq,
      );
      socket.add(packet);
      return outSeq;
    });
  }

  /// Zero-extra-copy hot-path TX for `OP_FRAME` with an 18-byte [FrameEnvelope].
  ///
  /// Writes the 18-byte envelope into a session scratch buffer and encrypts
  /// `(envelope, mediaBytes)` directly into the single outbound wire packet
  /// without allocating an intermediate `packFrameEnvelope` buffer.
  Future<int> sendFrameEnvelope(
    FrameEnvelope envelope,
    Uint8List mediaBytes, {
    int extraFlags = 0,
  }) {
    final int wireExtra = (ProtocolFlags.frameMeta | extraFlags) & 0xFF;
    return _enqueue(() {
      if (_closed) return 0;
      envelope.writeHeaderTo(_envelopeScratch, 0);
      final int hdrSeq = nextOutboundSeq();
      final CryptoVaultSession? v = vault;
      if (v != null && v.isEstablished) {
        final Uint8List out = v.encryptWirePacketParts(
          BinaryOpcode.frame,
          _envelopeScratch,
          mediaBytes,
          extraFlags: wireExtra,
          headerSeq: hdrSeq,
        );
        socket.add(out);
        return hdrSeq;
      }

      final int payloadLen = kFrameEnvelopeHeaderSize + mediaBytes.length;
      final Uint8List out = Uint8List(kHeaderSize + payloadLen);
      writeHeader(
        out,
        opcode: BinaryOpcode.frame,
        payloadLength: payloadLen,
        flags: wireExtra,
        seq: hdrSeq,
      );
      out.setRange(
        kHeaderSize,
        kHeaderSize + kFrameEnvelopeHeaderSize,
        _envelopeScratch,
      );
      out.setRange(
        kHeaderSize + kFrameEnvelopeHeaderSize,
        out.length,
        mediaBytes,
      );
      socket.add(out);
      return hdrSeq;
    });
  }

  Future<void> sendError(String message) async {
    try {
      await sendPacket(BinaryOpcode.error, utf8.encode(message));
    } catch (_) {}
  }

  /// Closes the WebSocket cleanly and zeroes all cryptographic session keys.
  Future<void> close([int code = WebSocketStatus.normalClosure, String reason = '']) async {
    if (_closed) return;
    _closed = true;
    while (_txQueue.isNotEmpty) {
      final _TxItem item = _txQueue.removeFirst();
      if (!item.completer.isCompleted) item.completer.complete(0);
    }
    pendingPair?.scrub();
    pendingPair = null;
    vault?.close();
    vault = null;
    try {
      await socket.close(code, reason);
    } catch (_) {}
  }

  Map<String, dynamic> toClientJson({
    bool isTrusted = false,
    bool inputAllowed = true,
  }) =>
      <String, dynamic>{
        'id': id,
        'ip': remoteIp,
        'device': deviceLabel.isNotEmpty ? deviceLabel : 'Peer ($remoteIp)',
        'connectedAt': connectedAtMs,
        'authenticated': authenticated,
        'encrypted': isVaultEstablished,
        'isTrusted': isTrusted,
        'inputAllowed': inputAllowed,
      };
}
