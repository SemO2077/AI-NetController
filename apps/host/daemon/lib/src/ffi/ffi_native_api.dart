/// `dart:ffi` implementation of [NativeApi] over `ainet_native.dll` (ABI v1).
///
/// Each [FfiCaptureSession] owns a persistent background worker isolate with
/// pre-allocated native output buffers and `TransferableTypedData` zero-copy
/// return paths so 60/120fps capture never pays per-frame isolate-spawn or
/// `calloc` churn. Long-running `execSandboxed` calls run in `Isolate.run`.
/// Native thread callbacks (`clipboardWatchStart`, `trayStart`) use
/// `NativeCallable.listener` for safe cross-thread marshaling into Dart.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart' show AeadBackend, ChaCha20Poly1305;
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../native/native_api.dart';
import 'ainet_native_bindings.dart';
import 'native_aead_backend.dart';

const int _kCmdEncode = 1;
const int _kCmdDirtyJpeg = 2;
const int _kCmdThumb = 3;
const int _kCmdStop = 4;
const int _kCmdReconfigure = 5;
const int _kCmdSetBitrate = 6;
const int _kCmdRequestKeyframe = 7;

class FfiCaptureSession implements CaptureSession {
  FfiCaptureSession(this._api, this._dllPath, this._handle);

  final FfiNativeApi _api;
  final String _dllPath;
  Pointer<AinetCaptureSession> _handle;
  bool _destroyed = false;
  int _inFlight = 0;
  bool _destroyPending = false;
  bool _stopSent = false;
  Completer<void>? _destroyCompleter;

  ReceivePort? _replyPort;
  ReceivePort? _errorPort;
  ReceivePort? _exitPort;
  Completer<SendPort>? _readyCompleter;
  SendPort? _workerPort;
  Future<SendPort>? _workerFuture;
  int _nextReqId = 1;
  final Map<int, Completer<Object?>> _pending = <int, Completer<Object?>>{};
  bool _workerStopped = false;
  bool _workerCrashed = false;
  String? _lastWorkerError;

  @override
  bool get isDestroyed => _destroyed || _workerCrashed;

  bool get isWorkerCrashed => _workerCrashed;
  String? get lastWorkerError => _lastWorkerError;

  void _checkAlive() {
    if (_destroyed || _handle == nullptr) {
      throw NativeException(NativeStatus.invalidArg, 'CaptureSession is destroyed');
    }
    if (_workerCrashed) {
      throw NativeException(
        NativeStatus.internal,
        _lastWorkerError ?? 'Capture worker isolate crashed',
      );
    }
  }

  void _completeDestroyWaiters() {
    final Completer<void>? dc = _destroyCompleter;
    if (dc != null && !dc.isCompleted) {
      dc.complete();
    }
  }

  void _failWorkerAndCleanup(Object error) {
    final bool wasIntentional = _stopSent || _destroyPending || _destroyed;
    _workerStopped = true;
    if (!wasIntentional) {
      _workerCrashed = true;
      _lastWorkerError = error.toString();
    }
    _workerPort = null;
    _workerFuture = null;
    _replyPort?.close();
    _replyPort = null;
    _errorPort?.close();
    _errorPort = null;
    _exitPort?.close();
    _exitPort = null;
    final Completer<SendPort>? rc = _readyCompleter;
    _readyCompleter = null;
    if (rc != null && !rc.isCompleted) {
      rc.completeError(error);
    }
    if (_pending.isNotEmpty) {
      final List<Completer<Object?>> inflight =
          List<Completer<Object?>>.from(_pending.values);
      _pending.clear();
      for (final Completer<Object?> c in inflight) {
        if (!c.isCompleted) {
          c.completeError(error);
        }
      }
    }
    _finalizeDestroyIfReady(workerGone: true);
  }

  Future<SendPort> _ensureWorker() {
    if (_destroyed) {
      return Future<SendPort>.error(
        NativeException(NativeStatus.invalidArg, 'CaptureSession is destroyed'),
      );
    }
    if (_workerCrashed) {
      return Future<SendPort>.error(
        NativeException(
          NativeStatus.internal,
          _lastWorkerError ?? 'Capture worker isolate crashed',
        ),
      );
    }
    if (_workerPort != null) return Future<SendPort>.value(_workerPort!);
    if (_workerFuture != null) return _workerFuture!;

    final ReceivePort port = ReceivePort();
    final ReceivePort errPort = ReceivePort();
    final ReceivePort exitPort = ReceivePort();
    _replyPort = port;
    _errorPort = errPort;
    _exitPort = exitPort;
    _workerStopped = false;
    final Completer<SendPort> ready = Completer<SendPort>();
    _readyCompleter = ready;

    port.listen((Object? msg) {
      if (msg is SendPort) {
        _workerPort = msg;
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      if (msg is (int, Object?)) {
        final (int id, Object? payload) = msg;
        if (id == -1) {
          // Worker has already invoked captureDestroy(session) on its MTA thread.
          _handle = nullptr;
          _workerStopped = true;
          _replyPort?.close();
          _replyPort = null;
          _errorPort?.close();
          _errorPort = null;
          _exitPort?.close();
          _exitPort = null;
          _workerPort = null;
          _workerFuture = null;
          _completeDestroyWaiters();
          return;
        }
        final Completer<Object?>? c = _pending.remove(id);
        c?.complete(payload);
      }
    });

    errPort.listen((Object? errMsg) {
      _failWorkerAndCleanup(
        NativeException(NativeStatus.internal, 'Capture worker isolate error: $errMsg'),
      );
    });
    exitPort.listen((Object? _) {
      if (!_workerStopped) {
        _failWorkerAndCleanup(
          NativeException(NativeStatus.internal, 'Capture worker isolate exited unexpectedly'),
        );
      }
    });

    final String dllPath = _dllPath;
    final int handleAddr = _handle.address;
    final SendPort mainSend = port.sendPort;
    _workerFuture = Isolate.spawn(
      _captureWorkerEntry,
      (mainSend, dllPath, handleAddr),
      onError: errPort.sendPort,
      onExit: exitPort.sendPort,
      errorsAreFatal: true,
      debugName: 'ainet_capture_worker',
    ).then((_) => ready.future).catchError((Object e, StackTrace st) {
      _failWorkerAndCleanup(e);
      return Future<SendPort>.error(e, st);
    });
    return _workerFuture!;
  }

  void _finalizeDestroyIfReady({bool workerGone = false}) {
    if (!_destroyPending) return;
    if (_handle == nullptr) {
      _completeDestroyWaiters();
      return;
    }
    if (_inFlight != 0 && !workerGone) return;
    if (!workerGone && _workerPort != null && !_workerStopped) {
      if (!_stopSent) {
        _stopSent = true;
        _workerPort!.send((_kCmdStop, -1));
      }
      return;
    }
    if (!workerGone && _workerFuture != null && _workerPort == null && !_workerStopped) {
      return;
    }
    // Worker never started or exited unexpectedly; destroy handle directly.
    final Pointer<AinetCaptureSession> ptr = _handle;
    _handle = nullptr;
    try {
      _api._bindings.captureDestroy(ptr);
    } catch (_) {}
    _completeDestroyWaiters();
  }

  @override
  Future<EncodedPacket?> encodeNext({int timeoutMs = 100}) async {
    _checkAlive();
    _inFlight++;
    try {
      final SendPort worker = await _ensureWorker();
      if (_destroyed) {
        return null;
      }
      final int id = _nextReqId++;
      final Completer<Object?> c = Completer<Object?>();
      _pending[id] = c;
      worker.send((_kCmdEncode, id, timeoutMs));
      final ({
        int status,
        String error,
        int width,
        int height,
        bool isKeyframe,
        int codec,
        bool isHardware,
        bool pointerVisible,
        int pointerX,
        int pointerY,
        int timestampUs,
        String backendName,
        TransferableTypedData? data,
      }) res = await c.future as ({
        int status,
        String error,
        int width,
        int height,
        bool isKeyframe,
        int codec,
        bool isHardware,
        bool pointerVisible,
        int pointerX,
        int pointerY,
        int timestampUs,
        String backendName,
        TransferableTypedData? data,
      });

      if (res.status == NativeStatus.timeout || res.status == NativeStatus.needMore) {
        return null;
      }
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
      final Uint8List bytes = res.data != null
          ? res.data!.materialize().asUint8List()
          : Uint8List(0);
      return EncodedPacket(
        data: bytes,
        width: res.width,
        height: res.height,
        isKeyframe: res.isKeyframe,
        codec: res.codec,
        isHardware: res.isHardware,
        pointerVisible: res.pointerVisible,
        pointerX: res.pointerX,
        pointerY: res.pointerY,
        timestampUs: res.timestampUs,
        backendName: res.backendName,
      );
    } finally {
      _inFlight--;
      _finalizeDestroyIfReady();
    }
  }

  @override
  Future<DirtyJpeg?> dirtyJpeg({
    int timeoutMs = 100,
    int quality = 70,
    int maxDirtyRects = 64,
  }) async {
    _checkAlive();
    _inFlight++;
    try {
      final SendPort worker = await _ensureWorker();
      if (_destroyed) {
        return null;
      }
      final int id = _nextReqId++;
      final Completer<Object?> c = Completer<Object?>();
      _pending[id] = c;
      worker.send((_kCmdDirtyJpeg, id, timeoutMs, quality, maxDirtyRects));
      final ({
        int status,
        String error,
        int frameWidth,
        int frameHeight,
        List<DirtyRect> rects,
        bool isFullFrame,
        bool pointerVisible,
        int pointerX,
        int pointerY,
        int timestampUs,
        TransferableTypedData? jpeg,
      }) res = await c.future as ({
        int status,
        String error,
        int frameWidth,
        int frameHeight,
        List<DirtyRect> rects,
        bool isFullFrame,
        bool pointerVisible,
        int pointerX,
        int pointerY,
        int timestampUs,
        TransferableTypedData? jpeg,
      });

      if (res.status == NativeStatus.timeout || res.status == NativeStatus.needMore) {
        return null;
      }
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
      final Uint8List jpegBytes = res.jpeg != null
          ? res.jpeg!.materialize().asUint8List()
          : Uint8List(0);
      return DirtyJpeg(
        jpeg: jpegBytes,
        frameWidth: res.frameWidth,
        frameHeight: res.frameHeight,
        rects: res.rects,
        isFullFrame: res.isFullFrame,
        pointerVisible: res.pointerVisible,
        pointerX: res.pointerX,
        pointerY: res.pointerY,
        timestampUs: res.timestampUs,
      );
    } finally {
      _inFlight--;
      _finalizeDestroyIfReady();
    }
  }

  @override
  Future<BgraThumbnail?> grabThumbnailBgra({
    int timeoutMs = 200,
    int maxBytes = 8 * 1024 * 1024,
  }) async {
    _checkAlive();
    _inFlight++;
    try {
      final SendPort worker = await _ensureWorker();
      if (_destroyed) {
        return null;
      }
      final int id = _nextReqId++;
      final Completer<Object?> c = Completer<Object?>();
      _pending[id] = c;
      worker.send((_kCmdThumb, id, timeoutMs, maxBytes));
      final ({
        int status,
        String error,
        int width,
        int height,
        int stride,
        TransferableTypedData? bgra,
      }) res = await c.future as ({
        int status,
        String error,
        int width,
        int height,
        int stride,
        TransferableTypedData? bgra,
      });

      if (res.status == NativeStatus.timeout) {
        return null;
      }
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
      final Uint8List bgraBytes = res.bgra != null
          ? res.bgra!.materialize().asUint8List()
          : Uint8List(0);
      return BgraThumbnail(bgraBytes, res.width, res.height, res.stride);
    } finally {
      _inFlight--;
      _finalizeDestroyIfReady();
    }
  }

  @override
  void reconfigure(CaptureConfig config) {
    _checkAlive();
    unawaited(reconfigureAsync(config).catchError((Object e) {
      _lastWorkerError = e.toString();
    }));
  }

  @override
  Future<void> reconfigureAsync(CaptureConfig config) async {
    _checkAlive();
    _inFlight++;
    try {
      final SendPort worker = await _ensureWorker();
      if (_destroyed) return;
      final int id = _nextReqId++;
      final Completer<Object?> c = Completer<Object?>();
      _pending[id] = c;
      worker.send((
        _kCmdReconfigure,
        id,
        config.monitorIndex,
        config.targetWidth,
        config.targetHeight,
        config.fps,
        config.bitrateBps,
        config.gopSize,
        config.codec,
        config.preferHardware,
        config.compositeCursor,
      ));
      final ({int status, String error}) res =
          await c.future as ({int status, String error});
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
    } finally {
      _inFlight--;
      _finalizeDestroyIfReady();
    }
  }

  @override
  void setBitrate(int bitrateBps) {
    _checkAlive();
    final SendPort? wp = _workerPort;
    if (wp != null && !_workerStopped) {
      wp.send((_kCmdSetBitrate, 0, bitrateBps));
      return;
    }
    unawaited(_ensureWorker().then(
      (SendPort worker) {
        if (!_destroyed) worker.send((_kCmdSetBitrate, 0, bitrateBps));
      },
      onError: (_) {},
    ));
  }

  @override
  void requestKeyframe() {
    _checkAlive();
    final SendPort? wp = _workerPort;
    if (wp != null && !_workerStopped) {
      wp.send((_kCmdRequestKeyframe, 0));
      return;
    }
    unawaited(_ensureWorker().then(
      (SendPort worker) {
        if (!_destroyed) worker.send((_kCmdRequestKeyframe, 0));
      },
      onError: (_) {},
    ));
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _destroyPending = true;
    _destroyCompleter ??= Completer<void>();
    _api._sessions.remove(this);
    if (_workerFuture != null && _workerPort == null) {
      _workerFuture!.then((_) => _finalizeDestroyIfReady(), onError: (_) {
        _finalizeDestroyIfReady(workerGone: true);
      });
      return;
    }
    _finalizeDestroyIfReady();
  }

  @override
  Future<void> destroyAsync() async {
    destroy();
    final Completer<void>? dc = _destroyCompleter;
    if (dc != null && !dc.isCompleted) {
      await dc.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    }
  }
}

void _fillCaptureConfig(AinetCaptureConfig dst, CaptureConfig src) {
  dst.monitorIndex = src.monitorIndex;
  dst.targetWidth = src.targetWidth;
  dst.targetHeight = src.targetHeight;
  dst.fps = src.fps;
  dst.bitrateBps = src.bitrateBps;
  dst.gopSize = src.gopSize;
  dst.codec = src.codec;
  dst.preferHardware = src.preferHardware ? 1 : 0;
  dst.compositeCursor = src.compositeCursor ? 1 : 0;
}

String _readLastError(AinetNativeBindings bindings) {
  final Pointer<Utf8> buf = calloc<Uint8>(512).cast<Utf8>();
  try {
    final int len = bindings.getLastError(buf, 512);
    if (len <= 0) return '';
    return buf.toDartString(length: math.min(len, 511));
  } finally {
    calloc.free(buf);
  }
}

void _captureWorkerEntry((SendPort, String, int) init) {
  final (SendPort mainPort, String dllPath, int handleAddr) = init;
  final ReceivePort cmdPort = ReceivePort();
  final AinetNativeBindings bindings =
      AinetNativeBindings(DynamicLibrary.open(dllPath));
  final Pointer<AinetCaptureSession> session =
      Pointer<AinetCaptureSession>.fromAddress(handleAddr);

  // Pre-allocated FFI output slot & structs reused across all frames.
  int encCap = 2 * 1024 * 1024;
  Pointer<Uint8> encBuf = calloc<Uint8>(encCap);
  Uint8List encView = encBuf.asTypedList(encCap);
  final Pointer<AinetEncodedPacketInfo> encInfo = calloc<AinetEncodedPacketInfo>();

  int jpegCap = 0;
  Pointer<Uint8> jpegBuf = nullptr;
  Uint8List? jpegView;
  Pointer<AinetDirtyRect> jpegRects = nullptr;
  int jpegRectCap = 0;
  Pointer<AinetDirtyJpegInfo> jpegInfo = nullptr;

  int thumbCap = 0;
  Pointer<Uint8> thumbBuf = nullptr;
  Uint8List? thumbView;
  Pointer<Uint32> outW = nullptr;
  Pointer<Uint32> outH = nullptr;
  Pointer<Uint32> outStride = nullptr;

  mainPort.send(cmdPort.sendPort);

  cmdPort.listen((Object? raw) {
    if (raw is (int, int) && raw.$1 == _kCmdStop) {
      try {
        bindings.captureDestroy(session);
      } catch (_) {}
      calloc.free(encBuf);
      calloc.free(encInfo);
      if (jpegBuf != nullptr) calloc.free(jpegBuf);
      if (jpegRects != nullptr) calloc.free(jpegRects);
      if (jpegInfo != nullptr) calloc.free(jpegInfo);
      if (thumbBuf != nullptr) calloc.free(thumbBuf);
      if (outW != nullptr) calloc.free(outW);
      if (outH != nullptr) calloc.free(outH);
      if (outStride != nullptr) calloc.free(outStride);
      cmdPort.close();
      mainPort.send((-1, null));
      return;
    }

    if (raw is (int, int, int, int, int, int, int, int, int, bool, bool) &&
        raw.$1 == _kCmdReconfigure) {
      final (
        _,
        int reqId,
        int monitorIndex,
        int targetWidth,
        int targetHeight,
        int fps,
        int bitrateBps,
        int gopSize,
        int codec,
        bool preferHardware,
        bool compositeCursor,
      ) = raw;
      final Pointer<AinetCaptureConfig> cfg = calloc<AinetCaptureConfig>();
      try {
        cfg.ref.monitorIndex = monitorIndex;
        cfg.ref.targetWidth = targetWidth;
        cfg.ref.targetHeight = targetHeight;
        cfg.ref.fps = fps;
        cfg.ref.bitrateBps = bitrateBps;
        cfg.ref.gopSize = gopSize;
        cfg.ref.codec = codec;
        cfg.ref.preferHardware = preferHardware ? 1 : 0;
        cfg.ref.compositeCursor = compositeCursor ? 1 : 0;
        final int st = bindings.captureReconfigure(session, cfg);
        mainPort.send((
          reqId,
          (
            status: st,
            error: st == NativeStatus.ok ? '' : _readLastError(bindings),
          ),
        ));
      } finally {
        calloc.free(cfg);
      }
      return;
    }

    if (raw is (int, int, int) && raw.$1 == _kCmdSetBitrate) {
      bindings.captureSetBitrate(session, raw.$3);
      return;
    }

    if (raw is (int, int) && raw.$1 == _kCmdRequestKeyframe) {
      bindings.captureRequestKeyframe(session);
      return;
    }

    if (raw is (int, int, int) && raw.$1 == _kCmdEncode) {
      final (_, int reqId, int timeoutMs) = raw;
      int st = bindings.captureEncodeNext(session, timeoutMs, encBuf, encCap, encInfo);
      if (st == NativeStatus.bufferTooSmall && encInfo.ref.bytesWritten > encCap) {
        encCap = encInfo.ref.bytesWritten + 4096;
        calloc.free(encBuf);
        encBuf = calloc<Uint8>(encCap);
        encView = encBuf.asTypedList(encCap);
        st = bindings.captureEncodeNext(session, timeoutMs, encBuf, encCap, encInfo);
      }
      if (st != NativeStatus.ok) {
        mainPort.send((
          reqId,
          (
            status: st,
            error: _readLastError(bindings),
            width: 0,
            height: 0,
            isKeyframe: false,
            codec: 0,
            isHardware: false,
            pointerVisible: false,
            pointerX: 0,
            pointerY: 0,
            timestampUs: 0,
            backendName: '',
            data: null,
          ),
        ));
        return;
      }
      final int bytesLen = encInfo.ref.bytesWritten;
      final TransferableTypedData? xfer = bytesLen > 0
          ? TransferableTypedData.fromList(
              <Uint8List>[Uint8List.sublistView(encView, 0, bytesLen)],
            )
          : null;
      mainPort.send((
        reqId,
        (
          status: NativeStatus.ok,
          error: '',
          width: encInfo.ref.width,
          height: encInfo.ref.height,
          isKeyframe: encInfo.ref.isKeyframe != 0,
          codec: encInfo.ref.codec,
          isHardware: encInfo.ref.isHardware != 0,
          pointerVisible: encInfo.ref.pointerVisible != 0,
          pointerX: encInfo.ref.pointerX,
          pointerY: encInfo.ref.pointerY,
          timestampUs: encInfo.ref.timestampUs,
          backendName: readFixedUtf8Array(encInfo.ref.backendName, 128),
          data: xfer,
        ),
      ));
      return;
    }

    if (raw is (int, int, int, int, int) && raw.$1 == _kCmdDirtyJpeg) {
      final (_, int reqId, int timeoutMs, int quality, int maxDirtyRects) = raw;
      final int wantRects = maxDirtyRects.clamp(1, 64);
      if (jpegBuf == nullptr) {
        jpegCap = 4 * 1024 * 1024;
        jpegBuf = calloc<Uint8>(jpegCap);
        jpegView = jpegBuf.asTypedList(jpegCap);
        jpegInfo = calloc<AinetDirtyJpegInfo>();
      }
      if (wantRects > jpegRectCap) {
        if (jpegRects != nullptr) calloc.free(jpegRects);
        jpegRectCap = wantRects;
        jpegRects = calloc<AinetDirtyRect>(jpegRectCap);
      }

      int st = bindings.captureDirtyJpeg(
        session,
        timeoutMs,
        quality,
        jpegBuf,
        jpegCap,
        jpegRects,
        wantRects,
        jpegInfo,
      );
      if (st == NativeStatus.bufferTooSmall &&
          jpegInfo.ref.jpegBytesWritten > jpegCap) {
        jpegCap = jpegInfo.ref.jpegBytesWritten + 4096;
        calloc.free(jpegBuf);
        jpegBuf = calloc<Uint8>(jpegCap);
        jpegView = jpegBuf.asTypedList(jpegCap);
        st = bindings.captureDirtyJpeg(
          session,
          timeoutMs,
          quality,
          jpegBuf,
          jpegCap,
          jpegRects,
          wantRects,
          jpegInfo,
        );
      }
      if (st != NativeStatus.ok) {
        mainPort.send((
          reqId,
          (
            status: st,
            error: _readLastError(bindings),
            frameWidth: 0,
            frameHeight: 0,
            rects: const <DirtyRect>[],
            isFullFrame: true,
            pointerVisible: false,
            pointerX: 0,
            pointerY: 0,
            timestampUs: 0,
            jpeg: null,
          ),
        ));
        return;
      }

      final int len = jpegInfo.ref.jpegBytesWritten;
      final TransferableTypedData? xfer = len > 0
          ? TransferableTypedData.fromList(
              <Uint8List>[Uint8List.sublistView(jpegView!, 0, len)],
            )
          : null;
      final List<DirtyRect> rectList = <DirtyRect>[];
      final int rectCount = jpegInfo.ref.dirtyRectCount;
      if (rectCount > 0) {
        final int clamped = rectCount > wantRects ? wantRects : rectCount;
        for (int i = 0; i < clamped; i++) {
          final AinetDirtyRect r = (jpegRects + i).ref;
          rectList.add(DirtyRect(r.x, r.y, r.width, r.height));
        }
      }
      mainPort.send((
        reqId,
        (
          status: NativeStatus.ok,
          error: '',
          frameWidth: jpegInfo.ref.frameWidth,
          frameHeight: jpegInfo.ref.frameHeight,
          rects: rectList,
          isFullFrame: jpegInfo.ref.isFullFrame != 0,
          pointerVisible: jpegInfo.ref.pointerVisible != 0,
          pointerX: jpegInfo.ref.pointerX,
          pointerY: jpegInfo.ref.pointerY,
          timestampUs: jpegInfo.ref.timestampUs,
          jpeg: xfer,
        ),
      ));
      return;
    }

    if (raw is (int, int, int, int) && raw.$1 == _kCmdThumb) {
      final (_, int reqId, int timeoutMs, int maxBytes) = raw;
      if (maxBytes > thumbCap) {
        if (thumbBuf != nullptr) calloc.free(thumbBuf);
        thumbCap = maxBytes;
        thumbBuf = calloc<Uint8>(thumbCap);
        thumbView = thumbBuf.asTypedList(thumbCap);
      }
      if (outW == nullptr) outW = calloc<Uint32>();
      if (outH == nullptr) outH = calloc<Uint32>();
      if (outStride == nullptr) outStride = calloc<Uint32>();

      final int st = bindings.captureGrabThumbnailBgra(
        session,
        timeoutMs,
        thumbBuf,
        maxBytes,
        outW,
        outH,
        outStride,
      );
      if (st != NativeStatus.ok) {
        mainPort.send((
          reqId,
          (
            status: st,
            error: _readLastError(bindings),
            width: 0,
            height: 0,
            stride: 0,
            bgra: null,
          ),
        ));
        return;
      }
      final int w = outW.value;
      final int h = outH.value;
      final int stride = outStride.value;
      final int totalBytes = stride * h;
      final int copyLen = totalBytes <= maxBytes ? totalBytes : maxBytes;
      final TransferableTypedData? xfer = copyLen > 0
          ? TransferableTypedData.fromList(
              <Uint8List>[Uint8List.sublistView(thumbView!, 0, copyLen)],
            )
          : null;
      mainPort.send((
        reqId,
        (
          status: NativeStatus.ok,
          error: '',
          width: w,
          height: h,
          stride: stride,
          bgra: xfer,
        ),
      ));
    }
  });
}

({int status, String error, ExecResult? result}) _execSandboxedWorker(
  String dllPath,
  String? executable,
  String commandLine,
  String? workingDir,
  int timeoutMs,
  int memoryLimitBytes,
  bool hideWindow,
) {
  final AinetNativeBindings bindings =
      AinetNativeBindings(DynamicLibrary.open(dllPath));
  final Pointer<AinetExecOptions> opts = calloc<AinetExecOptions>();
  final Pointer<AinetExecResult> res = calloc<AinetExecResult>();
  final Pointer<Utf8> exePtr =
      executable != null ? executable.toNativeUtf8() : nullptr;
  final Pointer<Utf8> cmdPtr = commandLine.toNativeUtf8();
  final Pointer<Utf8> cwdPtr =
      workingDir != null ? workingDir.toNativeUtf8() : nullptr;
  try {
    opts.ref.executableUtf8 = exePtr;
    opts.ref.commandLineUtf8 = cmdPtr;
    opts.ref.workingDirUtf8 = cwdPtr;
    opts.ref.timeoutMs = timeoutMs;
    opts.ref.memoryLimitBytes = memoryLimitBytes;
    opts.ref.hideWindow = hideWindow ? 1 : 0;

    final int st = bindings.execSandboxed(opts, res);
    if (st != NativeStatus.ok && st != NativeStatus.timeoutErr) {
      return (status: st, error: _readLastError(bindings), result: null);
    }
    final String outStr = (res.ref.stdoutUtf8 != nullptr && res.ref.stdoutLen > 0)
        ? utf8.decode(
            res.ref.stdoutUtf8.cast<Uint8>().asTypedList(res.ref.stdoutLen),
            allowMalformed: true,
          )
        : '';
    final String errStr = (res.ref.stderrUtf8 != nullptr && res.ref.stderrLen > 0)
        ? utf8.decode(
            res.ref.stderrUtf8.cast<Uint8>().asTypedList(res.ref.stderrLen),
            allowMalformed: true,
          )
        : '';
    final ExecResult execRes = ExecResult(
      exitCode: res.ref.exitCode,
      timedOut: res.ref.timedOut != 0 || st == NativeStatus.timeoutErr,
      stdout: outStr,
      stderr: errStr,
    );
    bindings.execResultFree(res);
    return (status: NativeStatus.ok, error: '', result: execRes);
  } finally {
    if (exePtr != nullptr) calloc.free(exePtr);
    calloc.free(cmdPtr);
    if (cwdPtr != nullptr) calloc.free(cwdPtr);
    calloc.free(opts);
    calloc.free(res);
  }
}

/// Real Win32/GPU [NativeApi] backed by `ainet_native.dll` via `dart:ffi`.
class FfiNativeApi implements NativeApi {
  FfiNativeApi._(this._dllPath, this._bindings, this._abiVersion)
      : _aeadBackend = NativeAeadBackend(_bindings) {
    ChaCha20Poly1305.setDefaultBackend(_aeadBackend);
  }

  final String _dllPath;
  final AinetNativeBindings _bindings;
  final int _abiVersion;
  final NativeAeadBackend _aeadBackend;

  final Set<FfiCaptureSession> _sessions = <FfiCaptureSession>{};
  final Map<int, Pointer<AinetJobObject>> _jobs = <int, Pointer<AinetJobObject>>{};
  int _nextJobId = 1;

  NativeCallable<AinetClipboardCallbackNative>? _clipCallable;
  NativeCallable<AinetTrayMenuCallbackNative>? _trayCallable;
  bool _disposed = false;

  late final Pointer<AinetMouseInput> _mousePtr = calloc<AinetMouseInput>();
  late final Pointer<AinetKeyInput> _keyPtr = calloc<AinetKeyInput>();
  late final Pointer<AinetTouchPoint> _touchArr = calloc<AinetTouchPoint>(10);
  late final Pointer<AinetSystemMetrics> _metricsPtr =
      calloc<AinetSystemMetrics>();
  late final Pointer<Int32> _clipOutLen = calloc<Int32>();
  late final Pointer<Uint32> _clipOutSeq = calloc<Uint32>();
  Pointer<Uint8>? _clipScratchBuf;
  int _clipScratchCap = 0;

  /// Exact error from the most recent failed [tryLoad] call (empty if loaded).
  static String lastLoadError = '';

  /// Candidate DLL paths attempted during the most recent [tryLoad] call.
  static List<String> lastLoadAttemptedPaths = const <String>[];

  static void _addRepoDllCandidates(List<String> out, String baseDir) {
    String cur = p.normalize(baseDir);
    for (int depth = 0; depth <= 4; depth++) {
      out.add(p.normalize(p.join(
        cur,
        'native',
        'win',
        'ainet_native',
        'build',
        'Release',
        'ainet_native.dll',
      )));
      out.add(p.normalize(p.join(
        cur,
        'native',
        'win',
        'ainet_native',
        'build',
        'ainet_native.dll',
      )));
      final String parent = p.dirname(cur);
      if (parent == cur) break;
      cur = parent;
    }
  }

  /// Attempts to load `ainet_native.dll` from [explicitPath] or standard search locations.
  /// Returns `null` if unavailable (non-Windows, DLL absent, or ABI mismatch) and
  /// records diagnostics in [lastLoadError] and [lastLoadAttemptedPaths].
  static FfiNativeApi? tryLoad({String? explicitPath}) {
    if (!Platform.isWindows) {
      lastLoadError = 'Native DLL is Windows-only (os=${Platform.operatingSystem}).';
      lastLoadAttemptedPaths = const <String>[];
      return null;
    }

    final List<String> rawCandidates = <String>[];
    if (explicitPath != null && explicitPath.trim().isNotEmpty) {
      rawCandidates.add(explicitPath.trim());
    }
    final String? envDll = Platform.environment['AINET_NATIVE_DLL'];
    if (envDll != null && envDll.trim().isNotEmpty) {
      rawCandidates.add(envDll.trim());
    }
    final String exeDir = p.dirname(Platform.resolvedExecutable);
    rawCandidates.add(p.join(exeDir, 'ainet_native.dll'));
    rawCandidates.add(p.join(Directory.current.path, 'ainet_native.dll'));
    _addRepoDllCandidates(rawCandidates, exeDir);
    try {
      if (Platform.script.scheme == 'file') {
        _addRepoDllCandidates(rawCandidates, p.dirname(Platform.script.toFilePath()));
      }
    } catch (_) {}
    _addRepoDllCandidates(rawCandidates, Directory.current.path);
    rawCandidates.add('ainet_native.dll');

    final Set<String> seen = <String>{};
    final List<String> candidates = <String>[];
    for (final String c in rawCandidates) {
      final String key = c.toLowerCase();
      if (seen.add(key)) candidates.add(c);
    }

    final List<String> attempted = <String>[];
    final List<String> errors = <String>[];
    for (final String candidate in candidates) {
      attempted.add(candidate);
      final bool isBareName = candidate == 'ainet_native.dll';
      if (!isBareName && !File(candidate).existsSync()) {
        continue;
      }
      try {
        final DynamicLibrary lib = DynamicLibrary.open(candidate);
        final AinetNativeBindings bindings = AinetNativeBindings(lib);
        final int ver = bindings.abiVersion();
        if (ver != kAinetAbiVersion) {
          errors.add(
            '$candidate: ABI version mismatch (got $ver, expected $kAinetAbiVersion)',
          );
          continue;
        }
        lastLoadError = '';
        lastLoadAttemptedPaths = List<String>.unmodifiable(attempted);
        return FfiNativeApi._(candidate, bindings, ver);
      } catch (e) {
        errors.add('$candidate: $e');
        continue;
      }
    }
    lastLoadAttemptedPaths = List<String>.unmodifiable(attempted);
    if (errors.isNotEmpty) {
      lastLoadError = errors.join(' | ');
    } else {
      lastLoadError =
          'ainet_native.dll not found in ${attempted.length} searched path(s).';
    }
    return null;
  }

  /// Exposes low-level bindings for direct testing against `ainet_native.dll`.
  AinetNativeBindings get bindings => _bindings;

  @override
  bool get isAvailable => !_disposed;

  @override
  String get backendLabel => 'ainet_native.dll v$_abiVersion';

  @override
  int get abiVersion => _abiVersion;

  @override
  String get lastError => _readLastError(_bindings);

  @override
  AeadBackend get aeadBackend => _aeadBackend;

  @override
  List<MonitorInfo> enumMonitors() {
    const int maxMonitors = 16;
    final Pointer<AinetMonitorInfo> arr = calloc<AinetMonitorInfo>(maxMonitors);
    final Pointer<Int32> countPtr = calloc<Int32>();
    try {
      final int st = _bindings.enumMonitors(arr, maxMonitors, countPtr);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
      final int count = countPtr.value.clamp(0, maxMonitors);
      final List<MonitorInfo> out = <MonitorInfo>[];
      for (int i = 0; i < count; i++) {
        final AinetMonitorInfo m = (arr + i).ref;
        out.add(MonitorInfo(
          index: m.index,
          adapterIndex: m.adapterIndex,
          outputIndex: m.outputIndex,
          left: m.left,
          top: m.top,
          right: m.right,
          bottom: m.bottom,
          width: m.width,
          height: m.height,
          rotationDeg: m.rotationDeg,
          isPrimary: m.isPrimary != 0,
          isAttached: m.isAttached != 0,
          adapterName: readFixedUtf8Array(m.adapterName, 128),
          deviceName: readFixedUtf8Array(m.deviceName, 64),
        ));
      }
      return out;
    } finally {
      calloc.free(arr);
      calloc.free(countPtr);
    }
  }

  @override
  CaptureSession createCapture(CaptureConfig config) {
    final Pointer<AinetCaptureConfig> cfg = calloc<AinetCaptureConfig>();
    final Pointer<Pointer<AinetCaptureSession>> outSession =
        calloc<Pointer<AinetCaptureSession>>();
    try {
      _fillCaptureConfig(cfg.ref, config);
      final int st = _bindings.captureCreate(cfg, outSession);
      if (st != NativeStatus.ok || outSession.value == nullptr) {
        throw NativeException(st, lastError);
      }
      final FfiCaptureSession session =
          FfiCaptureSession(this, _dllPath, outSession.value);
      _sessions.add(session);
      return session;
    } finally {
      calloc.free(cfg);
      calloc.free(outSession);
    }
  }

  @override
  HwProbeResult probeHwEncoder({
    int codec = VideoCodec.h264,
    int width = 1280,
    int height = 720,
    bool preferHardware = true,
  }) {
    final Pointer<Utf8> nameBuf = calloc<Uint8>(256).cast<Utf8>();
    final Pointer<Int32> isHwPtr = calloc<Int32>();
    final Pointer<Uint32> bytesPtr = calloc<Uint32>();
    try {
      final int st = _bindings.probeHwEncoder(
        codec,
        width,
        height,
        preferHardware ? 1 : 0,
        nameBuf,
        256,
        isHwPtr,
        bytesPtr,
      );
      return HwProbeResult(
        status: st,
        backendName: nameBuf.toDartString(),
        isHardware: isHwPtr.value != 0,
        encodedBytes: bytesPtr.value,
      );
    } finally {
      calloc.free(nameBuf);
      calloc.free(isHwPtr);
      calloc.free(bytesPtr);
    }
  }

  @override
  void sendMouse(MouseInput input) {
    if (_disposed) return;
    _mousePtr.ref.action = input.action;
    _mousePtr.ref.button = input.button;
    _mousePtr.ref.x = input.x;
    _mousePtr.ref.y = input.y;
    _mousePtr.ref.wheelDelta = input.wheelDelta;
    _mousePtr.ref.isNormalized = input.isNormalized ? 1 : 0;
    final int st = _bindings.sendMouse(_mousePtr);
    if (st != NativeStatus.ok) {
      throw NativeException(st, lastError);
    }
  }

  @override
  void sendKey(KeyInput input) {
    if (_disposed) return;
    final Pointer<Utf8> textPtr =
        input.text != null ? input.text!.toNativeUtf8() : nullptr;
    try {
      _keyPtr.ref.action = input.action;
      _keyPtr.ref.vk = input.vk;
      _keyPtr.ref.scancode = input.scancode;
      _keyPtr.ref.extended = input.extended ? 1 : 0;
      _keyPtr.ref.utf8Text = textPtr;
      final int st = _bindings.sendKey(_keyPtr);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      if (textPtr != nullptr) calloc.free(textPtr);
    }
  }

  @override
  void sendTouch(List<TouchPoint> points) {
    if (_disposed || points.isEmpty) return;
    final int count = points.length > 10 ? 10 : points.length;
    for (int i = 0; i < count; i++) {
      final AinetTouchPoint dst = (_touchArr + i).ref;
      final TouchPoint src = points[i];
      dst.id = src.id;
      dst.flags = src.flags;
      dst.x = src.x;
      dst.y = src.y;
      dst.pressure = src.pressure;
      dst.radiusPx = src.radiusPx;
    }
    final int st = _bindings.sendTouch(_touchArr, count);
    if (st != NativeStatus.ok) {
      throw NativeException(st, lastError);
    }
  }

  @override
  ClipboardContent? clipboardGet({int maxBytes = 524288}) {
    if (_disposed) return null;
    final int cap = maxBytes.clamp(256, 4 * 1024 * 1024);
    if (_clipScratchBuf == null ||
        _clipScratchBuf == nullptr ||
        _clipScratchCap < cap) {
      if (_clipScratchBuf != null && _clipScratchBuf != nullptr) {
        calloc.free(_clipScratchBuf!);
      }
      _clipScratchBuf = calloc<Uint8>(cap);
      _clipScratchCap = cap;
    }
    final Pointer<Uint8> buf = _clipScratchBuf!;
    final int st = _bindings.clipboardGet(
      buf.cast<Utf8>(),
      _clipScratchCap,
      _clipOutLen,
      _clipOutSeq,
    );
    if (st != NativeStatus.ok) return null;
    final int len = _clipOutLen.value.clamp(0, _clipScratchCap);
    final String text = len > 0
        ? utf8.decode(buf.asTypedList(len), allowMalformed: true)
        : '';
    return ClipboardContent(text, _clipOutSeq.value);
  }

  @override
  int clipboardSet(String text) {
    if (_disposed) return 0;
    final Pointer<Utf8> ptr = text.toNativeUtf8();
    try {
      final int st = _bindings.clipboardSet(ptr, _clipOutSeq);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
      return _clipOutSeq.value;
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  bool clipboardIsEcho(int seq) => _bindings.clipboardIsEcho(seq) != 0;

  @override
  void clipboardWatchStart(void Function(String text, int seq) onChange) {
    clipboardWatchStop();
    // Safe cross-thread listener: never dereference C's volatile scratch pointer
    // asynchronously; re-read clipboard safely via clipboardGet() on Dart thread.
    _clipCallable = NativeCallable<AinetClipboardCallbackNative>.listener(
      (Pointer<Utf8> _, int seqNum, Pointer<Void> __) {
        if (_disposed || clipboardIsEcho(seqNum)) return;
        final ClipboardContent? content = clipboardGet();
        if (content != null && !clipboardIsEcho(content.seq)) {
          onChange(content.text, content.seq);
        }
      },
    );
    final int st =
        _bindings.clipboardWatchStart(_clipCallable!.nativeFunction, nullptr);
    if (st != NativeStatus.ok) {
      _clipCallable?.close();
      _clipCallable = null;
      throw NativeException(st, lastError);
    }
  }

  @override
  void clipboardWatchStop() {
    _bindings.clipboardWatchStop();
    _clipCallable?.close();
    _clipCallable = null;
  }

  @override
  String? dpapiSeal(String plaintext) {
    final Pointer<Utf8> inPtr = plaintext.toNativeUtf8();
    final Pointer<Pointer<Utf8>> outPtr = calloc<Pointer<Utf8>>();
    try {
      final int st = _bindings.dpapiSeal(inPtr, outPtr);
      if (st != NativeStatus.ok || outPtr.value == nullptr) return null;
      final String sealed = outPtr.value.toDartString();
      _bindings.dpapiFree(outPtr.value);
      return sealed;
    } finally {
      calloc.free(inPtr);
      calloc.free(outPtr);
    }
  }

  @override
  String? dpapiUnseal(String sealedOrPlain) {
    final Pointer<Utf8> inPtr = sealedOrPlain.toNativeUtf8();
    final Pointer<Pointer<Utf8>> outPtr = calloc<Pointer<Utf8>>();
    try {
      final int st = _bindings.dpapiUnseal(inPtr, outPtr);
      if (st != NativeStatus.ok || outPtr.value == nullptr) return null;
      final String plain = outPtr.value.toDartString();
      _bindings.dpapiFree(outPtr.value);
      return plain;
    } finally {
      calloc.free(inPtr);
      calloc.free(outPtr);
    }
  }

  @override
  int jobCreate(int memoryLimitBytes) {
    final Pointer<Pointer<AinetJobObject>> outJob =
        calloc<Pointer<AinetJobObject>>();
    try {
      final int st = _bindings.jobCreate(memoryLimitBytes, outJob);
      if (st != NativeStatus.ok || outJob.value == nullptr) {
        throw NativeException(st, lastError);
      }
      final int id = _nextJobId++;
      _jobs[id] = outJob.value;
      return id;
    } finally {
      calloc.free(outJob);
    }
  }

  @override
  void jobAssignCurrent(int job) {
    final Pointer<AinetJobObject>? ptr = _jobs[job];
    if (ptr == null) {
      throw NativeException(NativeStatus.invalidArg, 'Unknown job id $job');
    }
    final int st = _bindings.jobAssignCurrent(ptr);
    if (st != NativeStatus.ok) {
      throw NativeException(st, lastError);
    }
  }

  @override
  void jobAssignPid(int job, int pid) {
    final Pointer<AinetJobObject>? ptr = _jobs[job];
    if (ptr == null) {
      throw NativeException(NativeStatus.invalidArg, 'Unknown job id $job');
    }
    final int st = _bindings.jobAssignPid(ptr, pid);
    if (st != NativeStatus.ok) {
      throw NativeException(st, lastError);
    }
  }

  @override
  void jobDestroy(int job) {
    final Pointer<AinetJobObject>? ptr = _jobs.remove(job);
    if (ptr != null) {
      _bindings.jobDestroy(ptr);
    }
  }

  @override
  Future<ExecResult> execSandboxed(ExecOptions options) async {
    final String dllPath = _dllPath;
    final String? executable = options.executable;
    final String commandLine = options.commandLine;
    final String? workingDir = options.workingDir;
    final int timeoutMs = options.timeoutMs;
    final int memoryLimitBytes = options.memoryLimitBytes;
    final bool hideWindow = options.hideWindow;
    final ({int status, String error, ExecResult? result}) res =
        await Isolate.run(() => _execSandboxedWorker(
              dllPath,
              executable,
              commandLine,
              workingDir,
              timeoutMs,
              memoryLimitBytes,
              hideWindow,
            ));
    if (res.status != NativeStatus.ok || res.result == null) {
      throw NativeException(res.status, res.error);
    }
    return res.result!;
  }

  @override
  int spawnDetached(String executable,
      {String arguments = '', String? workingDir}) {
    final Pointer<Utf8> exePtr = executable.toNativeUtf8();
    final Pointer<Utf8> argsPtr =
        arguments.isNotEmpty ? arguments.toNativeUtf8() : nullptr;
    final Pointer<Utf8> cwdPtr =
        workingDir != null ? workingDir.toNativeUtf8() : nullptr;
    final Pointer<Uint32> outPid = calloc<Uint32>();
    try {
      final int st = _bindings.spawnDetached(exePtr, argsPtr, cwdPtr, outPid);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
      return outPid.value;
    } finally {
      calloc.free(exePtr);
      if (argsPtr != nullptr) calloc.free(argsPtr);
      if (cwdPtr != nullptr) calloc.free(cwdPtr);
      calloc.free(outPid);
    }
  }

  @override
  void trayStart(TrayConfig config, void Function(int menuId) onMenu) {
    trayStop();
    _trayCallable = NativeCallable<AinetTrayMenuCallbackNative>.listener(
      (int menuId, Pointer<Void> _) {
        if (!_disposed) onMenu(menuId);
      },
    );
    _applyTray(config, start: true);
  }

  @override
  void trayUpdate(TrayConfig config) {
    _applyTray(config, start: false);
  }

  void _applyTray(TrayConfig config, {required bool start}) {
    final Pointer<AinetTrayConfig> cfg = calloc<AinetTrayConfig>();
    final Pointer<Utf8> tipPtr = config.tooltip.toNativeUtf8();
    final Pointer<Utf8> iconPtr =
        config.iconPath != null ? config.iconPath!.toNativeUtf8() : nullptr;
    try {
      cfg.ref.tooltipUtf8 = tipPtr;
      cfg.ref.iconPathUtf8 = iconPtr;
      cfg.ref.isPaused = config.isPaused ? 1 : 0;
      cfg.ref.isViewOnly = config.isViewOnly ? 1 : 0;
      cfg.ref.callback =
          _trayCallable != null ? _trayCallable!.nativeFunction : nullptr;
      cfg.ref.userData = nullptr;
      final int st =
          start ? _bindings.trayStart(cfg) : _bindings.trayUpdate(cfg);
      if (st != NativeStatus.ok) {
        if (start) {
          _trayCallable?.close();
          _trayCallable = null;
        }
        throw NativeException(st, lastError);
      }
    } finally {
      calloc.free(tipPtr);
      if (iconPtr != nullptr) calloc.free(iconPtr);
      calloc.free(cfg);
    }
  }

  @override
  void trayStop() {
    _bindings.trayStop();
    _trayCallable?.close();
    _trayCallable = null;
  }

  @override
  SystemMetrics? getSystemMetrics() {
    if (_disposed) return null;
    try {
      final int st = _bindings.getSystemMetrics(_metricsPtr);
      if (st != NativeStatus.ok) return null;
      double clean(double v) => v.isFinite && v >= 0.0 ? v : 0.0;
      return SystemMetrics(
        cpuPercent: clean(_metricsPtr.ref.cpuPercent),
        ramTotalGb: clean(_metricsPtr.ref.ramTotalGb),
        ramUsedGb: clean(_metricsPtr.ref.ramUsedGb),
        diskPercent: clean(_metricsPtr.ref.diskPercent),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  bool lockWorkstation() {
    if (_disposed) return false;
    try {
      return _bindings.lockWorkstation() == NativeStatus.ok;
    } catch (_) {
      return false;
    }
  }

  @override
  void setAumid(String aumid) {
    final Pointer<Utf8> ptr = aumid.toNativeUtf8();
    try {
      final int st = _bindings.setAumid(ptr);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  void registerInstall(InstallRegOptions options) {
    final Pointer<AinetInstallRegOptions> opts =
        calloc<AinetInstallRegOptions>();
    final Pointer<Utf8> exePtr = options.targetExe.toNativeUtf8();
    final Pointer<Utf8> verPtr = options.appVersion.toNativeUtf8();
    final Pointer<Utf8> iconPtr =
        options.iconPath != null ? options.iconPath!.toNativeUtf8() : nullptr;
    final Pointer<Utf8> aumidPtr =
        options.aumid != null ? options.aumid!.toNativeUtf8() : nullptr;
    try {
      opts.ref.targetExeUtf8 = exePtr;
      opts.ref.appVersionUtf8 = verPtr;
      opts.ref.iconPathUtf8 = iconPtr;
      opts.ref.aumidUtf8 = aumidPtr;
      opts.ref.createDesktopShortcut = options.createDesktopShortcut ? 1 : 0;
      opts.ref.createStartMenuShortcut = options.createStartMenuShortcut ? 1 : 0;
      opts.ref.enableAutostart = options.enableAutostart ? 1 : 0;
      opts.ref.registerUninstall = options.registerUninstall ? 1 : 0;
      opts.ref.uninstall = options.uninstall ? 1 : 0;
      final int st = _bindings.registerInstall(opts);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      calloc.free(exePtr);
      calloc.free(verPtr);
      if (iconPtr != nullptr) calloc.free(iconPtr);
      if (aumidPtr != nullptr) calloc.free(aumidPtr);
      calloc.free(opts);
    }
  }

  @override
  void writeMotwAds(String filePath, {int zoneId = 3}) {
    final Pointer<Utf8> ptr = filePath.toNativeUtf8();
    try {
      final int st = _bindings.writeMotwAds(ptr, zoneId);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      calloc.free(ptr);
    }
  }

  /// Awaits graceful worker drain for all active capture sessions before disposing.
  Future<void> disposeAsync() async {
    if (_disposed) return;
    final List<FfiCaptureSession> active =
        List<FfiCaptureSession>.from(_sessions);
    await Future.wait(active.map((FfiCaptureSession s) => s.destroyAsync()));
    dispose();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    clipboardWatchStop();
    trayStop();
    for (final FfiCaptureSession s in List<FfiCaptureSession>.from(_sessions)) {
      s.destroy();
    }
    for (final int jid in List<int>.from(_jobs.keys)) {
      jobDestroy(jid);
    }
    calloc.free(_mousePtr);
    calloc.free(_keyPtr);
    calloc.free(_touchArr);
    calloc.free(_metricsPtr);
    calloc.free(_clipOutLen);
    calloc.free(_clipOutSeq);
    if (_clipScratchBuf != null && _clipScratchBuf != nullptr) {
      calloc.free(_clipScratchBuf!);
      _clipScratchBuf = null;
      _clipScratchCap = 0;
    }
    ChaCha20Poly1305.resetDefaultBackend();
    _aeadBackend.dispose();
  }
}
