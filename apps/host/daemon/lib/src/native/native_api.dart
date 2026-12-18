/// Abstract native layer for the host daemon.
///
/// Implementations:
///  * `FfiNativeApi` (lib/src/ffi/) — dart:ffi over `ainet_native.dll` (ABI v1).
///  * `FakeNativeApi` (lib/src/native/fake_native_api.dart) — deterministic in-memory
///    fake used by tests and as headless/CI fallback (`isAvailable == false`).
///
/// Everything that may block for long (capture/encode, sandboxed exec) is `Future`
/// based so the daemon event loop is never stalled; the FFI implementation runs those
/// calls on worker isolates.
library;

import 'dart:typed_data';

import 'package:ainet_core/crypto.dart' show AeadBackend;

/// Mirrors `AinetStatus` from ainet_native.h.
abstract final class NativeStatus {
  static const int ok = 0;
  static const int timeout = 1;
  static const int needMore = 2;
  static const int invalidArg = -1;
  static const int notSupported = -2;
  static const int initFailed = -3;
  static const int accessLost = -4;
  static const int bufferTooSmall = -5;
  static const int encodeFailed = -6;
  static const int authTagInvalid = -7;
  static const int timeoutErr = -8;
  static const int osFailed = -9;
  static const int internal = -10;
}

class NativeException implements Exception {
  NativeException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => 'NativeException($status): $message';
}

abstract final class VideoCodec {
  static const int h264 = 0;
  static const int hevc = 1;
}

class MonitorInfo {
  const MonitorInfo({
    required this.index,
    this.adapterIndex = 0,
    this.outputIndex = 0,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.width,
    required this.height,
    this.rotationDeg = 0,
    this.isPrimary = false,
    this.isAttached = true,
    this.adapterName = '',
    this.deviceName = '',
  });
  final int index, adapterIndex, outputIndex;
  final int left, top, right, bottom, width, height, rotationDeg;
  final bool isPrimary, isAttached;
  final String adapterName, deviceName;
}

class CaptureConfig {
  const CaptureConfig({
    this.monitorIndex = -1,
    this.targetWidth = 0,
    this.targetHeight = 0,
    this.fps = 60,
    this.bitrateBps = 8000000,
    this.gopSize = 0,
    this.codec = VideoCodec.h264,
    this.preferHardware = true,
    this.compositeCursor = true,
  });
  final int monitorIndex, targetWidth, targetHeight, fps, bitrateBps, gopSize, codec;
  final bool preferHardware, compositeCursor;
}

class EncodedPacket {
  const EncodedPacket({
    required this.data,
    required this.width,
    required this.height,
    required this.isKeyframe,
    this.codec = VideoCodec.h264,
    this.isHardware = false,
    this.pointerVisible = false,
    this.pointerX = 0,
    this.pointerY = 0,
    this.timestampUs = 0,
    this.backendName = '',
  });

  /// Annex-B bitstream (IDR packets are prefixed with SPS/PPS or VPS/SPS/PPS).
  final Uint8List data;
  final int width, height, codec, pointerX, pointerY, timestampUs;
  final bool isKeyframe, isHardware, pointerVisible;
  final String backendName;
}

class DirtyRect {
  const DirtyRect(this.x, this.y, this.width, this.height);
  final int x, y, width, height;
}

class DirtyJpeg {
  const DirtyJpeg({
    required this.jpeg,
    required this.frameWidth,
    required this.frameHeight,
    this.rects = const <DirtyRect>[],
    this.isFullFrame = true,
    this.pointerVisible = false,
    this.pointerX = 0,
    this.pointerY = 0,
    this.timestampUs = 0,
  });
  final Uint8List jpeg;
  final int frameWidth, frameHeight, pointerX, pointerY, timestampUs;
  final List<DirtyRect> rects;
  final bool isFullFrame, pointerVisible;
}

class SystemMetrics {
  const SystemMetrics({
    this.cpuPercent = 0.0,
    this.ramTotalGb = 0.0,
    this.ramUsedGb = 0.0,
    this.diskPercent = 0.0,
  });

  final double cpuPercent;
  final double ramTotalGb;
  final double ramUsedGb;
  final double diskPercent;
}

class BgraThumbnail {
  const BgraThumbnail(this.bgra, this.width, this.height, this.stride);
  final Uint8List bgra;
  final int width, height, stride;
}

class HwProbeResult {
  const HwProbeResult({
    required this.status,
    this.backendName = '',
    this.isHardware = false,
    this.encodedBytes = 0,
  });
  final int status;
  final String backendName;
  final bool isHardware;
  final int encodedBytes;
}

/// One DXGI capture + encode session. Calls may take up to `timeoutMs`.
abstract class CaptureSession {
  /// Next encoded packet, or `null` on timeout / unchanged frame / encoder needs more input.
  /// Throws [NativeException] on hard errors (e.g. `accessLost`; caller recreates session).
  Future<EncodedPacket?> encodeNext({int timeoutMs = 100});

  /// JPEG fallback with coalesced dirty rects (`null` on timeout / no change).
  Future<DirtyJpeg?> dirtyJpeg({
    int timeoutMs = 100,
    int quality = 70,
    int maxDirtyRects = 64,
  });

  Future<BgraThumbnail?> grabThumbnailBgra({int timeoutMs = 200, int maxBytes = 8 * 1024 * 1024});

  void reconfigure(CaptureConfig config);

  /// Async variant that runs reconfiguration on the capture worker thread when supported.
  Future<void> reconfigureAsync(CaptureConfig config) async {
    reconfigure(config);
  }

  void setBitrate(int bitrateBps);
  void requestKeyframe();
  void destroy();

  /// Awaits graceful drain & destruction of any underlying capture worker.
  Future<void> destroyAsync() async {
    destroy();
  }

  bool get isDestroyed;
}

abstract final class MouseAction {
  static const int moveAbs = 0, moveRel = 1, down = 2, up = 3, click = 4, dblclick = 5, wheel = 6, hwheel = 7;
}

abstract final class MouseButton {
  static const int none = 0, left = 1, right = 2, middle = 3, x1 = 4, x2 = 5;
}

abstract final class KeyAction {
  static const int down = 0, up = 1, press = 2, unicode = 3;
}

abstract final class TouchFlags {
  static const int down = 0x01, update = 0x02, up = 0x04, cancel = 0x08;
}

class MouseInput {
  /// Sentinel indicating no pointer reposition should be injected.
  static const int kMouseNoCoord = -2147483648;

  const MouseInput({
    required this.action,
    this.button = MouseButton.none,
    this.x = kMouseNoCoord,
    this.y = kMouseNoCoord,
    this.wheelDelta = 0,
    this.isNormalized = false,
  });
  final int action, button, x, y, wheelDelta;
  final bool isNormalized;
}

class KeyInput {
  const KeyInput({
    required this.action,
    this.vk = 0,
    this.scancode = 0,
    this.extended = false,
    this.text,
  });
  final int action, vk, scancode;
  final bool extended;
  final String? text;
}

class TouchPoint {
  const TouchPoint({
    required this.id,
    required this.flags,
    required this.x,
    required this.y,
    this.pressure = 0,
    this.radiusPx = 0,
  });
  final int id, flags, x, y, pressure, radiusPx;
}

class ClipboardContent {
  const ClipboardContent(this.text, this.seq);
  final String text;
  final int seq;
}

class ExecOptions {
  const ExecOptions({
    this.executable,
    required this.commandLine,
    this.workingDir,
    this.timeoutMs = 30000,
    this.memoryLimitBytes = 0,
    this.hideWindow = true,
  });
  final String? executable;
  final String commandLine;
  final String? workingDir;
  final int timeoutMs, memoryLimitBytes;
  final bool hideWindow;
}

class ExecResult {
  const ExecResult({
    required this.exitCode,
    this.timedOut = false,
    this.stdout = '',
    this.stderr = '',
  });
  final int exitCode;
  final bool timedOut;
  final String stdout, stderr;
}

abstract final class TrayMenuId {
  static const int open = 1001, copyEndpoint = 1002, copyPin = 1003, togglePause = 1004, toggleView = 1005, exit = 1099;
}

class TrayConfig {
  const TrayConfig({
    this.tooltip = 'AI NetController Host',
    this.iconPath,
    this.isPaused = false,
    this.isViewOnly = false,
  });
  final String tooltip;
  final String? iconPath;
  final bool isPaused, isViewOnly;
}

class InstallRegOptions {
  const InstallRegOptions({
    required this.targetExe,
    required this.appVersion,
    this.iconPath,
    this.aumid,
    this.createDesktopShortcut = false,
    this.createStartMenuShortcut = true,
    this.enableAutostart = false,
    this.registerUninstall = true,
    this.uninstall = false,
  });
  final String targetExe, appVersion;
  final String? iconPath, aumid;
  final bool createDesktopShortcut, createStartMenuShortcut, enableAutostart, registerUninstall, uninstall;
}

/// The single seam between the daemon and Win32/GPU. Never throws for "not available":
/// check [isAvailable] / capability getters, methods throw [NativeException] with
/// `NativeStatus.notSupported` when a feature is missing.
abstract class NativeApi {
  /// True when the real `ainet_native.dll` is loaded and ABI-compatible.
  bool get isAvailable;

  /// e.g. `ainet_native.dll v1`, `fake`, `headless`.
  String get backendLabel;
  int get abiVersion;
  String get lastError;

  /// AEAD backend for ainet_core (native ChaCha20-Poly1305 when loaded, pure-Dart otherwise).
  AeadBackend get aeadBackend;

  // --- capture / encode ---
  List<MonitorInfo> enumMonitors();
  CaptureSession createCapture(CaptureConfig config);
  HwProbeResult probeHwEncoder({int codec = VideoCodec.h264, int width = 1280, int height = 720, bool preferHardware = true});

  // --- input ---
  void sendMouse(MouseInput input);
  void sendKey(KeyInput input);
  void sendTouch(List<TouchPoint> points);

  // --- clipboard ---
  ClipboardContent? clipboardGet({int maxBytes = 524288});
  int clipboardSet(String text);
  bool clipboardIsEcho(int seq);

  /// Starts a `WM_CLIPBOARDUPDATE` listener. Callback receives (text, seq).
  void clipboardWatchStart(void Function(String text, int seq) onChange);
  void clipboardWatchStop();

  // --- DPAPI (`dpapi_v1:` + entropy `AI_NetController_Config_DPAPI_v1`) ---
  String? dpapiSeal(String plaintext);

  /// Unseals `dpapi_v1:...`; plain (non-prefixed) input is returned unchanged. `null` on failure.
  String? dpapiUnseal(String sealedOrPlain);

  // --- job object / sandbox ---
  /// Memory-capped job; assigned process tree is killed when closed. Returns opaque handle id.
  int jobCreate(int memoryLimitBytes);
  void jobAssignCurrent(int job);
  void jobAssignPid(int job, int pid);
  void jobDestroy(int job);
  Future<ExecResult> execSandboxed(ExecOptions options);
  int spawnDetached(String executable, {String arguments = '', String? workingDir});

  // --- tray ---
  void trayStart(TrayConfig config, void Function(int menuId) onMenu);
  void trayUpdate(TrayConfig config);
  void trayStop();

  // --- system metrics & power ---
  SystemMetrics? getSystemMetrics();
  bool lockWorkstation();

  // --- install / AUMID / MOTW ---
  void setAumid(String aumid);
  void registerInstall(InstallRegOptions options);
  void writeMotwAds(String filePath, {int zoneId = 3});

  /// Releases native resources (capture sessions, clipboard watcher, tray, jobs).
  void dispose();
}
