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
  double lastRttMs = 0.0;
  double lastDecodeMs = 0.0;
  double lastRenderFps = 0.0;
  int _ackWindowCount = 0;
  int _ackWindowStartMs = 0;
  String activeCodec = 'jpeg';

  void recordFrameAck({int droppedDelta = 0}) {
    if (droppedDelta > 0) return;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_ackWindowStartMs == 0) {
      _ackWindowStartMs = nowMs;
      _ackWindowCount = 1;
      return;
    }
    _ackWindowCount++;
    final int elapsedMs = nowMs - _ackWindowStartMs;
    if (elapsedMs >= 1000) {
      lastRenderFps = double.parse(
        (_ackWindowCount * 1000.0 / elapsedMs).toStringAsFixed(1),
      );
      _ackWindowCount = 0;
      _ackWindowStartMs = nowMs;
    }
  }

  final Set<String> heldMouseButtons = <String>{};
  Map<String, dynamic> helloCaps = <String, dynamic>{};

  // Reusable 18-byte FrameEnvelope & 30-byte dirty-rect prefix scratch buffers
  final Uint8List _envelopeScratch = Uint8List(kFrameEnvelopeHeaderSize);
  final Uint8List _dirtyPrefixScratch =
      Uint8List(kFrameEnvelopeHeaderSize + 12);

  static const int maxTxQueueDepth = 64;
  static const int maxRxQueueDepth = 128;

  final Queue<_TxItem> _txQueue = Queue<_TxItem>();
  bool _draining = false;
  bool _closed = false;

  final Queue<Future<void> Function()> _rxQueue = Queue<Future<void> Function()>();
  bool _rxRunning = false;

  bool get isClosed => _closed || socket.readyState != WebSocket.open;
  bool get isVaultEstablished => vault != null && vault!.isEstablished;

  /// Runs inbound message handlers strictly in FIFO arrival order per session.
  void enqueueInbound(Future<void> Function() task) {
    if (_closed) return;
    if (_rxRunning || _rxQueue.isNotEmpty) {
      if (_rxQueue.length >= maxRxQueueDepth) return;
      _rxQueue.add(task);
      return;
    }
    unawaited(_drainInbound(task));
  }

  Future<void> _drainInbound(Future<void> Function() first) async {
    _rxRunning = true;
    try {
      Future<void> Function()? cur = first;
      while (cur != null && !_closed) {
        try {
          await cur();
        } catch (_) {}
        cur = (_rxQueue.isNotEmpty && !_closed) ? _rxQueue.removeFirst() : null;
      }
    } finally {
      _rxRunning = false;
    }
  }

  int nextOutboundSeq() {
    _outboundSeq++;
    if (_outboundSeq > 0x7FFFFFFE) _outboundSeq = 1;
    return _outboundSeq;
  }

  bool get _canFastPathTx => !_closed && _txQueue.isEmpty && !_draining;

  /// Enqueues an action on the single ordered TX queue so all writes execute FIFO.
  Future<int> _enqueue(FutureOr<int> Function() action) {
    if (_closed || _txQueue.length >= maxTxQueueDepth) {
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
  Future<void> sendText(String text) {
    if (_closed) return Future<void>.value();
    if (_canFastPathTx) {
      try {
        socket.add(text);
        return Future<void>.value();
      } catch (e, st) {
        return Future<void>.error(e, st);
      }
    }
    return _enqueue(() {
      if (_closed) return 0;
      socket.add(text);
      return 0;
    }).then((_) {});
  }

  /// Sends a JSON object encoded as UTF-8 text in order.
  Future<void> sendJsonText(Map<String, dynamic> obj) =>
      sendText(jsonEncode(obj));

  /// Sends raw pre-framed binary bytes in order (e.g. plaintext OP_AUTH challenge).
  Future<void> sendRawBinary(Uint8List frame) {
    if (_closed) return Future<void>.value();
    if (_canFastPathTx) {
      try {
        socket.add(frame);
        return Future<void>.value();
      } catch (e, st) {
        return Future<void>.error(e, st);
      }
    }
    return _enqueue(() {
      if (_closed) return 0;
      socket.add(frame);
      return 0;
    }).then((_) {});
  }

  int _writePacketNow(int opcode, Uint8List payloadBytes, int seq, int wireExtra) {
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
  }

  /// Atomically allocates `seq`, encrypts via AEAD if the vault is established,
  /// and writes the canonical 12B-framed packet onto the WebSocket in strict FIFO order.
  Future<int> sendPacket(
    int opcode,
    List<int> payload, {
    int seq = 0,
    int extraFlags = 0,
  }) {
    if (_closed) return Future<int>.value(0);
    final Uint8List payloadBytes =
        payload is Uint8List ? payload : Uint8List.fromList(payload);
    final int wireExtra = extraFlags & 0xFF;

    if (_canFastPathTx) {
      try {
        return Future<int>.value(_writePacketNow(opcode, payloadBytes, seq, wireExtra));
      } catch (e, st) {
        return Future<int>.error(e, st);
      }
    }
    return _enqueue(() => _writePacketNow(opcode, payloadBytes, seq, wireExtra));
  }

  int _writeFramePartsNow(
    FrameEnvelope envelope,
    Uint8List? midHeader,
    Uint8List mediaBytes,
    int wireExtra,
  ) {
    if (_closed) return 0;
    final int midLen = midHeader?.length ?? 0;
    final int hdrSeq = nextOutboundSeq();
    final CryptoVaultSession? v = vault;

    if (midLen == 0) {
      envelope.writeHeaderTo(_envelopeScratch, 0);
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
    }

    final int prefixLen = kFrameEnvelopeHeaderSize + midLen;
    final Uint8List prefix = prefixLen == _dirtyPrefixScratch.length
        ? _dirtyPrefixScratch
        : Uint8List(prefixLen);
    envelope.writeHeaderTo(prefix, 0);
    prefix.setRange(kFrameEnvelopeHeaderSize, prefixLen, midHeader!);
    if (v != null && v.isEstablished) {
      final Uint8List out = v.encryptWirePacketParts(
        BinaryOpcode.frame,
        prefix,
        mediaBytes,
        extraFlags: wireExtra,
        headerSeq: hdrSeq,
      );
      socket.add(out);
      return hdrSeq;
    }

    final int payloadLen = prefixLen + mediaBytes.length;
    final Uint8List out = Uint8List(kHeaderSize + payloadLen);
    writeHeader(
      out,
      opcode: BinaryOpcode.frame,
      payloadLength: payloadLen,
      flags: wireExtra,
      seq: hdrSeq,
    );
    out.setRange(kHeaderSize, kHeaderSize + prefixLen, prefix);
    out.setRange(kHeaderSize + prefixLen, out.length, mediaBytes);
    socket.add(out);
    return hdrSeq;
  }

  /// Zero-extra-copy hot-path TX for `OP_FRAME` with an 18-byte [FrameEnvelope]
  /// (and optional [midHeader], e.g. a 12-byte `DirtyRectTile` header).
  Future<int> sendFrameEnvelope(
    FrameEnvelope envelope,
    Uint8List mediaBytes, {
    Uint8List? midHeader,
    int extraFlags = 0,
  }) {
    if (_closed) return Future<int>.value(0);
    final int wireExtra = (ProtocolFlags.frameMeta | extraFlags) & 0xFF;
    if (_canFastPathTx) {
      try {
        return Future<int>.value(
          _writeFramePartsNow(envelope, midHeader, mediaBytes, wireExtra),
        );
      } catch (e, st) {
        return Future<int>.error(e, st);
      }
    }
    // Isolate async queued frames from caller-owned scratch tile headers.
    final Uint8List? ownedMid =
        midHeader != null ? Uint8List.fromList(midHeader) : null;
    return _enqueue(
      () => _writeFramePartsNow(envelope, ownedMid, mediaBytes, wireExtra),
    );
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
    _rxQueue.clear();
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
  }) {
    final String label = deviceLabel.isNotEmpty ? deviceLabel : 'Peer ($remoteIp)';
    return <String, dynamic>{
      'id': id,
      'sessionId': id,
      'ip': remoteIp,
      'device': label,
      'name': label,
      'connectedAt': connectedAtMs,
      'authenticated': authenticated,
      'encrypted': isVaultEstablished,
      'aead': isVaultEstablished ? 'ChaCha20-Poly1305' : 'none',
      'isTrusted': isTrusted,
      'trusted': isTrusted,
      'inputAllowed': inputAllowed,
      'inputEnabled': inputAllowed,
      'rttMs': lastRttMs,
      'decodeMs': lastDecodeMs,
      'renderFps': lastRenderFps,
      'codec': activeCodec,
    };
  }
}
