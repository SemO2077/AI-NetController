/// `dart:ffi` implementation of [NativeApi] over `ainet_native.dll` (ABI v1).
///
/// Long-running native calls (`encodeNext`, `dirtyJpeg`, `grabThumbnailBgra`,
/// `execSandboxed`) run in `Isolate.run` so the daemon event loop stays responsive.
/// Native thread callbacks (`clipboardWatchStart`, `trayStart`) use
/// `NativeCallable.listener` for safe cross-thread marshaling into Dart.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart' show AeadBackend, ChaCha20Poly1305;
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../native/native_api.dart';
import 'ainet_native_bindings.dart';
import 'native_aead_backend.dart';

class FfiCaptureSession implements CaptureSession {
  FfiCaptureSession(this._api, this._dllPath, this._handle);

  final FfiNativeApi _api;
  final String _dllPath;
  Pointer<AinetCaptureSession> _handle;
  bool _destroyed = false;
  int _inFlight = 0;
  bool _destroyPending = false;

  @override
  bool get isDestroyed => _destroyed;

  void _checkAlive() {
    if (_destroyed || _handle == nullptr) {
      throw NativeException(NativeStatus.invalidArg, 'CaptureSession is destroyed');
    }
  }

  void _finalizeDestroyIfReady() {
    if (_destroyPending && _inFlight == 0 && _handle != nullptr) {
      final Pointer<AinetCaptureSession> ptr = _handle;
      _handle = nullptr;
      _api._bindings.captureDestroy(ptr);
    }
  }

  @override
  Future<EncodedPacket?> encodeNext({int timeoutMs = 100}) async {
    _checkAlive();
    final int handleAddr = _handle.address;
    final String dllPath = _dllPath;
    _inFlight++;
    try {
      final ({int status, String error, EncodedPacket? packet}) res =
          await Isolate.run(() => _encodeNextWorker(dllPath, handleAddr, timeoutMs));
      if (res.status == NativeStatus.timeout || res.status == NativeStatus.needMore) {
        return null;
      }
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
      return res.packet;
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
    final int handleAddr = _handle.address;
    final String dllPath = _dllPath;
    _inFlight++;
    try {
      final ({int status, String error, DirtyJpeg? frame}) res =
          await Isolate.run(() => _dirtyJpegWorker(
                dllPath,
                handleAddr,
                timeoutMs,
                quality,
                maxDirtyRects,
              ));
      if (res.status == NativeStatus.timeout || res.status == NativeStatus.needMore) {
        return null;
      }
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
      return res.frame;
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
    final int handleAddr = _handle.address;
    final String dllPath = _dllPath;
    _inFlight++;
    try {
      final ({int status, String error, BgraThumbnail? thumb}) res =
          await Isolate.run(() => _grabThumbnailWorker(dllPath, handleAddr, timeoutMs, maxBytes));
      if (res.status == NativeStatus.timeout) {
        return null;
      }
      if (res.status != NativeStatus.ok) {
        throw NativeException(res.status, res.error);
      }
      return res.thumb;
    } finally {
      _inFlight--;
      _finalizeDestroyIfReady();
    }
  }

  @override
  void reconfigure(CaptureConfig config) {
    _checkAlive();
    final Pointer<AinetCaptureConfig> cfg = calloc<AinetCaptureConfig>();
    try {
      _fillCaptureConfig(cfg.ref, config);
      final int st = _api._bindings.captureReconfigure(_handle, cfg);
      if (st != NativeStatus.ok) {
        throw NativeException(st, _api.lastError);
      }
    } finally {
      calloc.free(cfg);
    }
  }

  @override
  void setBitrate(int bitrateBps) {
    _checkAlive();
    final int st = _api._bindings.captureSetBitrate(_handle, bitrateBps);
    if (st != NativeStatus.ok) {
      throw NativeException(st, _api.lastError);
    }
  }

  @override
  void requestKeyframe() {
    _checkAlive();
    final int st = _api._bindings.captureRequestKeyframe(_handle);
    if (st != NativeStatus.ok) {
      throw NativeException(st, _api.lastError);
    }
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _destroyPending = true;
    _api._sessions.remove(this);
    _finalizeDestroyIfReady();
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
    return buf.toDartString(length: len);
  } finally {
    calloc.free(buf);
  }
}

({int status, String error, EncodedPacket? packet}) _encodeNextWorker(
  String dllPath,
  int handleAddr,
  int timeoutMs,
) {
  final AinetNativeBindings bindings =
      AinetNativeBindings(DynamicLibrary.open(dllPath));
  final Pointer<AinetCaptureSession> session =
      Pointer<AinetCaptureSession>.fromAddress(handleAddr);
  const int initialCap = 2 * 1024 * 1024;
  int cap = initialCap;
  Pointer<Uint8> buf = calloc<Uint8>(cap);
  final Pointer<AinetEncodedPacketInfo> info = calloc<AinetEncodedPacketInfo>();
  try {
    int st = bindings.captureEncodeNext(session, timeoutMs, buf, cap, info);
    if (st == NativeStatus.bufferTooSmall && info.ref.bytesWritten > cap) {
      cap = info.ref.bytesWritten + 4096;
      calloc.free(buf);
      buf = calloc<Uint8>(cap);
      st = bindings.captureEncodeNext(session, timeoutMs, buf, cap, info);
    }
    if (st != NativeStatus.ok) {
      return (status: st, error: _readLastError(bindings), packet: null);
    }
    final int bytesLen = info.ref.bytesWritten;
    final Uint8List data = Uint8List(bytesLen);
    if (bytesLen > 0) {
      data.setRange(0, bytesLen, buf.asTypedList(bytesLen));
    }
    return (
      status: NativeStatus.ok,
      error: '',
      packet: EncodedPacket(
        data: data,
        width: info.ref.width,
        height: info.ref.height,
        isKeyframe: info.ref.isKeyframe != 0,
        codec: info.ref.codec,
        isHardware: info.ref.isHardware != 0,
        pointerVisible: info.ref.pointerVisible != 0,
        pointerX: info.ref.pointerX,
        pointerY: info.ref.pointerY,
        timestampUs: info.ref.timestampUs,
        backendName: readFixedUtf8Array(info.ref.backendName, 128),
      ),
    );
  } finally {
    calloc.free(buf);
    calloc.free(info);
  }
}

({int status, String error, DirtyJpeg? frame}) _dirtyJpegWorker(
  String dllPath,
  int handleAddr,
  int timeoutMs,
  int quality,
  int maxDirtyRects,
) {
  final AinetNativeBindings bindings =
      AinetNativeBindings(DynamicLibrary.open(dllPath));
  final Pointer<AinetCaptureSession> session =
      Pointer<AinetCaptureSession>.fromAddress(handleAddr);
  int cap = 4 * 1024 * 1024;
  Pointer<Uint8> buf = calloc<Uint8>(cap);
  final int rectCap = maxDirtyRects.clamp(1, 64);
  final Pointer<AinetDirtyRect> rects = calloc<AinetDirtyRect>(rectCap);
  final Pointer<AinetDirtyJpegInfo> info = calloc<AinetDirtyJpegInfo>();
  try {
    int st = bindings.captureDirtyJpeg(
      session,
      timeoutMs,
      quality,
      buf,
      cap,
      rects,
      rectCap,
      info,
    );
    if (st == NativeStatus.bufferTooSmall && info.ref.jpegBytesWritten > cap) {
      cap = info.ref.jpegBytesWritten + 4096;
      calloc.free(buf);
      buf = calloc<Uint8>(cap);
      st = bindings.captureDirtyJpeg(
        session,
        timeoutMs,
        quality,
        buf,
        cap,
        rects,
        rectCap,
        info,
      );
    }
    if (st != NativeStatus.ok) {
      return (status: st, error: _readLastError(bindings), frame: null);
    }
    final int len = info.ref.jpegBytesWritten;
    final Uint8List jpeg = Uint8List(len);
    if (len > 0) {
      jpeg.setRange(0, len, buf.asTypedList(len));
    }
    final List<DirtyRect> rectList = <DirtyRect>[];
    final int rectCount = info.ref.dirtyRectCount;
    if (rectCount > 0) {
      final int clamped = rectCount > rectCap ? rectCap : rectCount;
      for (int i = 0; i < clamped; i++) {
        final AinetDirtyRect r = (rects + i).ref;
        rectList.add(DirtyRect(r.x, r.y, r.width, r.height));
      }
    }
    return (
      status: NativeStatus.ok,
      error: '',
      frame: DirtyJpeg(
        jpeg: jpeg,
        frameWidth: info.ref.frameWidth,
        frameHeight: info.ref.frameHeight,
        rects: rectList,
        isFullFrame: info.ref.isFullFrame != 0,
        pointerVisible: info.ref.pointerVisible != 0,
        pointerX: info.ref.pointerX,
        pointerY: info.ref.pointerY,
        timestampUs: info.ref.timestampUs,
      ),
    );
  } finally {
    calloc.free(buf);
    calloc.free(rects);
    calloc.free(info);
  }
}

({int status, String error, BgraThumbnail? thumb}) _grabThumbnailWorker(
  String dllPath,
  int handleAddr,
  int timeoutMs,
  int maxBytes,
) {
  final AinetNativeBindings bindings =
      AinetNativeBindings(DynamicLibrary.open(dllPath));
  final Pointer<AinetCaptureSession> session =
      Pointer<AinetCaptureSession>.fromAddress(handleAddr);
  final Pointer<Uint8> buf = calloc<Uint8>(maxBytes);
  final Pointer<Uint32> outW = calloc<Uint32>();
  final Pointer<Uint32> outH = calloc<Uint32>();
  final Pointer<Uint32> outStride = calloc<Uint32>();
  try {
    final int st = bindings.captureGrabThumbnailBgra(
      session,
      timeoutMs,
      buf,
      maxBytes,
      outW,
      outH,
      outStride,
    );
    if (st != NativeStatus.ok) {
      return (status: st, error: _readLastError(bindings), thumb: null);
    }
    final int w = outW.value;
    final int h = outH.value;
    final int stride = outStride.value;
    final int totalBytes = stride * h;
    final int copyLen = totalBytes <= maxBytes ? totalBytes : maxBytes;
    final Uint8List bgra = Uint8List(copyLen);
    if (copyLen > 0) {
      bgra.setRange(0, copyLen, buf.asTypedList(copyLen));
    }
    return (
      status: NativeStatus.ok,
      error: '',
      thumb: BgraThumbnail(bgra, w, h, stride),
    );
  } finally {
    calloc.free(buf);
    calloc.free(outW);
    calloc.free(outH);
    calloc.free(outStride);
  }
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

  /// Attempts to load `ainet_native.dll` from [explicitPath] or standard search locations.
  /// Returns `null` if unavailable (non-Windows, DLL absent, or ABI mismatch).
  static FfiNativeApi? tryLoad({String? explicitPath}) {
    if (!Platform.isWindows) return null;

    final List<String> candidates = <String>[];
    if (explicitPath != null && explicitPath.trim().isNotEmpty) {
      candidates.add(explicitPath.trim());
    }
    final String? envDll = Platform.environment['AINET_NATIVE_DLL'];
    if (envDll != null && envDll.trim().isNotEmpty) {
      candidates.add(envDll.trim());
    }
    final String exeDir = p.dirname(Platform.resolvedExecutable);
    candidates.add(p.join(exeDir, 'ainet_native.dll'));
    candidates.add(p.join(Directory.current.path, 'ainet_native.dll'));
    candidates.add(
      p.normalize(p.join(Directory.current.path, 'native', 'win', 'ainet_native', 'build', 'ainet_native.dll')),
    );
    candidates.add(
      p.normalize(p.join(Directory.current.path, '..', '..', '..', 'native', 'win', 'ainet_native', 'build', 'ainet_native.dll')),
    );
    candidates.add('ainet_native.dll');

    for (final String candidate in candidates) {
      final bool isBareName = candidate == 'ainet_native.dll';
      if (!isBareName && !File(candidate).existsSync()) continue;
      try {
        final DynamicLibrary lib = DynamicLibrary.open(candidate);
        final AinetNativeBindings bindings = AinetNativeBindings(lib);
        final int ver = bindings.abiVersion();
        if (ver != kAinetAbiVersion) {
          continue;
        }
        return FfiNativeApi._(candidate, bindings, ver);
      } catch (_) {
        continue;
      }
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
    final Pointer<AinetMouseInput> ptr = calloc<AinetMouseInput>();
    try {
      ptr.ref.action = input.action;
      ptr.ref.button = input.button;
      ptr.ref.x = input.x;
      ptr.ref.y = input.y;
      ptr.ref.wheelDelta = input.wheelDelta;
      ptr.ref.isNormalized = input.isNormalized ? 1 : 0;
      final int st = _bindings.sendMouse(ptr);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  void sendKey(KeyInput input) {
    final Pointer<AinetKeyInput> ptr = calloc<AinetKeyInput>();
    final Pointer<Utf8> textPtr =
        input.text != null ? input.text!.toNativeUtf8() : nullptr;
    try {
      ptr.ref.action = input.action;
      ptr.ref.vk = input.vk;
      ptr.ref.scancode = input.scancode;
      ptr.ref.extended = input.extended ? 1 : 0;
      ptr.ref.utf8Text = textPtr;
      final int st = _bindings.sendKey(ptr);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      if (textPtr != nullptr) calloc.free(textPtr);
      calloc.free(ptr);
    }
  }

  @override
  void sendTouch(List<TouchPoint> points) {
    if (points.isEmpty) return;
    final int count = points.length > 10 ? 10 : points.length;
    final Pointer<AinetTouchPoint> arr = calloc<AinetTouchPoint>(count);
    try {
      for (int i = 0; i < count; i++) {
        final AinetTouchPoint dst = (arr + i).ref;
        final TouchPoint src = points[i];
        dst.id = src.id;
        dst.flags = src.flags;
        dst.x = src.x;
        dst.y = src.y;
        dst.pressure = src.pressure;
        dst.radiusPx = src.radiusPx;
      }
      final int st = _bindings.sendTouch(arr, count);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
    } finally {
      calloc.free(arr);
    }
  }

  @override
  ClipboardContent? clipboardGet({int maxBytes = 524288}) {
    final int cap = maxBytes.clamp(256, 4 * 1024 * 1024);
    final Pointer<Uint8> buf = calloc<Uint8>(cap);
    final Pointer<Int32> outLen = calloc<Int32>();
    final Pointer<Uint32> outSeq = calloc<Uint32>();
    try {
      final int st =
          _bindings.clipboardGet(buf.cast<Utf8>(), cap, outLen, outSeq);
      if (st != NativeStatus.ok) return null;
      final int len = outLen.value.clamp(0, cap);
      final String text = len > 0
          ? utf8.decode(buf.asTypedList(len), allowMalformed: true)
          : '';
      return ClipboardContent(text, outSeq.value);
    } finally {
      calloc.free(buf);
      calloc.free(outLen);
      calloc.free(outSeq);
    }
  }

  @override
  int clipboardSet(String text) {
    final Pointer<Utf8> ptr = text.toNativeUtf8();
    final Pointer<Uint32> outSeq = calloc<Uint32>();
    try {
      final int st = _bindings.clipboardSet(ptr, outSeq);
      if (st != NativeStatus.ok) {
        throw NativeException(st, lastError);
      }
      return outSeq.value;
    } finally {
      calloc.free(ptr);
      calloc.free(outSeq);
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
    final Pointer<AinetSystemMetrics> ptr = calloc<AinetSystemMetrics>();
    try {
      final int st = _bindings.getSystemMetrics(ptr);
      if (st != NativeStatus.ok) return null;
      double clean(double v) => v.isFinite && v >= 0.0 ? v : 0.0;
      return SystemMetrics(
        cpuPercent: clean(ptr.ref.cpuPercent),
        ramTotalGb: clean(ptr.ref.ramTotalGb),
        ramUsedGb: clean(ptr.ref.ramUsedGb),
        diskPercent: clean(ptr.ref.diskPercent),
      );
    } catch (_) {
      return null;
    } finally {
      calloc.free(ptr);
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
    ChaCha20Poly1305.resetDefaultBackend();
    _aeadBackend.dispose();
  }
}
