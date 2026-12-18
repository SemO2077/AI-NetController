import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../protocol/binary_protocol.dart';
import '../protocol/fragmentation_engine.dart';
import '../security/crypto_engine.dart';

typedef DecryptedFrameCallback = void Function(int seq, Uint8List plaintext);
typedef DecryptedVideoFrameCallback = void Function(DecryptedVideoFrame frame);
typedef DroppedFrameCallback = void Function(int droppedSeq);
typedef FrameDecryptErrorCallback = void Function(int seq, String reason);
typedef FrameSyncRequestCallback = void Function(int syncOpcode);
typedef VerifiedNonceCallback = void Function(int nonceSeq);
typedef CommitInboundNonceCallback = bool Function(int nonceSeq);

typedef _DecryptFrameResult = ({
  Uint8List? plaintext,
  String? errorKind,
  int nonceSeq,
  int outerFlags,
  int decryptTimeUs,
  bool isFragmentPending,
});

typedef FusedNativeResult = ({
  FusedDecodeMetadata? meta,
  Uint8List? payload,
  String? errorKind,
});

/// Checks whether [bytes] looks like a valid still JPEG (`0xFF 0xD8 ... 0xFF 0xD9`).
bool isValidJpegBytes(Uint8List bytes) {
  return bytes.length >= 4 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[bytes.length - 2] == 0xFF &&
      bytes[bytes.length - 1] == 0xD9;
}

/// Checks whether [bytes] looks like a valid WebP RIFF container (`RIFF....WEBP`).
bool isValidWebpBytes(Uint8List bytes) {
  return bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50;
}

/// Validates a decrypted `OP_FRAME` payload according to [outerFlags]:
/// - When `outerFlags & ProtocolFlags.frameMeta != 0`: validates the 18B v2 envelope
///   and dirty-rect tile bounds (if any), and validates JPEG/WebP headers on still frames.
/// - Otherwise (legacy mode): validates raw JPEG SOI/EOI markers.
///
/// Returns `null` when valid, or an error kind (`'envelope'` / `'jpeg'`) when invalid.
String? validateDecryptedFramePayload(Uint8List plaintext, int outerFlags) {
  if ((outerFlags & ProtocolFlags.frameMeta) != 0) {
    final ParsedFramePayload? parsed = parseFrameEnvelopePayload(plaintext);
    if (parsed == null) {
      return 'envelope';
    }
    if (parsed.isDirtyRects) {
      final tiles = parsed.tiles!;
      for (final tile in tiles) {
        if (parsed.codec == FrameCodec.jpeg && !isValidJpegBytes(tile.data)) {
          return 'envelope';
        }
        if (parsed.codec == FrameCodec.webp && !isValidWebpBytes(tile.data)) {
          return 'envelope';
        }
      }
      return null;
    }
    final Uint8List media = parsed.mediaBytes!;
    if (parsed.codec == FrameCodec.jpeg && !isValidJpegBytes(media)) {
      return 'envelope';
    }
    if (parsed.codec == FrameCodec.webp && !isValidWebpBytes(media)) {
      return 'envelope';
    }
    return null;
  }

  if (!isValidJpegBytes(plaintext)) {
    return 'jpeg';
  }
  return null;
}

/// Native Android BoringSSL `ChaCha20-Poly1305` + fused `MediaCodec` bridge
/// running on a background `BinaryMessenger.TaskQueue` in `VideoCryptoBridge.kt`.
///
/// Supports:
/// - Session key registration (`registerSessionKey(sessionId, key32)`) so keys
///   and `Cipher` instances are cached natively (eliminating per-frame key copy
///   and `Cipher.getInstance`).
/// - Single-call `decryptAndDecode` (`com.cst.autonomouslan/video_fused`) that
///   decrypts, parses 18B `FrameEnvelope`, scans Annex-B NALs zero-alloc, feeds
///   async `MediaCodec.Callback`, and returns only a 16-byte metadata struct.
/// - Legacy per-packet `decryptWirePacket` fallback.
/// - Graceful Dart isolate fallback when unavailable.
class NativeAeadBridge {
  static const MethodChannel _controlChannel = MethodChannel(
    'com.cst.autonomouslan/native_crypto_ctrl',
  );
  static const BasicMessageChannel<ByteData?> _dataChannel =
      BasicMessageChannel<ByteData?>(
    'com.cst.autonomouslan/native_crypto',
    BinaryCodec(),
  );
  static const BasicMessageChannel<ByteData?> _fusedChannel =
      BasicMessageChannel<ByteData?>(
    'com.cst.autonomouslan/video_fused',
    BinaryCodec(),
  );

  static bool? _supported;
  static Future<bool>? _probeFuture;
  static Uint8List _fusedReqScratch = Uint8List(65536);

  @visibleForTesting
  static Future<({Uint8List? plaintext, String? errorKind})> Function(
    Uint8List recvKey,
    Uint8List rawWirePacket,
  )? debugDecryptOverride;

  @visibleForTesting
  static Future<FusedNativeResult> Function(
    int sessionId,
    int decoderId,
    Uint8List rawWirePacket,
  )? debugFusedDecryptOverride;

  /// Probes once whether Android BoringSSL `ChaCha20-Poly1305` is available.
  static Future<bool> checkSupported() {
    if (_supported != null) {
      return Future<bool>.value(_supported!);
    }
    if (!Platform.isAndroid) {
      _supported = false;
      return Future<bool>.value(false);
    }
    return _probeFuture ??= _probeInternal();
  }

  static Future<bool> _probeInternal() async {
    try {
      final bool? res =
          await _controlChannel.invokeMethod<bool>('isChaChaSupported');
      _supported = res == true;
    } on MissingPluginException {
      _supported = false;
    } catch (_) {
      _supported = false;
    }
    return _supported!;
  }

  static Future<bool> registerSessionKey(int sessionId, Uint8List key) async {
    if (key.length != kKeySize) return false;
    if (debugFusedDecryptOverride != null) return true;
    if (!Platform.isAndroid) return false;
    try {
      final bool? ok = await _controlChannel.invokeMethod<bool>(
        'registerSessionKey',
        <String, Object>{'sessionId': sessionId, 'key': key},
      );
      return ok == true;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> unregisterSessionKey(int sessionId) async {
    if (!Platform.isAndroid) return;
    try {
      await _controlChannel.invokeMethod<bool>(
        'unregisterSessionKey',
        <String, Object>{'sessionId': sessionId},
      );
    } catch (_) {}
  }

  /// Parses a raw fused reply (`[16B metadata][optional payload]` or
  /// `[16B metadata][4B uint32 mediaBytes]` for video-only statuses).
  static FusedNativeResult parseFusedReply(ByteData? reply) {
    if (reply == null || reply.lengthInBytes < FusedDecodeMetadata.byteSize) {
      return (meta: null, payload: null, errorKind: 'fallback');
    }
    final FusedDecodeMetadata? meta = FusedDecodeMetadata.fromBytes(reply);
    if (meta == null) {
      return (meta: null, payload: null, errorKind: 'fallback');
    }
    final bool isVideoOnly = FusedDecodeStatus.isVideoOnlyStatus(meta.status);
    final int payloadLen =
        isVideoOnly ? 0 : (reply.lengthInBytes - FusedDecodeMetadata.byteSize);
    final Uint8List? payload = payloadLen > 0
        ? Uint8List.sublistView(
            reply.buffer.asUint8List(),
            reply.offsetInBytes + FusedDecodeMetadata.byteSize,
            reply.offsetInBytes + FusedDecodeMetadata.byteSize + payloadLen,
          )
        : null;
    switch (meta.status) {
      case FusedDecodeStatus.decodedOk:
      case FusedDecodeStatus.needInput:
      case FusedDecodeStatus.plaintextFrame:
      case FusedDecodeStatus.fragmentedPlaintext:
        return (meta: meta, payload: payload, errorKind: null);
      case FusedDecodeStatus.aeadFail:
        return (meta: meta, payload: null, errorKind: 'aead');
      case FusedDecodeStatus.headerError:
        return (meta: meta, payload: null, errorKind: 'header');
      case FusedDecodeStatus.codecError:
        return (meta: meta, payload: null, errorKind: 'codec');
      case FusedDecodeStatus.fallback:
      default:
        return (meta: meta, payload: null, errorKind: 'fallback');
    }
  }

  /// Single-call fused native decrypt + envelope parse + async MediaCodec feed.
  ///
  /// Wire request: `[4B sessionId][8B decoderId][rawWirePacket]`.
  /// Wire reply: `[16B FusedDecodeMetadata][optional plaintext]`.
  static Future<FusedNativeResult> decryptAndDecodeFused(
    int sessionId,
    int decoderId,
    Uint8List rawWirePacket,
  ) async {
    final override = debugFusedDecryptOverride;
    if (override != null) {
      return override(sessionId, decoderId, rawWirePacket);
    }

    const int prefixLen = 12;
    final int totalLen = prefixLen + rawWirePacket.length;
    if (_fusedReqScratch.length < totalLen) {
      int cap = _fusedReqScratch.length;
      while (cap < totalLen) {
        cap <<= 1;
      }
      _fusedReqScratch = Uint8List(cap);
    }
    final ByteData hdr = ByteData.sublistView(_fusedReqScratch, 0, prefixLen);
    hdr.setInt32(0, sessionId, Endian.big);
    hdr.setInt32(4, (decoderId >>> 32) & 0xFFFFFFFF, Endian.big);
    hdr.setInt32(8, decoderId & 0xFFFFFFFF, Endian.big);
    _fusedReqScratch.setRange(prefixLen, totalLen, rawWirePacket);

    try {
      final ByteData? reply = await _fusedChannel.send(
        ByteData.sublistView(_fusedReqScratch, 0, totalLen),
      );
      return parseFusedReply(reply);
    } on MissingPluginException {
      return (meta: null, payload: null, errorKind: 'fallback');
    } catch (_) {
      return (meta: null, payload: null, errorKind: 'fallback');
    }
  }

  /// Legacy decrypts a canonical encrypted wire packet via native BoringSSL.
  ///
  /// Wire request buffer: `[32B recvKey][rawWirePacket]`.
  /// Wire response buffer: `[1B status (0=ok, 1=aead_fail, 2=unsupported)][plaintext...]`.
  static Future<({Uint8List? plaintext, String? errorKind})> decryptWirePacket(
    Uint8List recvKey,
    Uint8List rawWirePacket,
  ) async {
    final override = debugDecryptOverride;
    if (override != null) {
      return override(recvKey, rawWirePacket);
    }
    final Uint8List req = Uint8List(kKeySize + rawWirePacket.length);
    req.setRange(0, kKeySize, recvKey);
    req.setRange(kKeySize, req.length, rawWirePacket);
    try {
      final ByteData? reply = await _dataChannel.send(ByteData.sublistView(req));
      if (reply == null || reply.lengthInBytes < 1) {
        return (plaintext: null, errorKind: 'fallback');
      }
      final int status = reply.getUint8(0);
      if (status == 0) {
        final int ptLen = reply.lengthInBytes - 1;
        final Uint8List out = Uint8List(ptLen);
        if (ptLen > 0) {
          out.setRange(
            0,
            ptLen,
            reply.buffer.asUint8List(
              reply.offsetInBytes + 1,
              ptLen,
            ),
          );
        }
        return (plaintext: out, errorKind: null);
      }
      if (status == 1) {
        return (plaintext: null, errorKind: 'aead');
      }
      return (plaintext: null, errorKind: 'fallback');
    } on MissingPluginException {
      _supported = false;
      return (plaintext: null, errorKind: 'fallback');
    } catch (_) {
      return (plaintext: null, errorKind: 'fallback');
    }
  }
}

/// Shared wire-frame AEAD decryption + fragment reassembly + v2/legacy validation.
_DecryptFrameResult _decryptAndValidateWireFrame(
  Uint8List rawWirePacket,
  Uint8List recvKey,
  ChaCha20Poly1305Cipher cipher, {
  PacketReassembler? reassembler,
}) {
  if (rawWirePacket.length < kHeaderSize + kNonceSize + kTagSize) {
    return (
      plaintext: null,
      errorKind: 'header',
      nonceSeq: 0,
      outerFlags: 0,
      decryptTimeUs: 0,
      isFragmentPending: false,
    );
  }

  final ProtocolHeader? header = parseHeader(rawWirePacket);
  if (header == null ||
      rawWirePacket.length != kHeaderSize + header.payloadLength ||
      header.opcode != BinaryOpcode.frame ||
      (header.flags & ProtocolFlags.encrypted) == 0 ||
      header.payloadLength < kNonceSize + kTagSize) {
    return (
      plaintext: null,
      errorKind: 'header',
      nonceSeq: 0,
      outerFlags: 0,
      decryptTimeUs: 0,
      isFragmentPending: false,
    );
  }

  final Uint8List aad = Uint8List.sublistView(rawWirePacket, 0, kHeaderSize);
  final Uint8List nonce =
      Uint8List.sublistView(rawWirePacket, kHeaderSize, kHeaderSize + kNonceSize);
  final parsedNonce = parseAndValidateNonceEpoch(nonce);
  if (parsedNonce == null) {
    return (
      plaintext: null,
      errorKind: 'header',
      nonceSeq: 0,
      outerFlags: header.flags,
      decryptTimeUs: 0,
      isFragmentPending: false,
    );
  }
  final int nonceSeq = parsedNonce.seq;
  final Uint8List ctAndTag =
      Uint8List.sublistView(rawWirePacket, kHeaderSize + kNonceSize);

  final Stopwatch sw = Stopwatch()..start();
  final Uint8List? plaintext =
      cipher.decrypt(recvKey, nonce, ctAndTag, aad: aad);
  sw.stop();
  final int decryptUs = sw.elapsedMicroseconds;
  if (plaintext == null) {
    return (
      plaintext: null,
      errorKind: 'aead',
      nonceSeq: nonceSeq,
      outerFlags: header.flags,
      decryptTimeUs: decryptUs,
      isFragmentPending: false,
    );
  }

  Uint8List finalPlaintext = plaintext;
  int finalFlags = header.flags;
  if ((header.flags & ProtocolFlags.isFragmented) != 0) {
    if (reassembler == null) {
      return (
        plaintext: null,
        errorKind: 'header',
        nonceSeq: nonceSeq,
        outerFlags: header.flags,
        decryptTimeUs: decryptUs,
        isFragmentPending: false,
      );
    }
    final ProtocolPacket? completed = reassembler.ingestPacket(
      header.opcode,
      header.flags & ~ProtocolFlags.encrypted,
      header.seq,
      plaintext,
    );
    if (completed == null) {
      return (
        plaintext: null,
        errorKind: null,
        nonceSeq: nonceSeq,
        outerFlags: header.flags,
        decryptTimeUs: decryptUs,
        isFragmentPending: true,
      );
    }
    finalPlaintext = completed.payload;
    finalFlags = completed.flags;
  }

  final String? validationError =
      validateDecryptedFramePayload(finalPlaintext, finalFlags);
  if (validationError != null) {
    return (
      plaintext: null,
      errorKind: validationError,
      nonceSeq: nonceSeq,
      outerFlags: finalFlags,
      decryptTimeUs: decryptUs,
      isFragmentPending: false,
    );
  }

  return (
    plaintext: finalPlaintext,
    errorKind: null,
    nonceSeq: nonceSeq,
    outerFlags: finalFlags,
    decryptTimeUs: decryptUs,
    isFragmentPending: false,
  );
}

void _frameDecryptWorkerEntry((SendPort, TransferableTypedData) initArgs) {
  final SendPort replyPort = initArgs.$1;
  final Uint8List sessionKey = initArgs.$2.materialize().asUint8List();
  final ChaCha20Poly1305Cipher cipher = ChaCha20Poly1305Cipher();
  final PacketReassembler reassembler = PacketReassembler();
  final StreamSubscription<int> syncSub =
      reassembler.onFrameSyncRequested.listen((int syncOpcode) {
    replyPort.send(('frameSync', syncOpcode));
  });
  final ReceivePort commandPort = ReceivePort();

  replyPort.send(commandPort.sendPort);

  commandPort.listen((dynamic message) {
    if (message == null) {
      unawaited(syncSub.cancel());
      reassembler.dispose();
      zeroize(sessionKey);
      cipher.dispose();
      commandPort.close();
      Isolate.exit();
    }

    if (message is (int, TransferableTypedData)) {
      final int seq = message.$1;
      final Uint8List rawWirePacket = message.$2.materialize().asUint8List();
      final _DecryptFrameResult result = _decryptAndValidateWireFrame(
        rawWirePacket,
        sessionKey,
        cipher,
        reassembler: reassembler,
      );
      if (result.isFragmentPending) {
        replyPort.send(('fragPending', seq, result.nonceSeq));
      } else if (result.plaintext != null) {
        final TransferableTypedData outTtd =
            TransferableTypedData.fromList(<TypedData>[result.plaintext!]);
        replyPort.send((
          'ok',
          seq,
          result.nonceSeq,
          result.outerFlags,
          result.decryptTimeUs,
          outTtd,
        ));
      } else {
        replyPort.send((
          'err',
          seq,
          result.nonceSeq,
          result.errorKind ?? 'aead',
        ));
      }
    }
  });
}

/// Persistent off-thread `OP_FRAME` ChaCha20-Poly1305 decrypt + Protocol v2 /
/// legacy JPEG validator + fragmented `OP_FRAME` reassembler.
///
/// Uses a 1-slot latest-frame-wins overwrite queue for unfragmented frames so
/// stale video frames never accumulate latency, plus a bounded FIFO for
/// fragmented frame chunks so sub-MTU fragments never get torn by overwrite.
/// On Android API 28+, prefers fused native BoringSSL + MediaCodec decoding
/// (`VideoCryptoBridge.kt`) when available, falling back cleanly to the Dart
/// `TransferableTypedData` worker isolate or synchronous fallback.
class FrameDecryptIsolate {
  static const int _maxPendingFragments = 128;
  static const int _maxPendingInterFrames = 4;
  static int _nextSessionId = 1;

  final DecryptedFrameCallback? onFrameDecrypted;
  final DecryptedVideoFrameCallback? onFrameReady;
  final DroppedFrameCallback? onFrameDropped;
  final FrameDecryptErrorCallback? onDecryptError;
  final FrameSyncRequestCallback? onFrameSyncRequested;
  final VerifiedNonceCallback? onVerifiedNonce;
  final CommitInboundNonceCallback? commitInboundNonce;

  final int _sessionId = _nextSessionId++;
  final Uint8List _fallbackKey;
  final ChaCha20Poly1305Cipher _fallbackCipher = ChaCha20Poly1305Cipher();
  final PacketReassembler _localReassembler = PacketReassembler();
  final Completer<void> _readyCompleter = Completer<void>();
  final Stopwatch _monotonicClock = Stopwatch()..start();

  StreamSubscription<int>? _localSyncSub;
  ReceivePort? _mainReceivePort;
  StreamSubscription<dynamic>? _mainSub;
  ReceivePort? _exitReceivePort;
  StreamSubscription<dynamic>? _exitSub;
  Isolate? _isolate;
  SendPort? _workerSendPort;

  bool _disposed = false;
  bool _isolateUnavailable = false;
  bool _useNativeAead = false;
  bool _useFusedNative = false;
  int _fusedDecoderId = 0;
  bool _isBusy = false;

  int? _inflightSeq;
  int? _inflightNonceSeq;
  final ListQueue<({Uint8List raw, int seq, int nonceSeq})> _pendingUnfragQueue =
      ListQueue<({Uint8List raw, int seq, int nonceSeq})>();
  final ListQueue<({Uint8List raw, int seq, int nonceSeq})> _pendingFragments =
      ListQueue<({Uint8List raw, int seq, int nonceSeq})>();
  bool _interFrameMode = false;
  int _droppedSinceLastDelivery = 0;
  int _lastVerifiedNonceSeq = 0;

  FrameDecryptIsolate({
    required Uint8List recvKey,
    this.onFrameDecrypted,
    this.onFrameReady,
    this.onFrameDropped,
    this.onDecryptError,
    this.onFrameSyncRequested,
    this.onVerifiedNonce,
    this.commitInboundNonce,
    bool enableIsolate = true,
  }) : _fallbackKey = Uint8List.fromList(recvKey) {
    if (recvKey.length != kKeySize) {
      zeroize(_fallbackKey);
      throw ArgumentError.value(
        recvKey.length,
        'recvKey',
        'FrameDecryptIsolate requires a 32-byte recv key',
      );
    }

    _localSyncSub = _localReassembler.onFrameSyncRequested.listen((int op) {
      if (!_disposed) {
        onFrameSyncRequested?.call(op);
      }
    });

    if (enableIsolate) {
      unawaited(_initWorker());
    } else {
      _isolateUnavailable = true;
      if (!_readyCompleter.isCompleted) {
        _readyCompleter.complete();
      }
    }
  }

  /// Resolves once the background worker / native crypto bridge is ready.
  Future<void> get ready => _readyCompleter.future;

  bool get isIsolateReady =>
      !_disposed && (_useNativeAead || (!_isolateUnavailable && _workerSendPort != null));

  bool get isNativeAeadActive => _useNativeAead;
  bool get isFusedNativeActive => _useFusedNative;
  int get fusedDecoderId => _fusedDecoderId;
  int get sessionId => _sessionId;

  bool get isBusy => _isBusy;

  bool get isDisposed => _disposed;

  /// The 64-bit nonce sequence number of the most recently AEAD-verified frame.
  int get lastVerifiedNonceSeq => _lastVerifiedNonceSeq;

  /// Current queued frame count waiting for decryption.
  int get pendingQueueDepth =>
      _pendingUnfragQueue.length + (_pendingFragments.isNotEmpty ? 1 : 0);

  /// Whether the bounded FIFO is preserving inter-frame packets (H.264/HEVC/dirty-rect)
  /// instead of latest-frame-wins still replacement.
  bool get isInterFrameQueueMode => _interFrameMode || _fusedDecoderId > 0;

  /// Explicitly hints whether incoming encrypted frames belong to an inter-frame
  /// codec (H.264/HEVC/dirty-rects) so the queue preserves order up to depth 4.
  void setInterFrameMode(bool enabled) {
    _interFrameMode = enabled;
  }

  /// Binds an active native `MediaCodec` decoder ID so H.264/HEVC frames take
  /// the single-hop fused `decryptAndDecode` fast path directly to GPU Surface.
  void setFusedDecoderId(int? decoderId) {
    _fusedDecoderId = (decoderId != null && decoderId > 0) ? decoderId : 0;
    if (_fusedDecoderId > 0) {
      _interFrameMode = true;
    }
  }

  @visibleForTesting
  void forceNativeAeadForTest({bool enabled = true, bool fused = false}) {
    _useNativeAead = enabled;
    _useFusedNative = enabled && fused;
    if (enabled && !_readyCompleter.isCompleted) {
      _readyCompleter.complete();
    }
  }

  Future<void> _initWorker() async {
    if (Platform.isAndroid && await NativeAeadBridge.checkSupported()) {
      if (_disposed) return;
      _useFusedNative = await NativeAeadBridge.registerSessionKey(
        _sessionId,
        _fallbackKey,
      );
      if (_disposed) return;
      _useNativeAead = true;
      if (!_readyCompleter.isCompleted) {
        _readyCompleter.complete();
      }
      return;
    }
    await _spawnIsolate();
  }

  Future<void> _spawnIsolate() async {
    try {
      final ReceivePort receivePort = ReceivePort();
      final ReceivePort exitPort = ReceivePort();
      _mainReceivePort = receivePort;
      _mainSub = receivePort.listen(_handleWorkerMessage);
      _exitReceivePort = exitPort;
      _exitSub = exitPort.listen(_handleWorkerExit);

      final TransferableTypedData keyTransfer =
          TransferableTypedData.fromList(<TypedData>[
        Uint8List.fromList(_fallbackKey),
      ]);

      final Isolate isolate = await Isolate.spawn(
        _frameDecryptWorkerEntry,
        (receivePort.sendPort, keyTransfer),
        onExit: exitPort.sendPort,
        debugName: 'FrameDecryptWorker',
      );

      if (_disposed) {
        isolate.kill(priority: Isolate.immediate);
        return;
      }
      _isolate = isolate;
    } catch (e) {
      debugPrint('[FrameDecryptIsolate] Isolate unavailable, using sync fallback: $e');
      _isolateUnavailable = true;
      unawaited(_mainSub?.cancel());
      _mainSub = null;
      _mainReceivePort?.close();
      _mainReceivePort = null;
      unawaited(_exitSub?.cancel());
      _exitSub = null;
      _exitReceivePort?.close();
      _exitReceivePort = null;
      if (!_readyCompleter.isCompleted) {
        _readyCompleter.complete();
      }
    }
  }

  void _handleWorkerExit(dynamic _) {
    if (_disposed) return;
    debugPrint('[FrameDecryptIsolate] Worker exited unexpectedly; switching to sync fallback.');
    final int? droppedInflightSeq = _inflightSeq;
    _isolateUnavailable = true;
    _workerSendPort = null;
    _isolate = null;
    _isBusy = false;
    _inflightSeq = null;
    unawaited(_mainSub?.cancel());
    _mainSub = null;
    _mainReceivePort?.close();
    _mainReceivePort = null;
    unawaited(_exitSub?.cancel());
    _exitSub = null;
    _exitReceivePort?.close();
    _exitReceivePort = null;
    if (!_readyCompleter.isCompleted) {
      _readyCompleter.complete();
    }
    if (droppedInflightSeq != null && !_disposed) {
      try {
        onFrameDropped?.call(droppedInflightSeq);
      } catch (e) {
        debugPrint('[FrameDecryptIsolate] onFrameDropped error on exit: $e');
      }
    }
    while (_pendingFragments.isNotEmpty && !_disposed) {
      final frag = _pendingFragments.removeFirst();
      _decryptSynchronously(frag.raw, frag.seq);
    }
    while (_pendingUnfragQueue.isNotEmpty && !_disposed) {
      final pkt = _pendingUnfragQueue.removeFirst();
      _decryptSynchronously(pkt.raw, pkt.seq);
    }
  }

  bool _commitVerifiedNonce(int nonceSeq) {
    _lastVerifiedNonceSeq = nonceSeq;
    final commit = commitInboundNonce;
    if (commit != null) {
      return nonceSeq > 0 && commit(nonceSeq);
    }
    onVerifiedNonce?.call(nonceSeq);
    return true;
  }

  void _emitSuccess({
    required int seq,
    required int nonceSeq,
    required int outerFlags,
    required int decryptTimeUs,
    required Uint8List plaintext,
  }) {
    if (!_commitVerifiedNonce(nonceSeq)) {
      return;
    }
    final int droppedDelta = _droppedSinceLastDelivery;
    _droppedSinceLastDelivery = 0;
    final int qDepth = pendingQueueDepth;

    if (onFrameReady != null) {
      final ParsedFramePayload? parsed = (outerFlags & ProtocolFlags.frameMeta) != 0
          ? parseFrameEnvelopePayload(plaintext)
          : null;
      if (parsed != null) {
        _interFrameMode = parsed.codec == FrameCodec.h264AnnexB ||
            parsed.codec == FrameCodec.hevcAnnexB ||
            parsed.isDirtyRects;
      } else {
        _interFrameMode = false;
      }
      onFrameReady!.call(
        DecryptedVideoFrame(
          seq: seq,
          outerFlags: outerFlags,
          plaintext: plaintext,
          parsed: parsed,
          decryptTimeUs: decryptTimeUs,
          queueDepth: qDepth,
          droppedDelta: droppedDelta,
          receivedAtUs: _monotonicClock.elapsedMicroseconds,
          mediaByteCount: parsed?.mediaBytes?.length ?? plaintext.length,
        ),
      );
    }
    onFrameDecrypted?.call(seq, plaintext);
  }

  void _emitNativeDecodedSuccess({
    required int seq,
    required int nonceSeq,
    required FusedDecodeMetadata meta,
    bool codecError = false,
    bool needInput = false,
  }) {
    if (!_commitVerifiedNonce(nonceSeq)) {
      return;
    }
    final int droppedDelta = _droppedSinceLastDelivery;
    _droppedSinceLastDelivery = 0;
    final int qDepth = pendingQueueDepth;
    _interFrameMode = meta.codecId == FrameCodec.h264AnnexB ||
        meta.codecId == FrameCodec.hevcAnnexB ||
        ((meta.frameFlags & FrameFlags.dirtyRects) != 0);

    if (meta.needKeyframe) {
      onFrameSyncRequested?.call(BinaryOpcode.frameSync);
    }

    onFrameReady?.call(
      DecryptedVideoFrame(
        seq: seq,
        outerFlags: meta.outerFlags,
        plaintext: Uint8List(0),
        decryptTimeUs: meta.elapsedUs,
        queueDepth: qDepth,
        droppedDelta: droppedDelta,
        receivedAtUs: _monotonicClock.elapsedMicroseconds,
        mediaByteCount: meta.mediaBytes,
        isNativeDecoded: true,
        nativeTextureId: meta.textureId >= 0 ? meta.textureId : null,
        nativeWidth: meta.width,
        nativeHeight: meta.height,
        nativeRendered: meta.rendered,
        nativeCodecId: meta.codecId,
        nativeFrameFlags: meta.frameFlags,
        nativeCodecError: codecError,
        nativeNeedInput: needInput,
        nativeNeedKeyframe: meta.needKeyframe,
      ),
    );
  }

  void _emitError({
    required int seq,
    required int nonceSeq,
    required String reason,
  }) {
    if (reason == 'jpeg' || reason == 'envelope') {
      _commitVerifiedNonce(nonceSeq);
    }
    onDecryptError?.call(seq, reason);
  }

  void _pumpNextPending() {
    if (_disposed || _isBusy) return;
    if (_pendingFragments.isNotEmpty) {
      final next = _pendingFragments.removeFirst();
      _isBusy = true;
      _inflightSeq = next.seq;
      _inflightNonceSeq = next.nonceSeq;
      _dispatchJob(next.raw, next.seq, next.nonceSeq);
      return;
    }
    if (_pendingUnfragQueue.isNotEmpty) {
      final next = _pendingUnfragQueue.removeFirst();
      _isBusy = true;
      _inflightSeq = next.seq;
      _inflightNonceSeq = next.nonceSeq;
      _dispatchJob(next.raw, next.seq, next.nonceSeq);
    }
  }

  void _handleWorkerMessage(dynamic msg) {
    if (_disposed) {
      if (msg is SendPort) {
        try {
          msg.send(null);
        } catch (_) {}
      }
      return;
    }

    if (msg is SendPort) {
      _workerSendPort = msg;
      if (!_readyCompleter.isCompleted) {
        _readyCompleter.complete();
      }
      _pumpNextPending();
      return;
    }

    if (msg is (String, int) && msg.$1 == 'frameSync') {
      onFrameSyncRequested?.call(msg.$2);
      return;
    }

    _isBusy = false;
    _inflightSeq = null;
    _inflightNonceSeq = null;

    try {
      if (msg is (String, int, int) && msg.$1 == 'fragPending') {
        final int nonceSeq = msg.$3;
        if (nonceSeq > 0) {
          _commitVerifiedNonce(nonceSeq);
        }
      } else if (msg is (String, int, int, int, int, TransferableTypedData) &&
          msg.$1 == 'ok') {
        final int seq = msg.$2;
        final int nonceSeq = msg.$3;
        final int outerFlags = msg.$4;
        final int decryptUs = msg.$5;
        final Uint8List plaintext = msg.$6.materialize().asUint8List();
        _emitSuccess(
          seq: seq,
          nonceSeq: nonceSeq,
          outerFlags: outerFlags,
          decryptTimeUs: decryptUs,
          plaintext: plaintext,
        );
      } else if (msg is (String, int, int, String) && msg.$1 == 'err') {
        _emitError(seq: msg.$2, nonceSeq: msg.$3, reason: msg.$4);
      }
    } catch (e) {
      debugPrint('[FrameDecryptIsolate] Frame callback error: $e');
    } finally {
      _pumpNextPending();
    }
  }

  static int _extractNonceSeq(Uint8List rawWirePacket) {
    if (rawWirePacket.length < kHeaderSize + kNonceSize) return 0;
    return (rawWirePacket[kHeaderSize + 4] << 56) |
        (rawWirePacket[kHeaderSize + 5] << 48) |
        (rawWirePacket[kHeaderSize + 6] << 40) |
        (rawWirePacket[kHeaderSize + 7] << 32) |
        (rawWirePacket[kHeaderSize + 8] << 24) |
        (rawWirePacket[kHeaderSize + 9] << 16) |
        (rawWirePacket[kHeaderSize + 10] << 8) |
        rawWirePacket[kHeaderSize + 11];
  }

  void _dispatchJob(Uint8List rawWirePacket, int seq, int nonceSeq) {
    if (_useNativeAead) {
      unawaited(_runNativeDecrypt(rawWirePacket, seq, nonceSeq));
      return;
    }
    _dispatchToWorker(rawWirePacket, seq);
  }

  Future<void> _runNativeDecrypt(
    Uint8List rawWirePacket,
    int seq,
    int nonceSeq,
  ) async {
    final Stopwatch sw = Stopwatch()..start();
    final ProtocolHeader? header = parseHeader(rawWirePacket);
    if (header == null ||
        rawWirePacket.length != kHeaderSize + header.payloadLength ||
        header.opcode != BinaryOpcode.frame ||
        (header.flags & ProtocolFlags.encrypted) == 0 ||
        header.payloadLength < kNonceSize + kTagSize) {
      _finishNativeJob(() {
        _emitError(seq: seq, nonceSeq: 0, reason: 'header');
      });
      return;
    }

    final Uint8List nonce =
        Uint8List.sublistView(rawWirePacket, kHeaderSize, kHeaderSize + kNonceSize);
    if (parseAndValidateNonceEpoch(nonce) == null) {
      _finishNativeJob(() {
        _emitError(seq: seq, nonceSeq: 0, reason: 'header');
      });
      return;
    }

    if (_useFusedNative || NativeAeadBridge.debugFusedDecryptOverride != null) {
      final fused = await NativeAeadBridge.decryptAndDecodeFused(
        _sessionId,
        _fusedDecoderId,
        rawWirePacket,
      );
      sw.stop();
      if (_disposed) return;

      if (fused.errorKind == 'fallback') {
        _fallbackFromNativeToDartWorker(rawWirePacket, seq);
        return;
      }
      final FusedDecodeMetadata? meta = fused.meta;
      if (meta == null) {
        _finishNativeJob(() {
          _emitError(seq: seq, nonceSeq: nonceSeq, reason: fused.errorKind ?? 'aead');
        });
        return;
      }
      if (meta.status == FusedDecodeStatus.decodedOk) {
        _finishNativeJob(() {
          _emitNativeDecodedSuccess(
            seq: seq,
            nonceSeq: nonceSeq,
            meta: meta,
          );
        });
        return;
      }
      if (meta.status == FusedDecodeStatus.needInput) {
        _finishNativeJob(() {
          _emitNativeDecodedSuccess(
            seq: seq,
            nonceSeq: nonceSeq,
            meta: meta,
            needInput: true,
          );
        });
        return;
      }
      if (meta.status == FusedDecodeStatus.codecError) {
        _finishNativeJob(() {
          _emitNativeDecodedSuccess(
            seq: seq,
            nonceSeq: nonceSeq,
            meta: meta,
            codecError: true,
          );
        });
        return;
      }
      if (fused.errorKind != null) {
        _finishNativeJob(() {
          _emitError(seq: seq, nonceSeq: nonceSeq, reason: fused.errorKind!);
        });
        return;
      }

      Uint8List finalPlaintext = fused.payload ?? Uint8List(0);
      int finalFlags = meta.outerFlags;
      if (meta.status == FusedDecodeStatus.fragmentedPlaintext) {
        final ProtocolPacket? completed = _localReassembler.ingestPacket(
          header.opcode,
          header.flags & ~ProtocolFlags.encrypted,
          header.seq,
          finalPlaintext,
        );
        if (completed == null) {
          _finishNativeJob(() {
            if (nonceSeq > 0) {
              _commitVerifiedNonce(nonceSeq);
            }
          });
          return;
        }
        finalPlaintext = completed.payload;
        finalFlags = completed.flags;
      }

      final String? validationError =
          validateDecryptedFramePayload(finalPlaintext, finalFlags);
      _finishNativeJob(() {
        if (validationError != null) {
          _emitError(seq: seq, nonceSeq: nonceSeq, reason: validationError);
        } else {
          _emitSuccess(
            seq: seq,
            nonceSeq: nonceSeq,
            outerFlags: finalFlags,
            decryptTimeUs: meta.elapsedUs > 0 ? meta.elapsedUs : sw.elapsedMicroseconds,
            plaintext: finalPlaintext,
          );
        }
      });
      return;
    }

    final nativeRes =
        await NativeAeadBridge.decryptWirePacket(_fallbackKey, rawWirePacket);
    sw.stop();
    if (_disposed) return;

    if (nativeRes.errorKind == 'fallback') {
      _fallbackFromNativeToDartWorker(rawWirePacket, seq);
      return;
    }

    if (nativeRes.plaintext == null) {
      _finishNativeJob(() {
        _emitError(
          seq: seq,
          nonceSeq: nonceSeq,
          reason: nativeRes.errorKind ?? 'aead',
        );
      });
      return;
    }

    Uint8List finalPlaintext = nativeRes.plaintext!;
    int finalFlags = header.flags;
    if ((header.flags & ProtocolFlags.isFragmented) != 0) {
      final ProtocolPacket? completed = _localReassembler.ingestPacket(
        header.opcode,
        header.flags & ~ProtocolFlags.encrypted,
        header.seq,
        finalPlaintext,
      );
      if (completed == null) {
        _finishNativeJob(() {
          if (nonceSeq > 0) {
            _commitVerifiedNonce(nonceSeq);
          }
        });
        return;
      }
      finalPlaintext = completed.payload;
      finalFlags = completed.flags;
    }

    final String? validationError =
        validateDecryptedFramePayload(finalPlaintext, finalFlags);
    _finishNativeJob(() {
      if (validationError != null) {
        _emitError(seq: seq, nonceSeq: nonceSeq, reason: validationError);
      } else {
        _emitSuccess(
          seq: seq,
          nonceSeq: nonceSeq,
          outerFlags: finalFlags,
          decryptTimeUs: sw.elapsedMicroseconds,
          plaintext: finalPlaintext,
        );
      }
    });
  }

  void _fallbackFromNativeToDartWorker(Uint8List rawWirePacket, int seq) {
    // Native AEAD failed/unavailable: spawn Dart worker BEFORE pumping queued
    // frames so _dispatchToWorker never deadlocks on _workerSendPort == null.
    _useNativeAead = false;
    _useFusedNative = false;
    if (!_isolateUnavailable && _workerSendPort == null && _isolate == null) {
      unawaited(_spawnIsolate());
    }
    final _DecryptFrameResult syncRes = _decryptAndValidateWireFrame(
      rawWirePacket,
      _fallbackKey,
      _fallbackCipher,
      reassembler: _localReassembler,
    );
    _finishNativeJob(() {
      if (syncRes.isFragmentPending) {
        if (syncRes.nonceSeq > 0) {
          _commitVerifiedNonce(syncRes.nonceSeq);
        }
      } else if (syncRes.plaintext != null) {
        _emitSuccess(
          seq: seq,
          nonceSeq: syncRes.nonceSeq,
          outerFlags: syncRes.outerFlags,
          decryptTimeUs: syncRes.decryptTimeUs,
          plaintext: syncRes.plaintext!,
        );
      } else {
        _emitError(
          seq: seq,
          nonceSeq: syncRes.nonceSeq,
          reason: syncRes.errorKind ?? 'aead',
        );
      }
    });
  }

  void _finishNativeJob(VoidCallback deliver) {
    if (_disposed) return;
    _isBusy = false;
    _inflightSeq = null;
    _inflightNonceSeq = null;
    try {
      deliver();
    } catch (e) {
      debugPrint('[FrameDecryptIsolate] Native frame callback error: $e');
    } finally {
      _pumpNextPending();
    }
  }

  void _dispatchToWorker(Uint8List rawWirePacket, int seq) {
    final SendPort? port = _workerSendPort;
    if (_disposed) return;
    if (port == null) {
      // Worker isolate still booting (e.g. immediately after native AEAD fallback);
      // clear _isBusy and decrypt synchronously so the pipeline never stalls.
      _isBusy = false;
      _inflightSeq = null;
      _inflightNonceSeq = null;
      _decryptSynchronously(rawWirePacket, seq);
      _pumpNextPending();
      return;
    }
    final TransferableTypedData packetTtd =
        TransferableTypedData.fromList(<TypedData>[rawWirePacket]);
    port.send((seq, packetTtd));
  }

  void _decryptSynchronously(Uint8List rawWirePacket, int seq) {
    final _DecryptFrameResult result = _decryptAndValidateWireFrame(
      rawWirePacket,
      _fallbackKey,
      _fallbackCipher,
      reassembler: _localReassembler,
    );
    if (_disposed) return;

    if (result.isFragmentPending) {
      if (result.nonceSeq > 0) {
        _commitVerifiedNonce(result.nonceSeq);
      }
      return;
    }

    if (result.plaintext != null) {
      _emitSuccess(
        seq: seq,
        nonceSeq: result.nonceSeq,
        outerFlags: result.outerFlags,
        decryptTimeUs: result.decryptTimeUs,
        plaintext: result.plaintext!,
      );
    } else {
      _emitError(
        seq: seq,
        nonceSeq: result.nonceSeq,
        reason: result.errorKind ?? 'aead',
      );
    }
  }

  /// Enqueues an encrypted `OP_FRAME` wire packet for decryption.
  ///
  /// - Unfragmented packets use a 1-slot latest-frame-wins overwrite queue and
  ///   notify [onFrameDropped] when an older pending frame is superseded.
  /// - Fragmented packets are queued in order (bounded FIFO) so sub-MTU chunks
  ///   are decrypted and reassembled off the UI thread without tearing.
  void enqueueEncryptedFrame(Uint8List rawWirePacket, int seq) {
    if (_disposed) return;

    if (!isIsolateReady) {
      _decryptSynchronously(rawWirePacket, seq);
      return;
    }

    final int nonceSeq = _extractNonceSeq(rawWirePacket);
    if (nonceSeq > 0 &&
        (nonceSeq == _inflightNonceSeq ||
            _pendingUnfragQueue.any((f) => f.nonceSeq == nonceSeq) ||
            _pendingFragments.any((f) => f.nonceSeq == nonceSeq))) {
      // Duplicate packet with identical nonceSeq already in-flight or queued.
      return;
    }
    final bool isFragmented = rawWirePacket.length >= kHeaderSize &&
        (rawWirePacket[3] & ProtocolFlags.isFragmented) != 0;

    if (!_isBusy) {
      _isBusy = true;
      _inflightSeq = seq;
      _inflightNonceSeq = nonceSeq;
      _dispatchJob(rawWirePacket, seq, nonceSeq);
      return;
    }

    if (isFragmented) {
      if (_pendingFragments.length >= _maxPendingFragments) {
        // Drop oldest stale fragment burst and ask host for a clean keyframe
        final dropped = _pendingFragments.removeFirst();
        _droppedSinceLastDelivery++;
        onFrameDropped?.call(dropped.seq);
        onFrameSyncRequested?.call(BinaryOpcode.frameSync);
      }
      _pendingFragments.add((raw: rawWirePacket, seq: seq, nonceSeq: nonceSeq));
      return;
    }

    if (isInterFrameQueueMode) {
      // Bounded FIFO (depth 4) preserves IDR + P-frame + dirty-rect ordering.
      // When full, drop the oldest queued inter-frame packet and request a keyframe.
      if (_pendingUnfragQueue.length >= _maxPendingInterFrames) {
        final dropped = _pendingUnfragQueue.removeFirst();
        _droppedSinceLastDelivery++;
        onFrameDropped?.call(dropped.seq);
        onFrameSyncRequested?.call(BinaryOpcode.frameSync);
      }
      _pendingUnfragQueue.add((raw: rawWirePacket, seq: seq, nonceSeq: nonceSeq));
      return;
    }

    // Full JPEG/WebP still mode: latest-frame-wins (1-slot overwrite).
    while (_pendingUnfragQueue.isNotEmpty) {
      final dropped = _pendingUnfragQueue.removeFirst();
      _droppedSinceLastDelivery++;
      onFrameDropped?.call(dropped.seq);
    }
    _pendingUnfragQueue.add((raw: rawWirePacket, seq: seq, nonceSeq: nonceSeq));
  }

  /// Stops the background isolate immediately and zeroizes all key material.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _isBusy = false;
    _pendingUnfragQueue.clear();
    _pendingFragments.clear();
    _inflightSeq = null;
    _inflightNonceSeq = null;

    if (_useFusedNative) {
      _useFusedNative = false;
      unawaited(NativeAeadBridge.unregisterSessionKey(_sessionId));
    }

    unawaited(_localSyncSub?.cancel());
    _localSyncSub = null;
    _localReassembler.dispose();

    final SendPort? port = _workerSendPort;
    _workerSendPort = null;
    if (port != null) {
      try {
        port.send(null);
      } catch (_) {}
    } else {
      _isolate?.kill(priority: Isolate.immediate);
    }
    _isolate = null;

    unawaited(_mainSub?.cancel());
    _mainSub = null;
    _mainReceivePort?.close();
    _mainReceivePort = null;
    unawaited(_exitSub?.cancel());
    _exitSub = null;
    _exitReceivePort?.close();
    _exitReceivePort = null;

    zeroize(_fallbackKey);
    _fallbackCipher.dispose();

    if (!_readyCompleter.isCompleted) {
      _readyCompleter.complete();
    }
  }
}
