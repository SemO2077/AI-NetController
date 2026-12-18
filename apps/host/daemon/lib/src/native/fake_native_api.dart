/// Deterministic in-memory [NativeApi] for headless/CI fallback and tests.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart'
    show AeadBackend, PureDartChaCha20Poly1305Backend;

import 'native_api.dart';

/// Minimal valid 1x1 JPEG bytes (SOI..EOI) for deterministic fake frames/snapshots.
final Uint8List kMinimalValidJpeg = Uint8List.fromList(<int>[
  0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01,
  0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xDB, 0x00, 0x43,
  0x00, 0x08, 0x06, 0x06, 0x07, 0x06, 0x05, 0x08, 0x07, 0x07, 0x07, 0x09,
  0x09, 0x08, 0x0A, 0x0C, 0x14, 0x0D, 0x0C, 0x0B, 0x0B, 0x0C, 0x19, 0x12,
  0x13, 0x0F, 0x14, 0x1D, 0x1A, 0x1F, 0x1E, 0x1D, 0x1A, 0x1C, 0x1C, 0x20,
  0x24, 0x2E, 0x27, 0x20, 0x22, 0x2C, 0x23, 0x1C, 0x1C, 0x28, 0x37, 0x29,
  0x2C, 0x30, 0x31, 0x34, 0x34, 0x34, 0x1F, 0x27, 0x39, 0x3D, 0x38, 0x32,
  0x3C, 0x2E, 0x33, 0x34, 0x32, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x01,
  0x00, 0x01, 0x01, 0x01, 0x11, 0x00, 0xFF, 0xC4, 0x00, 0x14, 0x00, 0x01,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x09, 0xFF, 0xC4, 0x00, 0x14, 0x10, 0x01, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00,
  0xD2, 0xCF, 0x20, 0xFF, 0xD9,
]);

/// Synthetic H.264 Annex-B IDR payload (SPS + PPS + IDR NAL start codes).
final Uint8List kSyntheticH264Idr = Uint8List.fromList(<int>[
  0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xC0, 0x1E, 0xD9, 0x00,
  0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x38, 0x80,
  0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0x10,
]);

/// Synthetic H.264 Annex-B P-frame NAL.
final Uint8List kSyntheticH264Delta = Uint8List.fromList(<int>[
  0x00, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x24, 0x6C,
]);

class FakeCaptureSession implements CaptureSession {
  FakeCaptureSession(this.config, {this.emitFrames = true});

  CaptureConfig config;
  final bool emitFrames;
  bool _destroyed = false;
  bool _nextKeyframe = true;
  int _frameIndex = 0;

  @override
  bool get isDestroyed => _destroyed;

  @override
  Future<EncodedPacket?> encodeNext({int timeoutMs = 100}) async {
    if (_destroyed) {
      throw NativeException(NativeStatus.invalidArg, 'CaptureSession destroyed');
    }
    if (!emitFrames) return null;
    final bool isKey = _nextKeyframe || (_frameIndex % 60 == 0);
    _nextKeyframe = false;
    _frameIndex++;
    return EncodedPacket(
      data: Uint8List.fromList(isKey ? kSyntheticH264Idr : kSyntheticH264Delta),
      width: config.targetWidth > 0 ? config.targetWidth : 1920,
      height: config.targetHeight > 0 ? config.targetHeight : 1080,
      isKeyframe: isKey,
      codec: config.codec,
      isHardware: false,
      pointerVisible: true,
      pointerX: 100,
      pointerY: 100,
      timestampUs: DateTime.now().microsecondsSinceEpoch,
      backendName: 'fake-h264',
    );
  }

  @override
  Future<DirtyJpeg?> dirtyJpeg({
    int timeoutMs = 100,
    int quality = 70,
    int maxDirtyRects = 64,
  }) async {
    if (_destroyed) {
      throw NativeException(NativeStatus.invalidArg, 'CaptureSession destroyed');
    }
    if (!emitFrames) return null;
    final bool full = _nextKeyframe || _frameIndex == 0;
    _nextKeyframe = false;
    _frameIndex++;
    final int w = config.targetWidth > 0 ? config.targetWidth : 1920;
    final int h = config.targetHeight > 0 ? config.targetHeight : 1080;
    return DirtyJpeg(
      jpeg: Uint8List.fromList(kMinimalValidJpeg),
      frameWidth: w,
      frameHeight: h,
      rects: full ? const <DirtyRect>[] : const <DirtyRect>[DirtyRect(0, 0, 64, 64)],
      isFullFrame: full,
      pointerVisible: true,
      pointerX: 100,
      pointerY: 100,
      timestampUs: DateTime.now().microsecondsSinceEpoch,
    );
  }

  @override
  Future<BgraThumbnail?> grabThumbnailBgra({
    int timeoutMs = 200,
    int maxBytes = 8 * 1024 * 1024,
  }) async {
    if (_destroyed) return null;
    return BgraThumbnail(Uint8List(4 * 4 * 4), 4, 4, 16);
  }

  @override
  void reconfigure(CaptureConfig next) {
    config = next;
    _nextKeyframe = true;
  }

  @override
  Future<void> reconfigureAsync(CaptureConfig next) async {
    reconfigure(next);
  }

  @override
  void setBitrate(int bitrateBps) {
    config = CaptureConfig(
      monitorIndex: config.monitorIndex,
      targetWidth: config.targetWidth,
      targetHeight: config.targetHeight,
      fps: config.fps,
      bitrateBps: bitrateBps,
      gopSize: config.gopSize,
      codec: config.codec,
      preferHardware: config.preferHardware,
      compositeCursor: config.compositeCursor,
    );
  }

  @override
  void requestKeyframe() {
    _nextKeyframe = true;
  }

  @override
  void destroy() {
    _destroyed = true;
  }

  @override
  Future<void> destroyAsync() async {
    destroy();
  }
}

class FakeNativeApi implements NativeApi {
  FakeNativeApi({
    this.headlessFallback = false,
    this.simulateDpapi = false,
    bool? emitFakeFrames,
    String lastError = '',
    this.systemMetrics,
    Future<ExecResult> Function(ExecOptions options)? execHandler,
    List<MonitorInfo>? monitors,
  })  : emitFakeFrames = emitFakeFrames ?? !headlessFallback,
        _lastError = lastError,
        _execHandler = execHandler,
        _monitors = monitors ??
            const <MonitorInfo>[
              MonitorInfo(
                index: 0,
                left: 0,
                top: 0,
                right: 1920,
                bottom: 1080,
                width: 1920,
                height: 1080,
                isPrimary: true,
                adapterName: 'Virtual Headless Display',
                deviceName: r'\\.\DISPLAY1',
              ),
            ];

  final bool headlessFallback;
  final bool simulateDpapi;
  final bool emitFakeFrames;
  final String _lastError;
  SystemMetrics? systemMetrics;
  final Future<ExecResult> Function(ExecOptions options)? _execHandler;
  final List<MonitorInfo> _monitors;
  int lockWorkstationCalls = 0;

  final PureDartChaCha20Poly1305Backend _aead = PureDartChaCha20Poly1305Backend();

  final List<MouseInput> recordedMouse = <MouseInput>[];
  final List<KeyInput> recordedKeys = <KeyInput>[];
  final List<List<TouchPoint>> recordedTouches = <List<TouchPoint>>[];
  final List<String> recordedMotwPaths = <String>[];
  final List<InstallRegOptions> recordedInstalls = <InstallRegOptions>[];
  final List<ExecOptions> recordedExecs = <ExecOptions>[];
  String? lastAumid;
  TrayConfig? lastTrayConfig;
  void Function(int menuId)? _trayMenuCb;
  void Function(String text, int seq)? _clipWatchCb;

  String _clipboard = '';
  int _clipboardSeq = 0;
  int _lastSelfClipSeq = -1;
  int _nextJobId = 1;
  final Set<int> _activeJobs = <int>{};

  @override
  bool get isAvailable => false;

  @override
  String get backendLabel => headlessFallback ? 'headless' : 'fake';

  @override
  int get abiVersion => 0;

  @override
  String get lastError => _lastError;

  @override
  AeadBackend get aeadBackend => _aead;

  @override
  List<MonitorInfo> enumMonitors() => List<MonitorInfo>.unmodifiable(_monitors);

  @override
  CaptureSession createCapture(CaptureConfig config) =>
      FakeCaptureSession(config, emitFrames: emitFakeFrames);

  @override
  HwProbeResult probeHwEncoder({
    int codec = VideoCodec.h264,
    int width = 1280,
    int height = 720,
    bool preferHardware = true,
  }) {
    return HwProbeResult(
      status: headlessFallback ? NativeStatus.notSupported : NativeStatus.ok,
      backendName: headlessFallback ? '' : 'fake-sw-encoder',
      isHardware: false,
      encodedBytes: headlessFallback ? 0 : kSyntheticH264Idr.length,
    );
  }

  @override
  void sendMouse(MouseInput input) {
    recordedMouse.add(input);
  }

  @override
  void sendKey(KeyInput input) {
    recordedKeys.add(input);
  }

  @override
  void sendTouch(List<TouchPoint> points) {
    recordedTouches.add(List<TouchPoint>.from(points));
  }

  @override
  ClipboardContent? clipboardGet({int maxBytes = 524288}) =>
      ClipboardContent(_clipboard, _clipboardSeq);

  @override
  int clipboardSet(String text) {
    _clipboard = text;
    _clipboardSeq++;
    _lastSelfClipSeq = _clipboardSeq;
    return _clipboardSeq;
  }

  /// Simulates an external host clipboard change (non-echo) for tests.
  void simulateExternalClipboard(String text) {
    _clipboard = text;
    _clipboardSeq++;
    _clipWatchCb?.call(text, _clipboardSeq);
  }

  @override
  bool clipboardIsEcho(int seq) => seq == _lastSelfClipSeq;

  @override
  void clipboardWatchStart(void Function(String text, int seq) onChange) {
    _clipWatchCb = onChange;
  }

  @override
  void clipboardWatchStop() {
    _clipWatchCb = null;
  }

  @override
  String? dpapiSeal(String plaintext) {
    if (!simulateDpapi) return null;
    if (plaintext.startsWith('dpapi_v1:')) return plaintext;
    return 'dpapi_v1:${base64Encode(utf8.encode(plaintext))}';
  }

  @override
  String? dpapiUnseal(String sealedOrPlain) {
    if (!sealedOrPlain.startsWith('dpapi_v1:')) return sealedOrPlain;
    if (!simulateDpapi) return null;
    try {
      return utf8.decode(base64Decode(sealedOrPlain.substring('dpapi_v1:'.length)));
    } catch (_) {
      return null;
    }
  }

  @override
  int jobCreate(int memoryLimitBytes) {
    final int id = _nextJobId++;
    _activeJobs.add(id);
    return id;
  }

  @override
  void jobAssignCurrent(int job) {}

  @override
  void jobAssignPid(int job, int pid) {}

  @override
  void jobDestroy(int job) {
    _activeJobs.remove(job);
  }

  @override
  Future<ExecResult> execSandboxed(ExecOptions options) async {
    recordedExecs.add(options);
    if (_execHandler != null) {
      return _execHandler(options);
    }
    if (!headlessFallback) {
      return ExecResult(
        exitCode: 0,
        stdout: 'fake-exec: ${options.commandLine}',
      );
    }
    // Headless runtime fallback using Process.run with timeout and scrubbed env.
    final int timeoutMs = options.timeoutMs > 0 ? options.timeoutMs : 15000;
    final String exe = options.executable ??
        (Platform.isWindows ? 'cmd.exe' : '/bin/sh');
    final List<String> args = options.executable != null
        ? _splitSimpleArgs(options.commandLine)
        : (Platform.isWindows
            ? <String>['/c', options.commandLine]
            : <String>['-c', options.commandLine]);
    try {
      final ProcessResult r = await Process.run(
        exe,
        args,
        workingDirectory: options.workingDir,
        runInShell: false,
      ).timeout(Duration(milliseconds: timeoutMs));
      return ExecResult(
        exitCode: r.exitCode,
        stdout: r.stdout?.toString() ?? '',
        stderr: r.stderr?.toString() ?? '',
      );
    } on TimeoutException {
      return const ExecResult(exitCode: -1, timedOut: true, stderr: 'Timed out');
    } catch (e) {
      return ExecResult(exitCode: -1, stderr: e.toString());
    }
  }

  static List<String> _splitSimpleArgs(String cmd) {
    final List<String> parts = <String>[];
    final RegExp re = RegExp(r'"([^"]*)"|(\S+)');
    for (final RegExpMatch m in re.allMatches(cmd)) {
      parts.add(m.group(1) ?? m.group(2) ?? '');
    }
    return parts;
  }

  @override
  int spawnDetached(String executable,
      {String arguments = '', String? workingDir}) {
    return 0;
  }

  @override
  void trayStart(TrayConfig config, void Function(int menuId) onMenu) {
    lastTrayConfig = config;
    _trayMenuCb = onMenu;
  }

  @override
  void trayUpdate(TrayConfig config) {
    lastTrayConfig = config;
  }

  /// Simulates clicking a system tray menu item in tests.
  void simulateTrayMenu(int menuId) {
    _trayMenuCb?.call(menuId);
  }

  @override
  void trayStop() {
    _trayMenuCb = null;
  }

  @override
  SystemMetrics? getSystemMetrics() => systemMetrics;

  @override
  bool lockWorkstation() {
    lockWorkstationCalls++;
    return true;
  }

  @override
  void setAumid(String aumid) {
    lastAumid = aumid;
  }

  @override
  void registerInstall(InstallRegOptions options) {
    recordedInstalls.add(options);
  }

  @override
  void writeMotwAds(String filePath, {int zoneId = 3}) {
    recordedMotwPaths.add(filePath);
  }

  @override
  void dispose() {
    _clipWatchCb = null;
    _trayMenuCb = null;
    _activeJobs.clear();
    _aead.dispose();
  }
}
