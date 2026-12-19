/// Unified WebSocket / WSS Host Daemon Server (port 8765).
///
/// Replaces `agent/agent.py` with full binary & JSON opcode parity, per-client
/// [ClientSession] strictly-ordered TX queue, X25519+HKDF+AEAD vault,
/// `CommandAstFirewall` + host-side HITL approval, GPU capture / dirty-JPEG
/// streaming, echo-free clipboard, SendInput, chrooted file transfer,
/// `OP_HELLO`, `OP_UPDATE_TRIGGER`, `OP_AI_CONTROL`, and `OP_LLM_STREAM`.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ainet_core/ai.dart' show AppCandidate, HostAiMemory, HostMemoryStore;
import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:ainet_core/security.dart';
import 'package:ainet_core/updater.dart' show compareSemver;
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:http/http.dart' as http;

import '../config/daemon_config.dart';
import '../discovery/discovery_service.dart';
import '../native/fake_native_api.dart' show kMinimalValidJpeg;
import '../native/native_api.dart';
import '../tls/tls_manager.dart';
import '../update/self_updater.dart';
import 'abr_manager.dart';
import 'client_session.dart';
import 'hitl_manager.dart';
import 'host_file_writer.dart';
import 'host_inspector.dart';
import 'key_codes.dart';

class DaemonLogEntry {
  const DaemonLogEntry({
    required this.timestamp,
    required this.level,
    required this.message,
  });

  final String timestamp;
  final String level;
  final String message;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'timestamp': timestamp,
        'time': timestamp,
        'level': level,
        'message': message,
      };
}

class HostWsServer {
  HostWsServer({
    required this.configManager,
    required this.nativeApi,
    required this.hitlManager,
    required this.selfUpdater,
    required this.memoryStore,
    this.hostOverride,
    this.portOverride,
    this.enableDiscovery = true,
    this.enableMdns = true,
    this.enableTray = false,
    this.enableTelemetryLoop = true,
    this.enableStreamLoop = true,
    this.healthFilePath,
    this.downloadDir,
    this.appVersion = kDefaultAppVersion,
    this.onRequestExit,
  })  : fileWriter = HostFileWriter(
          downloadDir: downloadDir,
          nativeApi: nativeApi,
        ),
        abrManager = StreamAbrManager();

  static const int kMaxConcurrentClients = 16;
  static const int kMaxConnectionsPerIp = 6;
  static const int kMaxNonceAgeSec = 60;
  static const int kMaxLogs = 200;
  static const int kMaxRateLimitIps = 512;

  static final RegExp _pasteCtrlRe = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]');
  static final RegExp _llmModelRe = RegExp(r'^[A-Za-z0-9._:/@-]{1,160}$');
  static final RegExp _leadingVRe = RegExp(r'^v');

  final DaemonConfigManager configManager;
  final NativeApi nativeApi;
  final HitlManager hitlManager;
  final SelfUpdater selfUpdater;
  final HostMemoryStore memoryStore;
  final HostFileWriter fileWriter;
  final StreamAbrManager abrManager;

  final String? hostOverride;
  final int? portOverride;
  final bool enableDiscovery;
  final bool enableMdns;
  final bool enableTray;
  final bool enableTelemetryLoop;
  final bool enableStreamLoop;
  final String? healthFilePath;
  final Directory? downloadDir;
  final String appVersion;
  final void Function(int exitCode)? onRequestExit;

  final Random _rng = Random.secure();
  final Map<String, ClientSession> _sessions = <String, ClientSession>{};
  final Map<String, List<int>> _failedAuthByIp = <String, List<int>>{};
  final Map<String, List<int>> _pairInitByIp = <String, List<int>>{};
  final Map<String, ({int count, int lockedUntilMs})> _pinFailuresByIp =
      <String, ({int count, int lockedUntilMs})>{};
  final ListQueue<DaemonLogEntry> _logs = ListQueue<DaemonLogEntry>();

  HttpServer? _server;
  DiscoveryService? _discovery;
  Timer? _telemetryTimer;
  Timer? _streamTimer;
  Timer? _clipboardPollTimer;
  int _lastObservedClipSeq = -1;
  CaptureSession? _captureSession;
  Uint8List? _lastFullJpegCache;
  int _lastFullJpegAtMs = 0;
  Future<Uint8List?>? _snapshotInFlight;
  bool _streamTickInFlight = false;
  final Stopwatch _streamClock = Stopwatch()..start();
  int _nextFrameDeadlineUs = 0;
  int _currentStreamTargetFps = 60;
  int _activeCapWidth = 0;
  int _activeCapHeight = 0;
  int _activeCapFps = 0;
  int _activeCapCodec = VideoCodec.h264;
  int _activeCapBitrateBps = 0;
  bool _activeCapCursorEnabled = true;
  int _lastBitrateUpdateMs = 0;
  int _captureErrorBackoffMs = 0;
  int _nextCaptureRetryMs = 0;
  int _droppedFrames = 0;
  bool _encodersProbed = false;
  bool _hwAccel = false;
  List<MonitorInfo> _monitorsCache = const <MonitorInfo>[];
  final List<ClientSession> _readyScratch = <ClientSession>[];
  final Uint8List _dirtyTileHeaderScratch = Uint8List(12);
  http.Client? _llmHttpClient;
  bool _trayStarted = false;
  bool _lastTrayPaused = false;
  bool _lastTrayViewOnly = false;
  void Function(Map<String, dynamic>)? _configListener;

  bool _running = false;
  bool _tlsActive = false;
  String _tlsFingerprint = '';
  int _startedAtMs = 0;
  int _activeMonitorIndex = 1; // 1-based externally (matches agent.py)
  int _cachedMonitorCount = 1;
  int _commandsExecuted = 0;
  int _exitCode = 0;

  // Real live FPS measurement
  int _framesWindowCount = 0;
  int _framesWindowStartMs = 0;
  double _captureFps = 0.0;
  int _activeCodecId = FrameCodec.jpeg;
  String _hwEncoderName = '';
  bool _h264Available = false;
  bool _hevcAvailable = false;

  String _localIpCache = '127.0.0.1';
  int _activeLeft = 0;
  int _activeTop = 0;
  int _activeWidth = 1920;
  int _activeHeight = 1080;

  bool get isRunning => _running;
  bool get configListenerRegistered => _configListener != null;
  bool get trayStarted => _trayStarted;
  bool get tlsActive => _tlsActive;
  String get tlsFingerprint => _tlsFingerprint;
  int get boundPort => _server?.port ?? (portOverride ?? (config['port'] as int? ?? kDefaultWsPort));
  int? get boundUdpDiscoveryPort => _discovery?.boundUdpPort;
  bool get mdnsActive => _discovery?.mdnsActive ?? false;
  double get captureFps => _captureFps;
  int get activeMonitorIndex => _activeMonitorIndex;
  int get monitorsCount => _cachedMonitorCount;
  int get commandsExecuted => _commandsExecuted;
  int get exitCode => _exitCode;
  String get localIp => _localIpCache;
  bool get h264Available => _h264Available;
  bool get hevcAvailable => _hevcAvailable;
  bool get hwAccel => _hwAccel;
  String get hwEncoderName => _hwEncoderName;
  String get activeCodecName => FrameCodec.nameOf(_activeCodecId);
  int get droppedFrames => _droppedFrames;
  int get activeCapBitrateBps => _activeCapBitrateBps;
  int get activeCapWidth => _activeCapWidth > 0 ? _activeCapWidth : _activeWidth;
  int get activeCapHeight => _activeCapHeight > 0 ? _activeCapHeight : _activeHeight;

  Map<String, dynamic> get streamTelemetryJson {
    final List<Map<String, dynamic>> monitorsJson = _monitorsCache.isNotEmpty
        ? _monitorsCache
            .map((MonitorInfo m) => <String, dynamic>{
                  'index': m.index + 1,
                  'name': m.deviceName.isNotEmpty
                      ? m.deviceName
                      : 'Display ${m.index + 1}',
                  'width': m.width,
                  'height': m.height,
                  'left': m.left,
                  'top': m.top,
                  'isPrimary': m.isPrimary,
                  'dpi': 96,
                })
            .toList()
        : <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 1,
              'name': 'Display 1',
              'width': _activeWidth,
              'height': _activeHeight,
              'left': _activeLeft,
              'top': _activeTop,
              'isPrimary': true,
              'dpi': 96,
            },
          ];
    final bool isPaused = config['paused'] == true || !_running;
    final bool hasLiveViewer = _sessions.values.any(
      (ClientSession s) => s.authenticated && !s.streamPaused && abrManager.getProfile(s.id).streamEnabled,
    );
    return <String, dynamic>{
      'active': !isPaused && hasLiveViewer && _captureSession != null,
      'paused': isPaused,
      'codec': FrameCodec.nameOf(_activeCodecId),
      'codecPolicy': abrManager.codecPolicy,
      'encoderName': _hwEncoderName.isNotEmpty
          ? _hwEncoderName
          : (nativeApi.isAvailable ? 'WIC Dirty-JPEG' : nativeApi.backendLabel),
      'h264Available': _h264Available,
      'hevcAvailable': _hevcAvailable,
      'hwAccel': _hwAccel,
      'captureFps': _captureFps,
      'targetFps': abrManager.defaultFps,
      'width': activeCapWidth,
      'height': activeCapHeight,
      'bitrateKbps': _activeCapBitrateBps > 0 ? (_activeCapBitrateBps ~/ 1000) : 0,
      'droppedFrames': _droppedFrames,
      'activeMonitorIndex': _activeMonitorIndex,
      'cursorEnabled': abrManager.cursorEnabled,
      'monitors': monitorsJson,
    };
  }

  /// Applies host-level streaming settings from `config.json`.
  void applyStreamConfig(Map<String, dynamic> cfg) {
    final Object? rawFps = cfg['target_fps'];
    if (rawFps is num) {
      abrManager.setTargetFps(rawFps.toInt());
      _currentStreamTargetFps = abrManager.defaultFps;
    }
    final Object? rawPolicy = cfg['codec_policy'];
    if (rawPolicy is String && rawPolicy.trim().isNotEmpty) {
      abrManager.setCodecPolicy(rawPolicy);
    }
    final Object? rawCursor = cfg['cursor_enabled'];
    if (rawCursor is bool) {
      abrManager.setCursorEnabled(rawCursor);
    }
    final Object? rawMon = cfg['active_monitor'];
    if (rawMon is num && rawMon.toInt() >= 1) {
      _activeMonitorIndex = rawMon.toInt();
    }
  }

  void setTargetFps(int fps) {
    abrManager.setTargetFps(fps);
    _currentStreamTargetFps = abrManager.defaultFps;
  }

  void setCodecPolicy(String policy) {
    abrManager.setCodecPolicy(policy);
    _captureErrorBackoffMs = 0;
    _nextCaptureRetryMs = 0;
    _triggerKeyframeResync();
    addLog('INFO', 'Codec policy set to ${abrManager.codecPolicy.toUpperCase()}.');
  }

  void setCursorEnabled(bool enabled) {
    abrManager.setCursorEnabled(enabled);
    _triggerKeyframeResync();
    addLog('INFO', 'Cursor capture ${enabled ? "enabled" : "disabled"}.');
  }

  void selectMonitor(int monitor1Based) {
    _switchActiveMonitor(monitor1Based);
    addLog('INFO', 'Active capture monitor switched to Display $_activeMonitorIndex.');
  }

  void forceKeyframe() {
    _triggerKeyframeResync();
    addLog('INFO', 'Forced IDR keyframe resync.');
  }

  Future<void> _destroyCaptureSessionAsync() async {
    final CaptureSession? old = _captureSession;
    _captureSession = null;
    if (old != null) {
      await old.destroyAsync();
    }
  }

  void restartCapture() {
    unawaited(_destroyCaptureSessionAsync());
    _lastFullJpegCache = null;
    _lastFullJpegAtMs = 0;
    _captureErrorBackoffMs = 0;
    _nextCaptureRetryMs = 0;
    _encodersProbed = false;
    _hwEncoderName = '';
    _hwAccel = false;
    _activeCapWidth = 0;
    _activeCapHeight = 0;
    _activeCapFps = 0;
    _activeCapBitrateBps = 0;
    _triggerKeyframeResync();
    addLog('INFO', 'Capture pipeline reset; will re-probe and restart on next frame.');
  }

  Map<String, dynamic> probeEncodersNow() {
    _refreshMonitorCache();
    _probeEncodersSafe(force: true);
    return <String, dynamic>{
      'h264Available': _h264Available,
      'hevcAvailable': _hevcAvailable,
      'hwAccel': _hwAccel,
      'encoderName': _hwEncoderName,
      'codecPolicy': abrManager.codecPolicy,
    };
  }

  Future<void> setMdnsEnabled(bool enabled) async {
    await _discovery?.setMdnsEnabled(enabled);
  }

  int get uptimeSec {
    if (_startedAtMs <= 0) return 0;
    return ((DateTime.now().millisecondsSinceEpoch - _startedAtMs) ~/ 1000)
        .clamp(0, 1 << 31);
  }

  Map<String, dynamic> get config => configManager.currentView;

  bool get _hasAuthenticatedSessions {
    for (final ClientSession s in _sessions.values) {
      if (s.authenticated) return true;
    }
    return false;
  }

  int get _authenticatedCount {
    int count = 0;
    for (final ClientSession s in _sessions.values) {
      if (s.authenticated) count++;
    }
    return count;
  }

  List<ClientSession> get allSessions =>
      List<ClientSession>.unmodifiable(_sessions.values);

  List<ClientSession> get authenticatedSessions =>
      _sessions.values.where((ClientSession s) => s.authenticated).toList();

  List<Map<String, dynamic>> get logsJson =>
      _logs.map((DaemonLogEntry e) => e.toJson()).toList();

  void addLog(String level, String message) {
    final DateTime now = DateTime.now();
    final String ts =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    _logs.addFirst(DaemonLogEntry(timestamp: ts, level: level, message: message));
    while (_logs.length > kMaxLogs) {
      _logs.removeLast();
    }
  }

  void clearLogs() {
    _logs.clear();
    addLog('INFO', 'Daemon log buffer cleared.');
  }

  Future<void> start() async {
    if (_running) return;
    configManager.loadOrInitialize();
    _startedAtMs = DateTime.now().millisecondsSinceEpoch;
    _framesWindowStartMs = _startedAtMs;
    _localIpCache = await HostInspector.detectPrimaryLanIp();

    // Probe monitors lazily (only when capture/display-enum is requested) and
    // probe H.264/HEVC lazily on first active stream (never blindly assume HEVC).
    applyStreamConfig(config);
    if (!nativeApi.isAvailable) {
      _refreshMonitorCache();
      _probeEncodersSafe();
    } else {
      _refreshMonitorCache();
      _h264Available = false;
      _hevcAvailable = false;
      _encodersProbed = false;
    }

    final Map<String, dynamic> cfg = config;
    final String bindHost =
        hostOverride ?? (cfg['bind_host']?.toString() ?? '0.0.0.0');
    final int bindPort = portOverride ?? (cfg['port'] as int? ?? kDefaultWsPort);
    final bool requireTls = cfg['require_tls'] == true;
    final bool autoTls =
        requireTls || Platform.environment['AI_TLS_AUTO'] == '1';
    final bool hasEnvCert = (Platform.environment['AI_TLS_CERT'] ??
                Platform.environment['SSL_CERT_FILE'] ??
                '')
            .isNotEmpty &&
        (Platform.environment['AI_TLS_KEY'] ??
                Platform.environment['SSL_KEY_FILE'] ??
                '')
            .isNotEmpty;

    SecurityContext? securityContext;
    if (hasEnvCert || autoTls) {
      try {
        final ({SecurityContext context, TlsCertMaterial material}) built =
            await TlsManager.buildServerSecurityContext(
          certDir: configManager.appDataDir,
          extraIps: <String>[_localIpCache],
        );
        securityContext = built.context;
        _tlsFingerprint = built.material.fingerprintSha256Hex;
        _tlsActive = true;
        addLog('SECURITY', 'TLS active (ECDSA P-256 fp=${_tlsFingerprint.substring(0, 16)}...)');
      } catch (e) {
        if (requireTls) {
          rethrow;
        }
        addLog('WARN', 'TLS initialization skipped, using ws://: $e');
      }
    } else {
      _tlsFingerprint = TlsManager.readLocalCertFingerprint(configManager.appDataDir);
      _tlsActive = false;
    }

    final InternetAddress bindAddr = _resolveBindAddress(bindHost);
    if (securityContext != null) {
      _server = await HttpServer.bindSecure(
        bindAddr,
        bindPort,
        securityContext,
        shared: true,
      );
    } else {
      _server = await HttpServer.bind(bindAddr, bindPort, shared: true);
    }
    _running = true;

    _server!.listen(
      (HttpRequest req) => unawaited(_handleHttpUpgrade(req)),
      onError: (_) {},
    );

    if (enableDiscovery) {
      _discovery = DiscoveryService(
        metadataProvider: () => DiscoveryMetadata(
          hostname: Platform.localHostname,
          osName: _osDisplayName(),
          version: appVersion,
          wsPort: boundPort,
          localIp: _localIpCache,
          tlsEnabled: _tlsActive,
          tlsFingerprint: _tlsFingerprint,
          isPaused: config['paused'] == true,
          subnetGeofenceOnly: config['subnet_geofence_only'] != false,
        ),
        isIpBlacklisted: isIpBlacklisted,
        udpBindHost: bindHost,
        udpPort: (cfg['discovery_port'] as int?) ?? kDefaultDiscoveryUdpPort,
        enableUdp: cfg['udp_discovery_enabled'] != false,
        enableMdns: enableMdns && (cfg['mdns_enabled'] != false),
      );
      await _discovery!.start();
    }

    if (enableTray && nativeApi.isAvailable) {
      try {
        nativeApi.setAumid('AINetController.HostAgent.Daemon');
        final bool pausedNow = cfg['paused'] == true;
        final bool viewOnlyNow = cfg['view_only_mode'] == true;
        nativeApi.trayStart(
          TrayConfig(
            tooltip: 'AI NetController v$appVersion (:$boundPort)',
            isPaused: pausedNow,
            isViewOnly: viewOnlyNow,
          ),
          _handleTrayMenuCommand,
        );
        _trayStarted = true;
        _lastTrayPaused = pausedNow;
        _lastTrayViewOnly = viewOnlyNow;
      } catch (_) {}
    }

    _configListener = (Map<String, dynamic> updated) {
      _syncTrayState(updated);
    };
    configManager.addListener(_configListener!);

    // Echo-free host clipboard monitor: prefer native WM_CLIPBOARDUPDATE listener
    // when FfiNativeApi is active, falling back to 750ms polling on error.
    if (nativeApi.isAvailable) {
      bool watchStarted = false;
      try {
        nativeApi.clipboardWatchStart((String text, int seq) {
          if (!_running ||
              !_hasAuthenticatedSessions ||
              !configManager.clipboardSyncAllowed) {
            return;
          }
          _lastObservedClipSeq = seq;
          _onHostClipboardChanged(text, seq);
        });
        watchStarted = true;
      } catch (e) {
        addLog('WARN', 'Native clipboard watcher failed ($e); falling back to 750ms polling.');
      }
      if (!watchStarted) {
        _clipboardPollTimer = Timer.periodic(
          const Duration(milliseconds: 750),
          (_) => _pollHostClipboardOnce(),
        );
      }
    }

    // Write --health-file once listener is bound & ready for launcher_shim
    if (healthFilePath != null && healthFilePath!.isNotEmpty) {
      try {
        SelfUpdater.writeHealthFile(
          healthFilePath,
          version: appVersion,
          port: boundPort,
        );
      } catch (_) {}
    }

    if (enableTelemetryLoop) {
      _telemetryTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => unawaited(_broadcastTelemetry()),
      );
    }

    if (enableStreamLoop) {
      _startStreamLoop();
    }

    addLog(
      'INFO',
      'Host WS daemon listening on ${_tlsActive ? "wss" : "ws"}://$bindHost:$boundPort (${nativeApi.backendLabel})',
    );
  }

  void _handleTrayMenuCommand(int menuId) {
    switch (menuId) {
      case TrayMenuId.copyEndpoint:
        try {
          nativeApi.clipboardSet(
              '${_tlsActive ? "wss" : "ws"}://$_localIpCache:$boundPort');
        } catch (_) {}
      case TrayMenuId.copyPin:
        final String pin = (config['pairing_pin'] ?? '').toString();
        if (pin.isNotEmpty) {
          try {
            nativeApi.clipboardSet(pin);
          } catch (_) {}
        }
      case TrayMenuId.togglePause:
        unawaited(configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{'paused': !(c['paused'] == true)}));
      case TrayMenuId.toggleView:
        unawaited(configManager.update((Map<String, dynamic> c) =>
            <String, dynamic>{'view_only_mode': !(c['view_only_mode'] == true)}));
      case TrayMenuId.exit:
        unawaited(stop());
        onRequestExit?.call(0);
    }
  }

  void _syncTrayState([Map<String, dynamic>? cfg]) {
    if (!_trayStarted || !nativeApi.isAvailable) return;
    final bool pausedNow =
        cfg != null ? (cfg['paused'] == true) : configManager.paused;
    final bool viewOnlyNow =
        cfg != null ? (cfg['view_only_mode'] == true) : configManager.viewOnlyMode;
    if (pausedNow == _lastTrayPaused && viewOnlyNow == _lastTrayViewOnly) {
      return;
    }
    _lastTrayPaused = pausedNow;
    _lastTrayViewOnly = viewOnlyNow;
    try {
      nativeApi.trayUpdate(TrayConfig(
        tooltip: 'AI NetController v$appVersion (:$boundPort)',
        isPaused: pausedNow,
        isViewOnly: viewOnlyNow,
      ));
    } catch (_) {}
  }

  void _pollHostClipboardOnce() {
    if (!_running ||
        !_hasAuthenticatedSessions ||
        !configManager.clipboardSyncAllowed) {
      return;
    }
    try {
      final ClipboardContent? cur = nativeApi.clipboardGet();
      if (cur == null || cur.seq == _lastObservedClipSeq) return;
      _lastObservedClipSeq = cur.seq;
      if (nativeApi.clipboardIsEcho(cur.seq)) return;
      _onHostClipboardChanged(cur.text, cur.seq);
    } catch (_) {}
  }

  void _onHostClipboardChanged(String text, int seq) {
    if (!_running || !configManager.clipboardSyncAllowed) return;
    if (text.isEmpty || text.length > 1048576) return;
    final List<int> bytes = utf8.encode(text);
    final bool aeadReq = _isAeadRequired();
    for (final ClientSession s in _sessions.values) {
      if (!s.authenticated) continue;
      if (aeadReq && !s.isVaultEstablished) continue;
      unawaited(s.sendPacket(BinaryOpcode.clip, bytes).catchError((_) => 0));
    }
  }

  void _refreshMonitorCache() {
    try {
      final List<MonitorInfo> mons = nativeApi.enumMonitors();
      if (mons.isNotEmpty) {
        _monitorsCache = List<MonitorInfo>.unmodifiable(mons);
        _cachedMonitorCount = mons.length;
        final int idx0 = (_activeMonitorIndex - 1).clamp(0, mons.length - 1);
        final MonitorInfo m = mons[idx0];
        _activeLeft = m.left;
        _activeTop = m.top;
        _activeWidth = m.width > 0 ? m.width : 1920;
        _activeHeight = m.height > 0 ? m.height : 1080;
        return;
      }
    } catch (_) {}
    _cachedMonitorCount = 1;
  }

  void _probeEncodersSafe({bool force = false}) {
    if (_encodersProbed && !force) return;
    _encodersProbed = true;
    _h264Available = false;
    _hevcAvailable = false;
    _hwAccel = false;
    _hwEncoderName = '';
    try {
      final HwProbeResult h264 = nativeApi.probeHwEncoder(
        codec: VideoCodec.h264,
        width: 1280,
        height: 720,
      );
      if (h264.status == NativeStatus.ok) {
        _h264Available = true;
        _hwEncoderName = h264.backendName;
        _hwAccel = h264.isHardware;
      } else {
        addLog(
          'WARN',
          'H.264 probe unavailable (status=${h264.status}): ${nativeApi.lastError}',
        );
      }
    } catch (e) {
      addLog('WARN', 'H.264 probe threw: $e');
    }
    try {
      final HwProbeResult hevc = nativeApi.probeHwEncoder(
        codec: VideoCodec.hevc,
        width: 1280,
        height: 720,
      );
      if (hevc.status == NativeStatus.ok) {
        _hevcAvailable = true;
        if (_hwEncoderName.isEmpty) {
          _hwEncoderName = hevc.backendName;
          _hwAccel = hevc.isHardware;
        }
      } else {
        addLog(
          'INFO',
          'HEVC probe unavailable (status=${hevc.status}); will use H.264/JPEG.',
        );
      }
    } catch (e) {
      addLog('INFO', 'HEVC probe threw: $e');
    }
  }

  static InternetAddress _resolveBindAddress(String host) {
    if (host == '0.0.0.0' || host.isEmpty) return InternetAddress.anyIPv4;
    if (host == '::') return InternetAddress.anyIPv6;
    if (host == 'localhost' || host == '127.0.0.1') {
      return InternetAddress.loopbackIPv4;
    }
    return InternetAddress.tryParse(host) ?? InternetAddress.anyIPv4;
  }

  static String _osDisplayName() {
    if (Platform.isWindows) return 'Windows';
    if (Platform.isMacOS) return 'Darwin';
    if (Platform.isLinux) return 'Linux';
    return Platform.operatingSystem;
  }

  bool _isAeadRequired() {
    if (!configManager.requireAead) {
      final String prof = (config['security_profile'] ?? 'balanced').toString();
      return prof == 'strict' || prof == 'zero_trust';
    }
    return true;
  }

  bool isIpBlacklisted(String ip) => configManager.isIpBlacklisted(ip);

  bool _isOriginAllowed(String? originHeader) {
    if (originHeader == null || originHeader.trim().isEmpty) return true;
    final String clean = originHeader.trim().toLowerCase();
    final Object? cfgOrigins = config['allowed_origins'];
    if (cfgOrigins is List) {
      for (final Object? o in cfgOrigins) {
        if (o.toString().trim().toLowerCase() == clean) return true;
      }
    }
    final Uri? parsed = Uri.tryParse(originHeader.trim());
    if (parsed == null) return false;
    final String scheme = parsed.scheme.toLowerCase();
    if (<String>{'capacitor', 'app', 'ionic', 'tauri'}.contains(scheme)) {
      return true;
    }
    if (scheme != 'http' && scheme != 'https') return false;
    final String hn = parsed.host.toLowerCase();
    if (hn == 'localhost' || hn == '127.0.0.1' || hn == '::1') return true;
    if (isAllowedAgentTargetIp(hn)) {
      final int port = parsed.hasPort ? parsed.port : (scheme == 'https' ? 443 : 80);
      final int cfgWsPort = (config['port'] is int ? config['port'] as int : kDefaultWsPort);
      final int cfgHttpPort = (config['http_port'] is int ? config['http_port'] as int : 3000);
      return port == boundPort ||
          port == cfgWsPort ||
          port == cfgHttpPort ||
          const <int>{80, 443, 3000, 3001, 4173, 5173, 8080, 8443, 8765}
              .contains(port);
    }
    return false;
  }

  Future<void> _handleHttpUpgrade(HttpRequest req) async {
    final String? origin = req.headers.value('origin');
    if (!_isOriginAllowed(origin)) {
      req.response
        ..statusCode = HttpStatus.forbidden
        ..write('WebSocket Origin not permitted');
      await req.response.close();
      return;
    }
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      req.response
        ..statusCode = HttpStatus.upgradeRequired
        ..write('WebSocket upgrade required');
      await req.response.close();
      return;
    }

    final String remoteIp = req.connectionInfo?.remoteAddress.address ?? 'unknown';
    final int remotePort = req.connectionInfo?.remotePort ?? 0;
    final String clientId = '$remoteIp:$remotePort';

    if (configManager.paused) {
      req.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..write('Daemon is paused');
      await req.response.close();
      return;
    }
    if (isIpBlacklisted(remoteIp)) {
      req.response
        ..statusCode = HttpStatus.forbidden
        ..write('IP address is blacklisted');
      await req.response.close();
      return;
    }
    if (config['subnet_geofence_only'] != false &&
        !isAllowedAgentTargetIp(remoteIp)) {
      req.response
        ..statusCode = HttpStatus.forbidden
        ..write('Subnet geofence policy violation');
      await req.response.close();
      return;
    }
    if (_sessions.length >= kMaxConcurrentClients) {
      req.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..write('Max concurrent clients reached');
      await req.response.close();
      return;
    }
    final int perIpCount = _sessions.values
        .where((ClientSession s) => s.remoteIp == remoteIp)
        .length;
    if (perIpCount >= kMaxConnectionsPerIp) {
      req.response
        ..statusCode = HttpStatus.tooManyRequests
        ..write('Too many connections from this IP');
      await req.response.close();
      return;
    }

    // ignore: close_sinks
    final WebSocket ws = await WebSocketTransformer.upgrade(req);
    ws.pingInterval = const Duration(seconds: 10);

    final Uint8List nonce = _randomBytes(16);
    final ClientSession session = ClientSession(
      id: clientId,
      remoteIp: remoteIp,
      remotePort: remotePort,
      socket: ws,
      authNonce: nonce,
      authNonceIssuedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _sessions[clientId] = session;
    abrManager.registerClient(clientId);

    // Immediately dispatch 16-byte OP_AUTH challenge
    unawaited(session.sendRawBinary(packPacket(BinaryOpcode.auth, nonce, seq: 0)));

    ws.listen(
      (Object? msg) => session.enqueueInbound(() => _onMessage(session, msg)),
      onDone: () => _onDisconnect(session),
      onError: (_) => _onDisconnect(session),
      cancelOnError: true,
    );
  }

  void _onDisconnect(ClientSession session) {
    if (_sessions.remove(session.id) == null) return;
    hitlManager.cancelForSession(session.id);
    abrManager.removeClient(session.id);

    // Release any held mouse buttons so a disconnect never leaves buttons stuck down
    for (final String btn in session.heldMouseButtons) {
      try {
        nativeApi.sendMouse(MouseInput(
          action: MouseAction.up,
          button: _mouseButtonCode(btn),
        ));
      } catch (_) {}
    }
    session.heldMouseButtons.clear();

    final bool wasAuthed = session.authenticated;
    unawaited(session.close());

    fileWriter.pruneStaleTransfers();
    final bool noAuthedLeft = !_hasAuthenticatedSessions;
    if (noAuthedLeft) {
      fileWriter.abortAll();
      _captureSession?.destroy();
      _captureSession = null;
      _captureFps = 0.0;
    }

    if (wasAuthed &&
        config['auto_lock_on_disconnect'] == true &&
        noAuthedLeft) {
      try {
        nativeApi.lockWorkstation();
      } catch (_) {}
      addLog('SECURITY', 'Auto-lock triggered after last authenticated client disconnected.');
    }
  }

  Future<void> _onMessage(ClientSession session, Object? rawMessage) async {
    if (session.isClosed) return;
    if (configManager.paused) {
      await session.sendError('Daemon paused by host operator');
      await session.close(1013, 'Daemon is paused');
      return;
    }
    if (isIpBlacklisted(session.remoteIp)) {
      await session.sendError('IP address is blacklisted');
      await session.close(1008, 'IP address is blacklisted');
      return;
    }

    if (rawMessage is String) {
      await _handleTextFrame(session, rawMessage);
      return;
    }

    final Uint8List message = rawMessage is Uint8List
        ? rawMessage
        : Uint8List.fromList(rawMessage as List<int>);
    if (message.length < kHeaderSize) return;

    final ProtocolHeader? header = parseHeader(message);
    if (header == null) return;
    if (header.payloadLength > kMaxPayloadSize ||
        message.length != kHeaderSize + header.payloadLength) {
      await session.sendError('Payload size exceeds limit or frame length mismatch');
      return;
    }

    Uint8List payload = Uint8List.sublistView(
      message,
      kHeaderSize,
      kHeaderSize + header.payloadLength,
    );

    // Mandatory AEAD decryption once vault is established (anti-downgrade)
    final CryptoVaultSession? vault = session.vault;
    if (vault != null && vault.isEstablished) {
      if ((header.flags & ProtocolFlags.encrypted) != 0) {
        final Uint8List aad = Uint8List.sublistView(message, 0, kHeaderSize);
        final ({Uint8List plaintext, int seq})? dec =
            vault.decryptFrame(payload, aad: aad);
        if (dec == null) {
          await session.sendError('AEAD decryption or replay check failed');
          return;
        }
        payload = dec.plaintext;
      } else {
        await session.sendError(
          'Encrypted AEAD transport (flag 0x02) required after vault handshake',
        );
        return;
      }
    }

    // Strict authentication firewall
    if (!session.authenticated) {
      if (header.opcode == BinaryOpcode.auth) {
        await _handleBinaryAuth(session, payload);
      } else if (header.opcode == BinaryOpcode.ping) {
        await session.sendRawBinary(
          packPacket(BinaryOpcode.ping, utf8.encode('PONG'), seq: header.seq),
        );
      } else {
        await session.sendError(
          'Authentication required. Complete OP_AUTH handshake first.',
        );
        await session.close(1008, 'Authentication failed');
      }
      return;
    }

    if (header.opcode != BinaryOpcode.ping &&
        header.opcode != BinaryOpcode.auth &&
        header.opcode != BinaryOpcode.error &&
        _isAeadRequired()) {
      if (vault == null || !vault.isEstablished) {
        await session.sendError(
          'ChaCha20-Poly1305 ECDH vault handshake required by host security policy',
        );
        return;
      }
    }

    // Outer sequence replay check on operational frames (when plaintext or outer seq present)
    if (header.opcode != BinaryOpcode.ping &&
        header.opcode != BinaryOpcode.auth &&
        header.opcode != BinaryOpcode.frameSync &&
        (vault == null || !vault.isEstablished)) {
      if (!session.replayGuard.validateAndUpdate(header.seq)) {
        await session.sendError('Invalid or replayed sequence number: ${header.seq}');
        return;
      }
    }

    // Authenticated opcode dispatch
    switch (header.opcode) {
      case BinaryOpcode.ping:
        await session.sendPacket(
          BinaryOpcode.ping,
          utf8.encode('PONG'),
          seq: header.seq,
        );
      case BinaryOpcode.auth:
        await _handlePostAuthVaultOpcode(session, payload, header.seq);
      case BinaryOpcode.shell:
        unawaited(_handleBinaryShell(session, payload, header.seq));
      case BinaryOpcode.hitl:
        await _handleHitlResponse(session, payload);
      case BinaryOpcode.clip:
        await _handleClipboard(session, payload);
      case BinaryOpcode.input:
        await _handleVirtualInput(session, payload);
      case BinaryOpcode.audio:
        if (config['audio_control_enabled'] == false) {
          await session.sendError(
              'Remote audio and media control is disabled by host policy');
        } else {
          await _handleAudioControl(session, payload);
        }
      case BinaryOpcode.viewportResize:
        await _handleViewportResize(session, payload);
      case BinaryOpcode.llmStream:
        if (config['ollama_bridge_enabled'] == false) {
          await session.sendError(
              'Local Ollama AI Bridge is disabled by host policy');
        } else {
          unawaited(_handleLlmStream(session, payload, header.seq));
        }
      case BinaryOpcode.fileTransfer:
        await _handleFileTransfer(session, payload);
      case BinaryOpcode.displayEnum:
        await _handleDisplayEnum(session, payload);
      case BinaryOpcode.frameAck:
        _handleFrameAck(session, payload);
      case BinaryOpcode.aiControl:
        unawaited(_handleAiControl(session, payload));
      case BinaryOpcode.hello:
        await _handleHello(session, payload, header.seq);
      case BinaryOpcode.updateTrigger:
        unawaited(_handleUpdateTrigger(session, payload, header.seq));
      case BinaryOpcode.frameSync:
        _triggerKeyframeResync(session);
      default:
        await session.sendError(
          'Unknown opcode: 0x${header.opcode.toRadixString(16).toUpperCase().padLeft(2, "0")}',
        );
    }
  }

  // ===========================================================================
  // JSON TEXT CONTROL HANDLERS (PAIR_INIT, PAIR_FINISH, AUTH, LEGACY ACTIONS)
  // ===========================================================================

  Future<void> _handleTextFrame(ClientSession session, String rawText) async {
    if (session.isVaultEstablished) {
      await session.sendError(
        'Encrypted AEAD transport (flag 0x02) required after vault handshake',
      );
      return;
    }
    final int maxChars = session.authenticated ? 2097152 : 65536;
    if (rawText.length > maxChars) {
      await session.sendError('JSON control frame exceeds maximum allowed size');
      return;
    }

    Map<String, dynamic> data;
    try {
      final Object? parsed = jsonDecode(rawText);
      if (parsed is! Map) {
        await session.sendError('JSON control frames must be JSON objects');
        return;
      }
      data = Map<String, dynamic>.from(parsed);
    } catch (_) {
      await session.sendError('Binary protocol framing required (12-byte header)');
      return;
    }

    final String action =
        (data['action'] ?? data['event'] ?? '').toString().toUpperCase();

    if (action == 'PING') {
      await session.sendJsonText(<String, dynamic>{
        'event': 'PONG',
        'action': 'PONG',
        'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        'seq': data['seq'] ?? 0,
      });
      return;
    }

    if (action == 'PAIR_INIT') {
      await _handlePairInit(session, data);
      return;
    }

    if (action == 'PAIR_FINISH') {
      await _handlePairFinish(session, data);
      return;
    }

    if (action == 'AUTHENTICATE' || action == 'PAIR' || action == 'AUTH') {
      await _handleJsonAuth(session, action, data);
      return;
    }

    if (session.authenticated) {
      if (_isAeadRequired()) {
        await session.sendError(
          'ChaCha20-Poly1305 ECDH vault handshake required by host security policy',
        );
        return;
      }
      if (action == 'EXECUTE_PROMPT') {
        final String cmdStr =
            (data['prompt'] ?? data['command'] ?? '').toString().trim();
        final String cmdId = (data['command_id'] ??
                'cmd-${DateTime.now().millisecondsSinceEpoch}')
            .toString();
        if (utf8.encode(cmdStr).length > 8192) {
          await session.sendJsonText(<String, dynamic>{
            'event': 'ERROR',
            'error': 'Command exceeds 8192 byte safety limit',
            'code': 413,
          });
          return;
        }
        if (cmdStr.isNotEmpty) {
          unawaited(_handleJsonShell(session, cmdStr, cmdId));
        }
        return;
      }
      if (action == 'APPROVAL_RESPONSE') {
        await _handleHitlResponse(
          session,
          Uint8List.fromList(utf8.encode(rawText)),
        );
        return;
      }
      if (action == 'PANIC_KILL_ALL' || action == 'PANIC') {
        if (!_isClientInputAllowed(session)) {
          await session.sendError(
              'Panic kill blocked while View-Only Mode or input lock is active');
          return;
        }
        await session.sendJsonText(<String, dynamic>{
          'event': 'PANIC_ACK',
          'status': 'terminated',
          'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        });
        await killAllClients();
        return;
      }
      if (action == 'DISCONNECT_CLIENT') {
        if (!_isClientInputAllowed(session)) {
          await session.sendError(
              'Disconnect action blocked while View-Only Mode or input lock is active');
          return;
        }
        final String targetCid =
            (data['clientId'] ?? data['ip'] ?? '').toString().trim();
        if (targetCid.isNotEmpty) {
          await forceDisconnectClient(targetCid);
        }
        await session.sendJsonText(<String, dynamic>{
          'event': 'DISCONNECT_ACK',
          'clientId': targetCid,
          'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        });
        return;
      }
      if (action == 'INPUT_EVENT' || action == 'PC_CONTROL') {
        await _handleVirtualInput(
          session,
          Uint8List.fromList(utf8.encode(rawText)),
        );
        return;
      }
      if (action == 'CLIPBOARD_SYNC') {
        final String clipText = (data['text'] ?? '').toString();
        await _handleClipboard(
          session,
          Uint8List.fromList(utf8.encode(clipText)),
        );
        return;
      }
    }

    await session.sendError('Binary protocol framing required (12-byte header)');
  }

  Future<void> _handlePairInit(
    ClientSession session,
    Map<String, dynamic> data,
  ) async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_pairInitByIp.length >= kMaxRateLimitIps) {
      _pairInitByIp.removeWhere(
        (String _, List<int> list) =>
            list.every((int ts) => nowMs - ts >= 60000),
      );
      while (_pairInitByIp.length >= kMaxRateLimitIps) {
        _pairInitByIp.remove(_pairInitByIp.keys.first);
      }
    }
    final List<int> recent = (_pairInitByIp[session.remoteIp] ?? <int>[])
        .where((int ts) => nowMs - ts < 60000)
        .toList();
    if (recent.length >= 15) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'ERROR',
        'error': 'Too many PAIR_INIT requests; retry shortly',
        'code': 429,
      });
      return;
    }
    recent.add(nowMs);
    _pairInitByIp[session.remoteIp] = recent;

    if (_isPinLockedOut(session.remoteIp, nowMs)) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'ERROR',
        'error': 'Pairing PIN temporarily locked out due to failed attempts',
        'code': 429,
      });
      await session.close(1008, 'Pairing locked out');
      return;
    }

    Uint8List cliPub;
    Uint8List cliN1;
    try {
      cliPub = Uint8List.fromList(
        base64Decode((data['client_pub'] ?? '').toString()),
      );
      cliN1 = Uint8List.fromList(
        base64Decode((data['client_nonce'] ?? '').toString()),
      );
    } catch (_) {
      cliPub = Uint8List(0);
      cliN1 = Uint8List(0);
    }

    if (cliPub.length != 32 || cliN1.length != 16) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'ERROR',
        'error': 'Invalid PAIR_INIT key or nonce',
        'code': 400,
      });
      return;
    }

    session.pendingPair?.scrub();
    session.pendingPair = null;

    final ({Uint8List privateKey, Uint8List publicKey}) srvKp =
        X25519.generateKeyPair(_rng);
    final Uint8List srvN2 = _randomBytes(16);
    Uint8List? shared;
    try {
      shared = X25519.scalarMult(srvKp.privateKey, cliPub);
      if (X25519.isAllZero(shared)) {
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error': 'Invalid Curve25519 peer public key',
          'code': 400,
        });
        return;
      }
      final Uint8List salt = Uint8List(32)
        ..setRange(0, 16, cliN1)
        ..setRange(16, 32, srvN2);
      final Uint8List pairKey = hkdfExtractAndExpand(
        salt,
        shared,
        utf8.encode('CST_PAIR_WRAP_V1'),
        32,
      );
      final List<int> prefix = utf8.encode('CST_PAIR_V1');
      final Uint8List aad =
          Uint8List(prefix.length + 32 + 32 + 16 + 16)
            ..setRange(0, prefix.length, prefix)
            ..setRange(prefix.length, prefix.length + 32, cliPub)
            ..setRange(prefix.length + 32, prefix.length + 64, srvKp.publicKey)
            ..setRange(prefix.length + 64, prefix.length + 80, cliN1)
            ..setRange(prefix.length + 80, prefix.length + 96, srvN2);

      session.pendingPair = PendingPairState(
        pairKey: pairKey,
        aad: aad,
        clientNonce: cliN1,
        hostNonce: srvN2,
        issuedAtMs: nowMs,
      );

      await session.sendJsonText(<String, dynamic>{
        'event': 'PAIR_CHALLENGE',
        'host_pub': base64Encode(srvKp.publicKey),
        'host_nonce': base64Encode(srvN2),
        'protocol': 'CST-PAIR-X25519-V1',
      });
    } finally {
      zeroBytes(srvKp.privateKey);
      if (shared != null) zeroBytes(shared);
    }
  }

  Future<void> _handlePairFinish(
    ClientSession session,
    Map<String, dynamic> data,
  ) async {
    final PendingPairState? pending = session.pendingPair;
    session.pendingPair = null;
    if (pending == null) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'ERROR',
        'error': 'No active PAIR_INIT challenge',
        'code': 400,
      });
      return;
    }

    try {
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      if ((nowMs - pending.issuedAtMs) > kMaxNonceAgeSec * 1000) {
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error': 'Pairing challenge expired',
          'code': 401,
        });
        await session.close(1008, 'Pairing expired');
        return;
      }
      if (_isPinLockedOut(session.remoteIp, nowMs)) {
        _recordAuthFailure(session.remoteIp, session.id);
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error': 'Invalid authentication token or expired PIN',
          'code': 401,
        });
        await session.close(1008, 'Pairing locked out');
        return;
      }

      Uint8List rawCt;
      try {
        rawCt = Uint8List.fromList(
          base64Decode((data['ciphertext'] ?? '').toString()),
        );
      } catch (_) {
        rawCt = Uint8List(0);
      }
      bool nonceAllZero = rawCt.length >= 28;
      if (nonceAllZero) {
        for (int i = 0; i < 12; i++) {
          if (rawCt[i] != 0) {
            nonceAllZero = false;
            break;
          }
        }
      }
      if (!nonceAllZero) {
        _recordAuthFailure(session.remoteIp, session.id);
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error': 'Encrypted pairing verification failed',
          'code': 401,
        });
        await session.close(1008, 'Authentication failed');
        return;
      }

      final Uint8List? pt = nativeApi.aeadBackend.decrypt(
        pending.pairKey,
        Uint8List.sublistView(rawCt, 0, 12),
        Uint8List.sublistView(rawCt, 12),
        aad: pending.aad,
      );
      Map<String, dynamic>? inner;
      if (pt != null) {
        try {
          final Object? obj = jsonDecode(utf8.decode(pt));
          if (obj is Map) inner = Map<String, dynamic>.from(obj);
        } catch (_) {}
      }
      if (inner == null) {
        _recordPinFailure(session.remoteIp, nowMs);
        _recordAuthFailure(session.remoteIp, session.id);
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error': 'Encrypted pairing verification failed',
          'code': 401,
        });
        await session.close(1008, 'Authentication failed');
        return;
      }

      final String candidatePin =
          (inner['pin'] ?? inner['pair_pin'] ?? '').toString().trim();
      if (_isValidPairingPin(candidatePin)) {
        _pinFailuresByIp.remove(session.remoteIp);
        final String label = (inner['device'] ??
                data['device'] ??
                'Mobile Peer (${session.remoteIp})')
            .toString();
        final String token = (config['pairing_token'] ?? '').toString().trim();
        session.clientSecret = token;
        _registerAuthenticatedClient(
          session,
          label.length > 128 ? label.substring(0, 128) : label,
        );
        addLog('SECURITY', 'Client ${session.id} paired via encrypted X25519 PAIR_FINISH.');

        final Map<String, dynamic> resultObj = <String, dynamic>{
          'event': 'AUTHENTICATED',
          'status': 'OK',
          'protocol': 'AI-NET/3.0-SECURE',
          'app_version': appVersion,
          'protocol_version': kProtocolVersion,
          'min_protocol_version': kMinProtocolVersion,
          'min_compatible_client': '0.120.0',
          'capabilities': getAdvertisedCapabilities(),
          'pairingToken': token,
          'hostname': Platform.localHostname,
          'os': _osDisplayName(),
          'tlsFingerprint': _tlsFingerprint,
          'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        };
        // resp_nonce = struct.pack(">IQ", 0, 1) -> 11 zero bytes + 0x01
        final Uint8List respNonce = Uint8List(12)..[11] = 1;
        final Uint8List ctAndTag = nativeApi.aeadBackend.encrypt(
          pending.pairKey,
          respNonce,
          Uint8List.fromList(utf8.encode(jsonEncode(resultObj))),
          aad: pending.aad,
        );
        final Uint8List encRes = Uint8List(12 + ctAndTag.length)
          ..setRange(0, 12, respNonce)
          ..setRange(12, 12 + ctAndTag.length, ctAndTag);

        await session.sendJsonText(<String, dynamic>{
          'event': 'PAIR_RESULT',
          'status': 'OK',
          'protocol': 'CST-PAIR-X25519-V1',
          'ciphertext': base64Encode(encRes),
        });
      } else {
        _recordPinFailure(session.remoteIp, nowMs);
        _recordAuthFailure(session.remoteIp, session.id);
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error': 'Invalid authentication token or expired PIN',
          'code': 401,
        });
        await session.close(1008, 'Authentication failed');
      }
    } finally {
      pending.scrub();
    }
  }

  Future<void> _handleJsonAuth(
    ClientSession session,
    String action,
    Map<String, dynamic> data,
  ) async {
    if (session.authenticated) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'AUTHENTICATED',
        'status': 'OK',
        'protocol': 'AI-NET/3.0-SECURE',
        'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
      });
      return;
    }

    final String candidateRaw = (data['token'] ??
            data['pin'] ??
            data['pair_pin'] ??
            data['pair_token'] ??
            data['secret'] ??
            '')
        .toString()
        .trim();
    final String candidateHmac =
        (data['hmac'] ?? '').toString().trim().toLowerCase();
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final List<String> validSecrets = _getValidSecrets();

    String? matchedSecret;
    if (candidateHmac.isNotEmpty) {
      final Uint8List? nonce = session.authNonce;
      if (nonce != null &&
          (nowMs - session.authNonceIssuedAtMs) <= kMaxNonceAgeSec * 1000) {
        for (final String sec in validSecrets) {
          final String expected = crypto_pkg.Hmac(
            crypto_pkg.sha256,
            utf8.encode(sec),
          ).convert(nonce).toString().toLowerCase();
          if (constantTimeEquals(
            utf8.encode(candidateHmac),
            utf8.encode(expected),
          )) {
            matchedSecret = sec;
            session.authNonce = null;
            break;
          }
        }
      }
    } else if (config['require_hmac_auth'] == false && candidateRaw.isNotEmpty) {
      for (final String sec in validSecrets) {
        if (constantTimeEquals(utf8.encode(candidateRaw), utf8.encode(sec))) {
          matchedSecret = sec;
          break;
        }
      }
    }

    bool pinOk = false;
    if (action == 'PAIR' && matchedSecret == null) {
      if (_isAeadRequired()) {
        await session.sendJsonText(<String, dynamic>{
          'event': 'ERROR',
          'error':
              'Encrypted PAIR_INIT / PAIR_FINISH handshake required by host security policy',
          'code': 403,
        });
        return;
      }
      if (!_isPinLockedOut(session.remoteIp, nowMs)) {
        pinOk = _isValidPairingPin(candidateRaw);
        if (pinOk) {
          _pinFailuresByIp.remove(session.remoteIp);
        } else {
          _recordPinFailure(session.remoteIp, nowMs);
        }
      }
    }

    if (matchedSecret != null || pinOk) {
      final String label =
          (data['device'] ?? 'Remote Client (${session.remoteIp})').toString();
      session.clientSecret =
          matchedSecret ?? (config['pairing_token'] ?? '').toString().trim();
      _registerAuthenticatedClient(
        session,
        label.length > 128 ? label.substring(0, 128) : label,
      );
      final Map<String, dynamic> ack = <String, dynamic>{
        'event': 'AUTHENTICATED',
        'status': 'OK',
        'protocol': 'AI-NET/3.0-SECURE',
        'app_version': appVersion,
        'protocol_version': kProtocolVersion,
        'min_protocol_version': kMinProtocolVersion,
        'min_compatible_client': '0.120.0',
        'capabilities': getAdvertisedCapabilities(),
        'timestamp': nowMs / 1000.0,
      };
      if (action == 'PAIR' && pinOk) {
        ack['pairingToken'] = (config['pairing_token'] ?? '').toString().trim();
      }
      await session.sendJsonText(ack);
    } else {
      _recordAuthFailure(session.remoteIp, session.id);
      await session.sendJsonText(<String, dynamic>{
        'event': 'ERROR',
        'error': 'Invalid authentication token or expired PIN',
        'code': 401,
      });
      await session.close(1008, 'Authentication failed');
    }
  }

  // ===========================================================================
  // BINARY AUTH & X25519 + HKDF + AEAD VAULT HANDSHAKE (0x06)
  // ===========================================================================

  Future<void> _handleBinaryAuth(
    ClientSession session,
    Uint8List payload,
  ) async {
    final Uint8List? nonce = session.authNonce;
    session.authNonce = null;
    if (nonce == null) {
      await session.sendError('Handshake state invalid');
      await session.close(1008);
      return;
    }
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if ((nowMs - session.authNonceIssuedAtMs) > kMaxNonceAgeSec * 1000) {
      await session.sendError('Authentication nonce expired');
      await session.close(1008);
      return;
    }
    if (payload.length < 32) {
      _recordAuthFailure(session.remoteIp, session.id);
      await session.sendError('Auth payload too short (minimum 32 bytes)');
      await session.close(1008);
      return;
    }

    final Uint8List clientHmac = Uint8List.sublistView(payload, 0, 32);
    String? matched;
    for (final String sec in _getValidSecrets()) {
      final List<int> expected = crypto_pkg.Hmac(
        crypto_pkg.sha256,
        utf8.encode(sec),
      ).convert(nonce).bytes;
      if (constantTimeEquals(clientHmac, expected)) {
        matched = sec;
        break;
      }
    }

    if (matched != null) {
      session.clientSecret = matched;
      _registerAuthenticatedClient(session, 'Binary Peer (${session.remoteIp})');
      addLog('SECURITY', 'Client ${session.id} authenticated via HMAC-SHA256.');
      await session.sendRawBinary(
        packPacket(BinaryOpcode.auth, utf8.encode('OK_AUTHENTICATED')),
      );
    } else {
      _recordAuthFailure(session.remoteIp, session.id);
      await session.sendError('Invalid HMAC signature');
      await session.close(1008, 'Authentication failed');
    }
  }

  Future<void> _handlePostAuthVaultOpcode(
    ClientSession session,
    Uint8List payload,
    int seq,
  ) async {
    final CryptoVaultSession? existing = session.vault;
    final String textProbe = payload.length <= 64
        ? ascii.decode(payload, allowInvalid: true)
        : '';

    if (existing == null &&
        (textProbe == 'INIT_ECDH_VAULT' ||
            (payload.length == 34 &&
                textProbe.startsWith(kMutualInitPrefix)))) {
      final List<String> secrets = _getValidSecrets();
      final String? psk =
          session.clientSecret ?? (secrets.isNotEmpty ? secrets.first : null);
      if (psk != null && psk.isNotEmpty) {
        final CryptoVaultSession vault = CryptoVaultSession(
          role: CryptoRole.host,
          preSharedKey: psk,
          aeadBackend: nativeApi.aeadBackend,
        );
        session.vault = vault;
        final Uint8List chal = payload.length == 34
            ? vault.createMutualHostChallenge(Uint8List.sublistView(payload, 18))
            : vault.createHostChallenge();
        await session.sendRawBinary(
          packPacket(BinaryOpcode.auth, chal, seq: seq, flags: 0x01),
        );
        return;
      }
    }

    if (existing != null && !existing.isEstablished) {
      if (payload.length == 80 && existing.completeHostHandshake(payload)) {
        session.needsKeyframe = true;
        session.explicitSyncRequested = true;
        _captureSession?.requestKeyframe();
        await session.sendRawBinary(
          packPacket(
            BinaryOpcode.auth,
            utf8.encode('OK_ECDH_VAULT'),
            seq: seq,
            flags: 0x01,
          ),
        );
        addLog('SECURITY', 'Client ${session.id} established X25519+ChaCha20 AEAD vault.');
        return;
      }
      _recordAuthFailure(session.remoteIp, session.id);
      existing.close();
      session.vault = null;
      await session.sendError('ECDH vault handshake verification failed');
      return;
    }

    await session.sendPacket(
      BinaryOpcode.auth,
      utf8.encode('OK_AUTHENTICATED'),
      seq: seq,
    );
  }

  // ===========================================================================
  // SHELL EXECUTION + AST FIREWALL + HITL GATE (0x04 / 0x05)
  // ===========================================================================

  Future<bool> _awaitHitlApproval({
    required ClientSession session,
    required String cmdStr,
    required String reason,
    required bool isBinary,
    String? clientCmdId,
  }) async {
    final PendingHitlRequest req = hitlManager.createChallenge(
      command: cmdStr,
      reason: reason,
      sessionId: session.id,
    );

    final Map<String, dynamic> event = <String, dynamic>{
      'event': 'APPROVAL_REQUIRED',
      'approval_id': req.approvalId,
      'command_id': clientCmdId ?? req.approvalId,
      'challenge_nonce': req.challengeNonce,
      'command': cmdStr,
      'proposed_command': cmdStr,
      'reason': reason,
      'explanation': reason,
      'risk_level': 'HIGH',
      'requires_signature': true,
      'target_id': Platform.localHostname,
      'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
    };

    if (isBinary) {
      await session.sendPacket(
        BinaryOpcode.hitl,
        utf8.encode(jsonEncode(event)),
      );
    } else {
      await session.sendJsonText(event);
    }

    return req.completer.future;
  }

  Future<void> _handleBinaryShell(
    ClientSession session,
    Uint8List payload,
    int seq,
  ) async {
    final String cmdId =
        'cmd-${seq > 0 ? seq : DateTime.now().millisecondsSinceEpoch}';
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    if (payload.length > 8192) {
      await session.sendPacket(
        BinaryOpcode.shell,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'EXECUTION_RESULT',
          'command_id': cmdId,
          'status': 'rejected',
          'output':
              'Security Firewall Block: Command exceeds 8192 byte safety limit.',
          'exit_code': -1,
          'risk_level': 'BLOCKED',
          'is_terminal': true,
          'timestamp': nowSec,
        })),
      );
      return;
    }

    if (!_isClientInputAllowed(session)) {
      await session.sendPacket(
        BinaryOpcode.shell,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'EXECUTION_RESULT',
          'command_id': cmdId,
          'status': 'rejected',
          'output':
              'Shell execution forbidden while host is in View-Only Mode or client input is locked.',
          'exit_code': -1,
          'is_terminal': true,
          'timestamp': nowSec,
        })),
      );
      return;
    }

    final String cmdStr = utf8.decode(payload, allowMalformed: true).trim();
    if (cmdStr.isEmpty) return;

    final FirewallInspectionResult fw =
        CommandAstFirewall.inspectAndSanitize(cmdStr);
    if (!fw.isAllowed || fw.riskLevel == CommandRiskLevel.blocked) {
      addLog('SECURITY', 'AST Firewall blocked command from ${session.id}: ${fw.reason}');
      await session.sendPacket(
        BinaryOpcode.shell,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'EXECUTION_RESULT',
          'command_id': cmdId,
          'status': 'rejected',
          'output': 'Security Firewall Block: ${fw.reason}',
          'exit_code': -1,
          'risk_level': 'BLOCKED',
          'is_terminal': true,
          'timestamp': nowSec,
        })),
      );
      return;
    }

    if (fw.riskLevel == CommandRiskLevel.requiresBiometric &&
        config['require_hitl_approval'] != false) {
      final bool approved = await _awaitHitlApproval(
        session: session,
        cmdStr: fw.normalizedCommand,
        reason: fw.reason,
        isBinary: true,
        clientCmdId: cmdId,
      );
      if (!approved) {
        await session.sendPacket(
          BinaryOpcode.shell,
          utf8.encode(jsonEncode(<String, dynamic>{
            'event': 'EXECUTION_RESULT',
            'command_id': cmdId,
            'status': 'rejected',
            'output': 'Execution denied by operator (HITL Safety Gate).',
            'exit_code': -1,
            'is_terminal': true,
            'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          })),
        );
        return;
      }
    }

    final Stopwatch sw = Stopwatch()..start();
    try {
      final ExecResult execRes = await nativeApi.execSandboxed(ExecOptions(
        commandLine: fw.normalizedCommand,
        timeoutMs: 15000,
        memoryLimitBytes: 256 * 1024 * 1024,
      ));
      sw.stop();
      _commandsExecuted++;
      final List<String> parts = <String>[
        if (execRes.stdout.isNotEmpty) execRes.stdout,
        if (execRes.stderr.isNotEmpty) execRes.stderr,
      ];
      await session.sendPacket(
        BinaryOpcode.shell,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'EXECUTION_RESULT',
          'command_id': cmdId,
          'status': (!execRes.timedOut && execRes.exitCode == 0)
              ? 'success'
              : 'error',
          'exit_code': execRes.exitCode,
          'output': parts.join('\n'),
          'command': cmdStr,
          'risk_level': fw.riskLevel.wireName,
          'execution_time_ms': sw.elapsedMilliseconds,
          'is_terminal': true,
          'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        })),
      );
    } catch (e) {
      await session.sendPacket(
        BinaryOpcode.shell,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'EXECUTION_RESULT',
          'command_id': cmdId,
          'status': 'error',
          'output': '$e',
          'exit_code': -1,
          'is_terminal': true,
          'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        })),
      );
    }
  }

  Future<void> _handleJsonShell(
    ClientSession session,
    String cmdStr,
    String cmdId,
  ) async {
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (!_isClientInputAllowed(session)) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'EXECUTION_RESULT',
        'command_id': cmdId,
        'status': 'rejected',
        'output':
            'Shell execution forbidden while host is in View-Only Mode or client input is locked.',
        'exit_code': -1,
        'timestamp': nowSec,
      });
      return;
    }

    final FirewallInspectionResult fw =
        CommandAstFirewall.inspectAndSanitize(cmdStr);
    if (!fw.isAllowed || fw.riskLevel == CommandRiskLevel.blocked) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'EXECUTION_RESULT',
        'command_id': cmdId,
        'status': 'rejected',
        'output': 'Security Firewall Block: ${fw.reason}',
        'exit_code': -1,
        'risk_level': 'BLOCKED',
        'timestamp': nowSec,
      });
      return;
    }

    if (fw.riskLevel == CommandRiskLevel.requiresBiometric &&
        config['require_hitl_approval'] != false) {
      final bool approved = await _awaitHitlApproval(
        session: session,
        cmdStr: fw.normalizedCommand,
        reason: fw.reason,
        isBinary: false,
        clientCmdId: cmdId,
      );
      if (!approved) {
        await session.sendJsonText(<String, dynamic>{
          'event': 'EXECUTION_RESULT',
          'command_id': cmdId,
          'status': 'rejected',
          'output': 'Execution denied by operator (HITL Safety Gate).',
          'exit_code': -1,
          'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        });
        return;
      }
    }

    final Stopwatch sw = Stopwatch()..start();
    try {
      final ExecResult execRes = await nativeApi.execSandboxed(ExecOptions(
        commandLine: fw.normalizedCommand,
        timeoutMs: 15000,
        memoryLimitBytes: 256 * 1024 * 1024,
      ));
      sw.stop();
      _commandsExecuted++;
      final List<String> parts = <String>[
        if (execRes.stdout.isNotEmpty) execRes.stdout,
        if (execRes.stderr.isNotEmpty) execRes.stderr,
      ];
      await session.sendJsonText(<String, dynamic>{
        'event': 'EXECUTION_RESULT',
        'command_id': cmdId,
        'status': (!execRes.timedOut && execRes.exitCode == 0)
            ? 'success'
            : 'error',
        'exit_code': execRes.exitCode,
        'output': parts.join('\n'),
        'command': cmdStr,
        'execution_time_ms': sw.elapsedMilliseconds,
        'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      });
    } catch (e) {
      await session.sendJsonText(<String, dynamic>{
        'event': 'EXECUTION_RESULT',
        'command_id': cmdId,
        'status': 'error',
        'output': '$e',
        'exit_code': -1,
        'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      });
    }
  }

  Future<void> _handleHitlResponse(
    ClientSession session,
    Uint8List payload,
  ) async {
    Map<String, dynamic> data;
    try {
      final Object? obj = jsonDecode(utf8.decode(payload, allowMalformed: true));
      if (obj is! Map) return;
      data = Map<String, dynamic>.from(obj);
    } catch (_) {
      return;
    }

    final String actionUpper = (data['action'] ?? '').toString().toUpperCase();
    if ((actionUpper == 'PANIC_KILL_ALL' || actionUpper == 'PANIC') &&
        session.authenticated) {
      if (!_isClientInputAllowed(session)) {
        await session.sendError(
            'Panic kill blocked while View-Only Mode or input lock is active');
        return;
      }
      await session.sendPacket(
        BinaryOpcode.hitl,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'PANIC_ACK',
          'status': 'terminated',
          'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        })),
      );
      await killAllClients();
      return;
    }
    if (actionUpper == 'DISCONNECT_CLIENT' && session.authenticated) {
      if (!_isClientInputAllowed(session)) {
        await session.sendError(
            'Disconnect action blocked while View-Only Mode or input lock is active');
        return;
      }
      final String targetCid =
          (data['clientId'] ?? data['ip'] ?? '').toString().trim();
      if (targetCid.isNotEmpty) {
        await forceDisconnectClient(targetCid);
      }
      await session.sendPacket(
        BinaryOpcode.hitl,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'DISCONNECT_ACK',
          'clientId': targetCid,
          'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        })),
      );
      return;
    }

    final String approvalId =
        (data['approval_id'] ?? data['command_id'] ?? '').toString();
    final bool approved = data['approved'] == true;
    final String sig =
        (data['signature'] ?? data['approval_hmac'] ?? '').toString();

    final String? err = hitlManager.resolveRemote(
      approvalId: approvalId,
      approved: approved,
      providedSignatureHex: sig,
      securityProfile: (config['security_profile'] ?? 'balanced').toString(),
      sessionId: session.id,
    );
    if (err != null) {
      addLog('ALERT', 'Rejected remote HITL response from ${session.id}: $err');
      await session.sendError(err);
    }
  }

  // ===========================================================================
  // CLIPBOARD, VIRTUAL INPUT, AUDIO, VIEWPORT/ABR, DISPLAY ENUM, FILE TRANSFER
  // ===========================================================================

  Future<void> _handleClipboard(
    ClientSession session,
    Uint8List payload,
  ) async {
    if (payload.length > 1048576) {
      await session.sendError('Clipboard payload exceeds 1 MiB limit');
      return;
    }
    if (config['clipboard_sync_allowed'] == false) return;

    if (payload.isNotEmpty) {
      if (!_isClientInputAllowed(session)) return;
      final String text = utf8.decode(payload, allowMalformed: true);
      try {
        nativeApi.clipboardSet(text);
      } catch (_) {}
    }

    String hostClip = '';
    try {
      hostClip = nativeApi.clipboardGet()?.text ?? '';
    } catch (_) {}
    if (hostClip.isNotEmpty || payload.isEmpty) {
      final String bounded =
          hostClip.length > 1048576 ? hostClip.substring(0, 1048576) : hostClip;
      await session.sendPacket(BinaryOpcode.clip, utf8.encode(bounded));
    }
  }

  (int, int) _mapNormalizedXy(num nx, num ny) {
    final double cx = nx.isFinite ? nx.toDouble().clamp(0.0, 1.0) : 0.0;
    final double cy = ny.isFinite ? ny.toDouble().clamp(0.0, 1.0) : 0.0;
    final int maxDx = (_activeWidth - 1).clamp(0, 32767);
    final int maxDy = (_activeHeight - 1).clamp(0, 32767);
    return (
      _activeLeft + (cx * maxDx).round(),
      _activeTop + (cy * maxDy).round(),
    );
  }

  static int _mouseButtonCode(String name) {
    switch (name.toLowerCase()) {
      case 'right':
        return MouseButton.right;
      case 'middle':
        return MouseButton.middle;
      case 'x1':
        return MouseButton.x1;
      case 'x2':
        return MouseButton.x2;
      default:
        return MouseButton.left;
    }
  }

  Future<void> _handleVirtualInput(
    ClientSession session,
    Uint8List payload,
  ) async {
    if (!_isClientInputAllowed(session) || payload.isEmpty) return;

    // 6-byte compact binary input protocol (matches agent/agent.py)
    if (payload.length == 6 && payload[0] != 0x7B) {
      final ByteData bd = ByteData.sublistView(payload);
      final int evType = payload[0];
      if (evType == 1 || evType == 2 || evType == 3 || evType == 7) {
        final int dx = bd.getInt16(1, Endian.big).clamp(-5000, 5000);
        final int dy = bd.getInt16(3, Endian.big).clamp(-5000, 5000);
        final int btnCode = payload[5];
        final int btn = btnCode == 2
            ? MouseButton.right
            : (btnCode == 3 ? MouseButton.middle : MouseButton.left);
        try {
          if (evType == 1) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveRel, x: dx, y: dy));
          } else if (evType == 2) {
            nativeApi.sendMouse(MouseInput(
              action: btnCode == 4 ? MouseAction.dblclick : MouseAction.click,
              button: btn,
            ));
          } else if (evType == 3) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.wheel, wheelDelta: dy));
          } else if (evType == 7) {
            if (dy != 0) {
              nativeApi.sendMouse(
                  MouseInput(action: MouseAction.wheel, wheelDelta: dy));
            }
            if (dx != 0) {
              nativeApi.sendMouse(
                  MouseInput(action: MouseAction.hwheel, wheelDelta: dx));
            }
          }
        } catch (_) {}
        return;
      }

      if (evType == 4 || evType == 5 || evType == 6) {
        final int ux = bd.getUint16(1, Endian.big);
        final int uy = bd.getUint16(3, Endian.big);
        final int btnCode = payload[5];
        final (int tx, int ty) = _mapNormalizedXy(ux / 65535.0, uy / 65535.0);
        try {
          if (evType == 4) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: tx, y: ty));
          } else if (evType == 5) {
            final int btn = btnCode == 2
                ? MouseButton.right
                : (btnCode == 3 ? MouseButton.middle : MouseButton.left);
            nativeApi.sendMouse(MouseInput(
              action: btnCode == 4 ? MouseAction.dblclick : MouseAction.click,
              button: btn,
              x: tx,
              y: ty,
            ));
          } else if (evType == 6) {
            const Map<int, (bool, String)> map = <int, (bool, String)>{
              1: (true, 'left'),
              2: (false, 'left'),
              3: (true, 'right'),
              4: (false, 'right'),
              5: (true, 'middle'),
              6: (false, 'middle'),
            };
            final (bool, String)? spec = map[btnCode];
            if (spec != null) {
              if (spec.$1) {
                session.heldMouseButtons.add(spec.$2);
              } else {
                session.heldMouseButtons.remove(spec.$2);
              }
              nativeApi.sendMouse(MouseInput(
                action: spec.$1 ? MouseAction.down : MouseAction.up,
                button: _mouseButtonCode(spec.$2),
                x: tx,
                y: ty,
              ));
            }
          }
        } catch (_) {}
        return;
      }
      return;
    }

    // JSON input events
    Map<String, dynamic> data;
    try {
      final Object? obj = jsonDecode(utf8.decode(payload, allowMalformed: true));
      if (obj is! Map) return;
      data = Map<String, dynamic>.from(obj);
    } catch (_) {
      return;
    }

    String action = (data['action'] ?? '').toString().toLowerCase();
    if (<String>{'', 'input_event', 'pc_control', 'remote_input'}
        .contains(action)) {
      action = (data['kind'] ?? data['type'] ?? action).toString().toLowerCase();
    }

    (int, int)? resolveXy() {
      if (data['nx'] is num && data['ny'] is num) {
        return _mapNormalizedXy(data['nx'] as num, data['ny'] as num);
      }
      if (data['x'] is num && data['y'] is num) {
        return (
          (data['x'] as num).round().clamp(-65535, 65535),
          (data['y'] as num).round().clamp(-65535, 65535),
        );
      }
      return null;
    }

    try {
      switch (action) {
        case 'media':
          if (config['audio_control_enabled'] != false) {
            final String cmd = (data['command'] ?? '').toString().toLowerCase();
            if (cmd.isNotEmpty) _executeMediaAction(cmd, 1);
          }
        case 'lock_pc':
        case 'lock':
          if (config['audio_control_enabled'] != false) {
            _executeMediaAction('lock_pc', 1);
          }
        case 'move':
          if (data['nx'] is num && data['ny'] is num) {
            final (int x, int y) =
                _mapNormalizedXy(data['nx'] as num, data['ny'] as num);
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: x, y: y));
          } else if (data['x'] is num &&
              data['y'] is num &&
              !data.containsKey('dx') &&
              !data.containsKey('dy')) {
            nativeApi.sendMouse(MouseInput(
              action: MouseAction.moveAbs,
              x: (data['x'] as num).round(),
              y: (data['y'] as num).round(),
            ));
          } else {
            final int dx =
                ((data['dx'] is num ? (data['dx'] as num).round() : 0))
                    .clamp(-5000, 5000);
            final int dy =
                ((data['dy'] is num ? (data['dy'] as num).round() : 0))
                    .clamp(-5000, 5000);
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveRel, x: dx, y: dy));
          }
        case 'move_to':
        case 'mouse_move':
          final (int, int) pt = resolveXy() ?? (0, 0);
          nativeApi.sendMouse(
              MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
        case 'click':
        case 'mouse_click':
        case 'click_at':
          final String rawBtn = (data['button'] ?? 'left').toString().toLowerCase();
          final (int, int)? pt = resolveXy();
          if (pt != null) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
          }
          nativeApi.sendMouse(MouseInput(
            action:
                rawBtn == 'double' ? MouseAction.dblclick : MouseAction.click,
            button: _mouseButtonCode(rawBtn),
            x: pt?.$1 ?? MouseInput.kMouseNoCoord,
            y: pt?.$2 ?? MouseInput.kMouseNoCoord,
          ));
        case 'double_click':
        case 'mouse_double_click':
        case 'dblclick':
        case 'double_click_at':
          final (int, int)? pt = resolveXy();
          if (pt != null) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
          }
          nativeApi.sendMouse(MouseInput(
            action: MouseAction.dblclick,
            button: MouseButton.left,
            x: pt?.$1 ?? MouseInput.kMouseNoCoord,
            y: pt?.$2 ?? MouseInput.kMouseNoCoord,
          ));
        case 'right_click_at':
          final (int, int) pt = resolveXy() ?? (0, 0);
          nativeApi.sendMouse(
              MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
          nativeApi.sendMouse(MouseInput(
            action: MouseAction.click,
            button: MouseButton.right,
            x: pt.$1,
            y: pt.$2,
          ));
        case 'mouse_down':
        case 'mousedown':
          final String btn = (data['button'] ?? 'left').toString().toLowerCase();
          session.heldMouseButtons.add(btn);
          final (int, int)? pt = resolveXy();
          if (pt != null) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
          }
          nativeApi.sendMouse(MouseInput(
            action: MouseAction.down,
            button: _mouseButtonCode(btn),
            x: pt?.$1 ?? MouseInput.kMouseNoCoord,
            y: pt?.$2 ?? MouseInput.kMouseNoCoord,
          ));
        case 'mouse_up':
        case 'mouseup':
          final String btn = (data['button'] ?? 'left').toString().toLowerCase();
          session.heldMouseButtons.remove(btn);
          final (int, int)? pt = resolveXy();
          if (pt != null) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
          }
          nativeApi.sendMouse(MouseInput(
            action: MouseAction.up,
            button: _mouseButtonCode(btn),
            x: pt?.$1 ?? MouseInput.kMouseNoCoord,
            y: pt?.$2 ?? MouseInput.kMouseNoCoord,
          ));
        case 'scroll':
        case 'mouse_scroll':
        case 'scroll_at':
        case 'hscroll':
        case 'mouse_hscroll':
        case 'hscroll_at':
          final (int, int)? pt = resolveXy();
          if (pt != null) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
          }
          final int dy =
              (data['dy'] is num ? (data['dy'] as num).round() : 0).clamp(-5000, 5000);
          final int dx =
              (data['dx'] is num ? (data['dx'] as num).round() : 0).clamp(-5000, 5000);
          if (dy != 0) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.wheel, wheelDelta: dy));
          }
          if (dx != 0) {
            nativeApi.sendMouse(
                MouseInput(action: MouseAction.hwheel, wheelDelta: dx));
          }
        case 'type':
        case 'type_text':
        case 'keyboard_type':
          final String rawText = (data['text'] ?? '').toString();
          final String bounded =
              rawText.length > 2048 ? rawText.substring(0, 2048) : rawText;
          final String clean = bounded.replaceAll(_pasteCtrlRe, '');
          if (clean.isNotEmpty) {
            nativeApi.sendKey(KeyInput(action: KeyAction.unicode, text: clean));
          }
          if (data['press_enter'] == true || data['pressEnter'] == true) {
            nativeApi.sendKey(const KeyInput(action: KeyAction.press, vk: 0x0D));
          }
        case 'key':
        case 'key_press':
          final ({int vk, bool extended})? mapped =
              lookupVirtualKey((data['key'] ?? '').toString());
          if (mapped != null) {
            nativeApi.sendKey(KeyInput(
              action: KeyAction.press,
              vk: mapped.vk,
              extended: mapped.extended,
            ));
          }
        case 'hotkey':
        case 'key_combo':
        case 'keyboard_hotkey':
          final Object? rawKeys = data['keys'] ?? data['command'];
          List<String> keys;
          if (rawKeys is String) {
            keys = rawKeys
                .replaceAll('+', ',')
                .split(',')
                .map((String k) => k.trim())
                .where((String k) => k.isNotEmpty)
                .take(6)
                .toList();
          } else if (rawKeys is List) {
            keys = rawKeys
                .map((Object? k) => k.toString())
                .where((String k) => k.isNotEmpty)
                .take(6)
                .toList();
          } else {
            keys = const <String>[];
          }
          if (keys.isEmpty || isBlockedHotkeyCombo(keys)) return;
          final List<({int vk, bool extended})> mapped = <({int vk, bool extended})>[];
          for (final String k in keys) {
            final ({int vk, bool extended})? m = lookupVirtualKey(k);
            if (m != null) mapped.add(m);
          }
          if (mapped.isEmpty) return;
          for (final ({int vk, bool extended}) m in mapped) {
            nativeApi.sendKey(KeyInput(
              action: KeyAction.down,
              vk: m.vk,
              extended: m.extended,
            ));
          }
          for (final ({int vk, bool extended}) m in mapped.reversed) {
            nativeApi.sendKey(KeyInput(
              action: KeyAction.up,
              vk: m.vk,
              extended: m.extended,
            ));
          }
        case 'touch':
          if (data['points'] is List) {
            final List<TouchPoint> pts = <TouchPoint>[];
            for (final Object? item in (data['points'] as List).take(10)) {
              if (item is Map) {
                pts.add(TouchPoint(
                  id: (item['id'] is num ? (item['id'] as num).toInt() : 0) & 0xFF,
                  flags: item['flags'] is num
                      ? (item['flags'] as num).toInt()
                      : TouchFlags.update,
                  x: item['x'] is num ? (item['x'] as num).round() : 0,
                  y: item['y'] is num ? (item['y'] as num).round() : 0,
                  pressure:
                      item['pressure'] is num ? (item['pressure'] as num).toInt() : 512,
                  radiusPx:
                      item['radius'] is num ? (item['radius'] as num).toInt() : 4,
                ));
              }
            }
            if (pts.isNotEmpty) nativeApi.sendTouch(pts);
          }
      }
    } catch (_) {}
  }

  void _executeMediaAction(String action, int steps) {
    final String normalized = action.trim().toLowerCase();
    if (normalized == 'lock_pc' || normalized == 'lock') {
      try {
        nativeApi.lockWorkstation();
      } catch (_) {}
      return;
    }
    final int repeats = steps.clamp(1, 10);
    final ({int vk, bool extended})? mapped = lookupVirtualKey(normalized);
    if (mapped != null) {
      final int count = (normalized == 'volume_up' ||
              normalized == 'vol_up' ||
              normalized == 'volume_down' ||
              normalized == 'vol_down')
          ? repeats
          : 1;
      for (int i = 0; i < count; i++) {
        try {
          nativeApi.sendKey(KeyInput(
            action: KeyAction.press,
            vk: mapped.vk,
            extended: mapped.extended,
          ));
        } catch (_) {}
      }
    }
  }

  Future<void> _handleAudioControl(
    ClientSession session,
    Uint8List payload,
  ) async {
    if (!_isClientInputAllowed(session) || payload.isEmpty) return;
    String action = '';
    int steps = 1;
    if (payload.length == 2 && payload[0] != 0x7B) {
      const Map<int, String> map = <int, String>{
        1: 'volume_up',
        2: 'volume_down',
        3: 'mute',
        4: 'play_pause',
      };
      action = map[payload[0]] ?? '';
      if (payload[1] >= 10 &&
          (action == 'volume_up' || action == 'volume_down')) {
        steps = (payload[1] / 10).round().clamp(1, 10);
      }
    } else {
      try {
        final Object? obj =
            jsonDecode(utf8.decode(payload, allowMalformed: true));
        if (obj is! Map) return;
        action = (obj['action'] ?? obj['command'] ?? obj['type'] ?? '')
            .toString()
            .toLowerCase();
        if (obj['steps'] is num) {
          steps = (obj['steps'] as num).round().clamp(1, 10);
        }
      } catch (_) {
        return;
      }
    }
    if (action.isNotEmpty) {
      _executeMediaAction(action, steps);
    }
  }

  Future<void> _handleViewportResize(
    ClientSession session,
    Uint8List payload,
  ) async {
    if (payload.isEmpty) return;
    final String trimmed = utf8.decode(payload, allowMalformed: true).trimLeft();
    if (trimmed.startsWith('{')) {
      Map<String, dynamic> data;
      try {
        final Object? obj = jsonDecode(trimmed);
        if (obj is! Map) return;
        data = Map<String, dynamic>.from(obj);
      } catch (_) {
        return;
      }

      if (data.containsKey('stream_enabled')) {
        session.streamPaused = data['stream_enabled'] == false;
        if (session.streamPaused) {
          session.lastRenderFps = 0.0;
        }
      }

      final NormalizedClientCaps baseCaps =
          abrManager.getProfile(session.id).toCapsBase();
      if (data['snapshot'] == true) {
        final NormalizedClientCaps snapCaps =
            normalizeClientCaps(data, base: baseCaps);
        abrManager.applyViewportCaps(session.id, snapCaps);
        final Uint8List? snapBytes = await captureSnapshotJpeg(
          quality: (snapCaps.quality ?? 55).clamp(15, 95),
        );
        if (snapBytes != null) {
          await session.sendPacket(BinaryOpcode.frame, snapBytes);
        }
        return;
      }

      final NormalizedClientCaps caps =
          normalizeClientCaps(data, base: baseCaps);
      abrManager.applyViewportCaps(session.id, caps);
      if (caps.monitor != null) {
        _switchActiveMonitor(caps.monitor!);
      }
      if (!session.streamPaused) {
        session.needsKeyframe = true;
        session.explicitSyncRequested = true;
        _captureSession?.requestKeyframe();
      }
      return;
    }

    if (payload.length == 8) {
      final ByteData bd = ByteData.sublistView(payload);
      final int w =
          bd.getUint32(0, Endian.big).clamp(kMinViewportWidth, kMaxViewportWidth);
      final int h = bd
          .getUint32(4, Endian.big)
          .clamp(kMinViewportHeight, kMaxViewportHeight);
      final ClientStreamProfile prof = abrManager.getProfile(session.id);
      prof.targetWidth = w;
      prof.targetHeight = h;
      if (!session.streamPaused) {
        session.needsKeyframe = true;
        session.explicitSyncRequested = true;
        _captureSession?.requestKeyframe();
      }
    }
  }

  void _switchActiveMonitor(int idx1Based) {
    _refreshMonitorCache();
    final int clamped = idx1Based.clamp(1, _cachedMonitorCount);
    if (_activeMonitorIndex != clamped) {
      _activeMonitorIndex = clamped;
      _refreshMonitorCache();
    }
    unawaited(_destroyCaptureSessionAsync());
    _lastFullJpegCache = null;
    _lastFullJpegAtMs = 0;
    for (final ClientSession s in _sessions.values) {
      if (!s.authenticated) continue;
      s.needsKeyframe = true;
      s.explicitSyncRequested = true;
    }
  }

  Future<void> _handleDisplayEnum(
    ClientSession session,
    Uint8List payload,
  ) async {
    bool switched = false;
    if (payload.isNotEmpty) {
      if (payload.length == 1 && payload[0] != 0x7B) {
        _switchActiveMonitor(payload[0]);
        switched = true;
      } else {
        try {
          final Object? obj =
              jsonDecode(utf8.decode(payload, allowMalformed: true));
          if (obj is Map) {
            final Object? target = obj['monitor'] ?? obj['switch_to'];
            if (target is num) {
              _switchActiveMonitor(target.toInt());
              switched = true;
            }
          }
        } catch (_) {}
      }
    }

    List<Map<String, dynamic>> monitorsJson;
    try {
      final List<MonitorInfo> mons = nativeApi.enumMonitors();
      monitorsJson = mons.isEmpty
          ? <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 1,
                'width': _activeWidth,
                'height': _activeHeight,
                'left': 0,
                'top': 0,
                'label': 'Display 1',
              },
            ]
          : mons
              .map((MonitorInfo m) => <String, dynamic>{
                    'index': m.index + 1,
                    'width': m.width,
                    'height': m.height,
                    'left': m.left,
                    'top': m.top,
                    'primary': m.isPrimary,
                    'rotation': m.rotationDeg,
                    'label': m.deviceName.isNotEmpty
                        ? m.deviceName
                        : 'Display ${m.index + 1}',
                  })
              .toList();
    } catch (_) {
      monitorsJson = <Map<String, dynamic>>[
        <String, dynamic>{
          'index': 1,
          'width': _activeWidth,
          'height': _activeHeight,
          'left': 0,
          'top': 0,
          'label': 'Display 1',
        },
      ];
    }
    _cachedMonitorCount = monitorsJson.isEmpty ? 1 : monitorsJson.length;
    await session.sendPacket(
      BinaryOpcode.displayEnum,
      utf8.encode(jsonEncode(<String, dynamic>{
        'monitors': monitorsJson,
        'active': _activeMonitorIndex,
      })),
    );
    if (switched) {
      session.needsKeyframe = true;
      session.explicitSyncRequested = true;
    }
  }

  void _handleFrameAck(ClientSession session, Uint8List payload) {
    final FrameAckV2? ack = parseFrameAck(payload);
    if (ack == null) return;
    abrManager.getProfile(session.id).ackCapable = true;
    final ClientCongestionController ctrl = abrManager.getController(session.id);
    ctrl.onFrameAck(ack);
    session.recordFrameAck(droppedDelta: ack.isV2 ? ack.droppedDelta : 0);
    session.lastRttMs = double.parse(ctrl.ewmaAckRttMs.toStringAsFixed(1));
    session.lastDecodeMs = double.parse(ctrl.ewmaDecodeMs.toStringAsFixed(1));
    if (ack.isV2 && ack.droppedDelta > 0) {
      _droppedFrames += ack.droppedDelta;
      session.needsKeyframe = true;
      session.explicitSyncRequested = true;
      try {
        _captureSession?.requestKeyframe();
      } catch (_) {}
    }
  }

  void _triggerKeyframeResync([ClientSession? session]) {
    if (session != null) {
      session.needsKeyframe = true;
      session.explicitSyncRequested = true;
    } else {
      for (final ClientSession s in _sessions.values) {
        if (!s.authenticated) continue;
        s.needsKeyframe = true;
        s.explicitSyncRequested = true;
      }
    }
    try {
      _captureSession?.requestKeyframe();
    } catch (_) {}
  }

  Future<void> _handleFileTransfer(
    ClientSession session,
    Uint8List payload,
  ) async {
    if (config['file_transfer_enabled'] == false) {
      await session.sendError('Remote file transfer is disabled by host policy');
      return;
    }
    if (!_isClientInputAllowed(session)) {
      await session.sendError(
          'File upload blocked while View-Only Mode or input lock is active');
      return;
    }
    final Uint8List ackPayload = await fileWriter.handlePayload(payload);
    await session.sendPacket(BinaryOpcode.fileTransfer, ackPayload);
  }

  // ===========================================================================
  // OP_AI_CONTROL (0x0F), OP_LLM_STREAM (0x0B), OP_HELLO (0x10), OP_UPDATE_TRIGGER (0x11)
  // ===========================================================================

  Future<void> _handleAiControl(
    ClientSession session,
    Uint8List payload,
  ) async {
    if (payload.length > 262144) {
      await session.sendPacket(
        BinaryOpcode.aiControl,
        utf8.encode(jsonEncode(<String, dynamic>{
          'ok': false,
          'error': 'OP_AI_CONTROL payload exceeds 256 KiB limit',
        })),
      );
      return;
    }
    Map<String, dynamic> data;
    try {
      final Object? obj = jsonDecode(utf8.decode(payload, allowMalformed: true));
      if (obj is! Map) return;
      data = Map<String, dynamic>.from(obj);
    } catch (_) {
      return;
    }

    final String reqId = (data['req_id'] ?? '').toString();
    final String action = (data['action'] ?? '').toString().trim().toLowerCase();

    Future<void> reply(Map<String, dynamic> body) {
      return session.sendPacket(
        BinaryOpcode.aiControl,
        utf8.encode(jsonEncode(<String, dynamic>{
          'req_id': reqId,
          'action': action,
          ...body,
        })),
      );
    }

    final String localHostKey = Platform.localHostname;
    try {
      switch (action) {
        case 'discover_apps':
          final String? cat = data['category']?.toString();
          final List<AppCandidate> apps =
              HostInspector.discoverInstalledApps(category: cat);
          final HostAiMemory mem = await memoryStore.getHostMemory(localHostKey);
          await reply(<String, dynamic>{
            'ok': true,
            'hostname': localHostKey,
            'os': Platform.operatingSystem,
            'apps': apps.map((AppCandidate a) => a.toJson()).toList(),
            'defaults': mem.defaults.map(
              (String k, AppCandidate v) => MapEntry<String, dynamic>(k, v.toJson()),
            ),
          });
        case 'launch_app':
          final bool dryRun = data['dry_run'] == true;
          if (!dryRun && !_isClientInputAllowed(session)) {
            await reply(<String, dynamic>{
              'ok': false,
              'blocked_by_view_only': true,
              'error':
                  'App launch blocked while host is in View-Only Mode or input is locked.',
            });
            return;
          }
          final String? cat = data['category']?.toString().toLowerCase();
          final String? appId = data['app_id']?.toString().toLowerCase();
          final String? appName = data['app_name']?.toString().toLowerCase();
          final String? url = data['url']?.toString();
          final List<AppCandidate> apps =
              HostInspector.discoverInstalledApps(category: cat);
          AppCandidate? chosen;
          if (appId != null && appId.isNotEmpty) {
            chosen = apps.cast<AppCandidate?>().firstWhere(
                  (AppCandidate? a) => a!.id.toLowerCase() == appId,
                  orElse: () => null,
                );
          }
          if (chosen == null && appName != null && appName.isNotEmpty) {
            chosen = apps.cast<AppCandidate?>().firstWhere(
                  (AppCandidate? a) =>
                      a!.name.toLowerCase().contains(appName) ||
                      a.source.toLowerCase().split(',').contains(appName),
                  orElse: () => null,
                );
          }
          if (chosen == null && cat != null) {
            final HostAiMemory mem =
                await memoryStore.getHostMemory(localHostKey);
            chosen = mem.defaults[cat];
            if (chosen == null && apps.length == 1) {
              chosen = apps.first;
            } else if (chosen == null && apps.length > 1) {
              await reply(<String, dynamic>{
                'ok': false,
                'needs_choice': true,
                'category': cat,
                'candidates':
                    apps.map((AppCandidate a) => a.toJson()).toList(),
              });
              return;
            }
          }
          if (chosen == null) {
            await reply(<String, dynamic>{
              'ok': false,
              'error': 'Matching installed application not found on host.',
            });
            return;
          }
          if (data['remember'] == true && cat != null && cat.isNotEmpty) {
            await memoryStore.setDefaultApp(localHostKey, cat, chosen);
          }
          int launchedPid = 0;
          if (!dryRun) {
            String args = '';
            if (url != null && url.trim().isNotEmpty) {
              final UrlValidationResult check =
                  validateExternalHttpUrlSyntax(url);
              if (!check.valid) {
                await reply(<String, dynamic>{
                  'ok': false,
                  'error': check.error ?? 'Invalid URL',
                });
                return;
              }
              args = check.uri?.toString() ?? url.trim();
            }
            launchedPid =
                nativeApi.spawnDetached(chosen.executable, arguments: args);
          }
          await reply(<String, dynamic>{
            'ok': true,
            'launched': !dryRun,
            'dry_run': dryRun,
            'pid': launchedPid,
            'app': chosen.toJson(),
          });
        case 'memory_get':
          final HostAiMemory mem = await memoryStore.getHostMemory(localHostKey);
          final Map<String, dynamic> resp = <String, dynamic>{
            'ok': true,
            'memory': mem.toJson(),
            'hostname': localHostKey,
          };
          if (data['include_apps'] == true) {
            resp['apps'] = HostInspector.discoverInstalledApps()
                .map((AppCandidate a) => a.toJson())
                .toList();
          }
          await reply(resp);
        case 'memory_update':
          if (!_isClientInputAllowed(session)) {
            await reply(<String, dynamic>{
              'ok': false,
              'blocked_by_view_only': true,
              'error':
                  'Host memory update blocked while host is in View-Only Mode or input is locked.',
            });
            return;
          }
          final Map<String, dynamic> patch = data['patch'] is Map
              ? Map<String, dynamic>.from(data['patch'] as Map)
              : data;
          final HostAiMemory updated =
              await _applyHostMemoryPatch(localHostKey, patch);
          await reply(<String, dynamic>{
            'ok': true,
            'memory': updated.toJson(),
            'hostname': localHostKey,
          });
        case 'capture_snapshot':
          final int q = (data['quality'] is num
                  ? (data['quality'] as num).round()
                  : 70)
              .clamp(25, 90);
          final Uint8List? snap = await captureSnapshotJpeg(quality: q);
          if (snap == null) {
            await reply(<String, dynamic>{
              'ok': false,
              'error': 'Unable to capture desktop snapshot on host.',
            });
            return;
          }
          await reply(<String, dynamic>{
            'ok': true,
            'mime': 'image/jpeg',
            'image_base64': base64Encode(snap),
            'bytes': snap.length,
            'hostname': localHostKey,
          });
        case 'clipboard_read':
          if (config['clipboard_sync_allowed'] == false) {
            await reply(<String, dynamic>{
              'ok': false,
              'error': 'Clipboard sync is disabled by host security policy.',
            });
            return;
          }
          final String text = nativeApi.clipboardGet()?.text ?? '';
          await reply(<String, dynamic>{
            'ok': true,
            'text': text.length > 131072 ? text.substring(0, 131072) : text,
          });
        case 'clipboard_write':
          if (config['clipboard_sync_allowed'] == false) {
            await reply(<String, dynamic>{
              'ok': false,
              'error': 'Clipboard sync is disabled by host security policy.',
            });
            return;
          }
          if (!_isClientInputAllowed(session)) {
            await reply(<String, dynamic>{
              'ok': false,
              'blocked_by_view_only': true,
              'error': 'Clipboard write blocked while host is in View-Only Mode.',
            });
            return;
          }
          final String text = (data['text'] ?? '').toString();
          final String bounded =
              text.length > 131072 ? text.substring(0, 131072) : text;
          nativeApi.clipboardSet(bounded);
          await reply(<String, dynamic>{'ok': true, 'chars': bounded.length});
        case 'health_snapshot':
          final Map<String, dynamic> health = HostInspector.collectHealthSnapshot(
            uptimeSec: uptimeSec,
            captureFps: _captureFps,
            connectedClients: authenticatedSessions.length,
          );
          health['version'] = appVersion;
          health['app_version'] = appVersion;
          health['protocol_version'] = kProtocolVersion;
          health['view_only_mode'] = config['view_only_mode'] == true;
          health['ollama_bridge_enabled'] =
              config['ollama_bridge_enabled'] != false;
          health['clipboard_sync_allowed'] =
              config['clipboard_sync_allowed'] != false;
          health['update_state'] = selfUpdater.getUpdateStatus();
          await reply(<String, dynamic>{'ok': true, 'health': health});
        default:
          await reply(<String, dynamic>{
            'ok': false,
            'error': 'Unknown OP_AI_CONTROL action: $action',
          });
      }
    } catch (e) {
      await reply(<String, dynamic>{'ok': false, 'error': '$e'});
    }
  }

  Future<HostAiMemory> _applyHostMemoryPatch(
    String hostId,
    Map<String, dynamic> patch,
  ) async {
    final String op = (patch['op'] ?? '').toString().toLowerCase();
    if (op == 'add_fact' && patch['fact'] is String) {
      return memoryStore.addFact(hostId, patch['fact'] as String);
    }
    if (op == 'remove_fact' && patch['needle'] is String) {
      return memoryStore.removeFact(hostId, patch['needle'] as String);
    }
    if (op == 'clear_default' && patch['category'] is String) {
      return memoryStore.clearDefaultApp(hostId, patch['category'] as String);
    }
    if (op == 'set_default' &&
        patch['category'] is String &&
        patch['app'] is Map) {
      return memoryStore.setDefaultApp(
        hostId,
        patch['category'] as String,
        AppCandidate.fromJson(Map<String, dynamic>.from(patch['app'] as Map)),
      );
    }
    return memoryStore.mutateHostMemory(hostId, (HostAiMemory cur) {
      final List<String> persistent = patch['persistent'] is List
          ? (patch['persistent'] as List)
              .map((Object? e) => e.toString().trim())
              .where((String s) => s.isNotEmpty)
              .take(200)
              .toList()
          : cur.facts;
      final List<String> sessionRules = patch['session'] is List
          ? (patch['session'] as List)
              .map((Object? e) => e.toString().trim())
              .where((String s) => s.isNotEmpty)
              .take(200)
              .toList()
          : cur.session;
      return cur.copyWith(facts: persistent, session: sessionRules);
    });
  }

  Future<void> _handleLlmStream(
    ClientSession session,
    Uint8List payload,
    int seq,
  ) async {
    if (payload.length > 4 * 1024 * 1024) {
      await session.sendPacket(
        BinaryOpcode.llmStream,
        utf8.encode(jsonEncode(<String, dynamic>{
          'error': 'Prompt payload exceeds 4 MiB limit',
          'done': true,
        })),
        seq: seq,
      );
      return;
    }

    Map<String, dynamic> data;
    try {
      final Object? obj = jsonDecode(utf8.decode(payload, allowMalformed: true));
      if (obj is! Map) return;
      data = Map<String, dynamic>.from(obj);
    } catch (_) {
      return;
    }

    String reqId = (data['req_id'] ?? '').toString().trim();
    if (reqId.length > 64) reqId = reqId.substring(0, 64);

    Future<void> sendLlmError(String msg) async {
      await session.sendPacket(
        BinaryOpcode.llmStream,
        utf8.encode(jsonEncode(<String, dynamic>{
          if (reqId.isNotEmpty) 'req_id': reqId,
          'error': msg,
          'done': true,
        })),
        seq: seq,
      );
    }

    final Set<int> allowedPorts = <int>{11434, 1234, 8080, 8000};
    final Object? cfgPort = config['ollama_port'] ??
        (config['_extra'] is Map
            ? (config['_extra'] as Map)['ollama_port']
            : null);
    if (cfgPort is int && cfgPort >= 1024 && cfgPort <= 65535) {
      allowedPorts.add(cfgPort);
    }
    final String envAllowed = Platform.environment['AI_LLM_ALLOWED_PORTS'] ?? '';
    for (final String part in envAllowed.split(',')) {
      final int? pVal = int.tryParse(part.trim());
      if (pVal != null && pVal >= 1024 && pVal <= 65535) {
        allowedPorts.add(pVal);
      }
    }
    final String envOllama = (Platform.environment['OLLAMA_HOST'] ?? '').trim();
    if (envOllama.isNotEmpty) {
      final Uri? parsedEnv =
          Uri.tryParse(envOllama.contains('://') ? envOllama : 'http://$envOllama');
      final String hn = parsedEnv?.host.toLowerCase() ?? '';
      if (parsedEnv != null &&
          (hn == '127.0.0.1' || hn == 'localhost' || hn == '::1') &&
          parsedEnv.hasPort &&
          parsedEnv.port >= 1024 &&
          parsedEnv.port <= 65535) {
        allowedPorts.add(parsedEnv.port);
      }
    }

    final String action =
        (data['action'] ?? 'generate').toString().trim().toLowerCase();
    final String backend =
        (data['backend'] ?? '').toString().trim().toLowerCase();

    final Object? rawPort = data['port'];
    int port;
    if (rawPort != null) {
      if (rawPort is! int || !allowedPorts.contains(rawPort)) {
        await sendLlmError('Disallowed local LLM port $rawPort (SSRF guard)');
        return;
      }
      port = rawPort;
    } else {
      port = backend == 'lmstudio'
          ? 1234
          : ((backend == 'llamacpp' || backend == 'openai_local')
              ? 8080
              : (cfgPort is int && allowedPorts.contains(cfgPort)
                  ? cfgPort
                  : 11434));
    }

    final http.Client client = (_llmHttpClient ??= http.Client());
    try {
      if (action == 'list_models') {
        final List<Map<String, dynamic>> models = <Map<String, dynamic>>[];
        final int ollamaPort =
            (rawPort is int && backend == 'ollama') ? rawPort : 11434;
        final List<int> oaiPorts = <int>[
          1234,
          8080,
          8000,
          if (rawPort is int &&
              rawPort != 11434 &&
              !const <int>{1234, 8080, 8000}.contains(rawPort))
            rawPort,
        ];

        final List<Future<List<Map<String, dynamic>>>> probes =
            <Future<List<Map<String, dynamic>>>>[
          () async {
            final List<Map<String, dynamic>> found = <Map<String, dynamic>>[];
            try {
              final http.Response r = await client
                  .get(Uri.parse('http://127.0.0.1:$ollamaPort/api/tags'))
                  .timeout(const Duration(milliseconds: 1500));
              if (r.statusCode == 200) {
                final Object? dec = jsonDecode(r.body);
                if (dec is Map && dec['models'] is List) {
                  for (final Object? m in dec['models'] as List) {
                    if (m is Map) {
                      final String mid =
                          (m['name'] ?? m['model'] ?? '').toString().trim();
                      if (mid.isNotEmpty) {
                        found.add(<String, dynamic>{
                          'id': mid,
                          'name': mid,
                          'backend': 'ollama',
                          'port': ollamaPort,
                        });
                      }
                    }
                  }
                }
              }
            } catch (_) {}
            return found;
          }(),
          for (final int pNum in oaiPorts)
            () async {
              final List<Map<String, dynamic>> found = <Map<String, dynamic>>[];
              try {
                final http.Response r = await client
                    .get(Uri.parse('http://127.0.0.1:$pNum/v1/models'))
                    .timeout(const Duration(milliseconds: 1000));
                if (r.statusCode == 200) {
                  final Object? dec = jsonDecode(r.body);
                  if (dec is Map && dec['data'] is List) {
                    for (final Object? m in dec['data'] as List) {
                      if (m is Map) {
                        final String mid = (m['id'] ?? '').toString().trim();
                        if (mid.isNotEmpty) {
                          found.add(<String, dynamic>{
                            'id': mid,
                            'name': mid,
                            'backend': pNum == 1234 ? 'lmstudio' : 'openai_local',
                            'port': pNum,
                          });
                        }
                      }
                    }
                  }
                }
              } catch (_) {}
              return found;
            }(),
        ];
        final List<List<Map<String, dynamic>>> results =
            await Future.wait(probes);
        for (final List<Map<String, dynamic>> batch in results) {
          models.addAll(batch);
        }

        await session.sendPacket(
          BinaryOpcode.llmStream,
          utf8.encode(jsonEncode(<String, dynamic>{
            if (reqId.isNotEmpty) 'req_id': reqId,
            'action': 'list_models',
            'event': 'LLM_MODELS',
            'models': models,
            'done': true,
          })),
          seq: seq,
        );
        return;
      }

      final String model =
          (data['model'] ?? 'qwen2.5-coder:latest').toString().trim();
      if (!_llmModelRe.hasMatch(model)) {
        await sendLlmError('Invalid local LLM model identifier');
        return;
      }

      final bool useOpenAiSse = backend == 'lmstudio' ||
          backend == 'llamacpp' ||
          backend == 'openai_local' ||
          (backend.isEmpty && (port == 1234 || port == 8080 || port == 8000));

      late final Uri uri;
      late final Map<String, dynamic> reqBody;

      if (action == 'chat') {
        final Object? rawMsgs = data['messages'];
        if (rawMsgs is! List || rawMsgs.isEmpty) {
          await sendLlmError('messages list is required for chat');
          return;
        }
        final List<Map<String, dynamic>> msgs = <Map<String, dynamic>>[];
        final int startIdx = rawMsgs.length > 24 ? rawMsgs.length - 24 : 0;
        for (int i = startIdx; i < rawMsgs.length; i++) {
          final Object? item = rawMsgs[i];
          if (item is! Map) continue;
          String role = (item['role'] ?? 'user').toString();
          if (role != 'system' && role != 'user' && role != 'assistant') {
            role = role == 'model' ? 'assistant' : 'user';
          }
          String content = (item['content'] ?? '').toString();
          if (content.length > 32768) content = content.substring(0, 32768);
          final Map<String, dynamic> entry = <String, dynamic>{
            'role': role,
            'content': content,
          };
          if (!useOpenAiSse && item['images'] is List && (item['images'] as List).isNotEmpty) {
            entry['images'] = (item['images'] as List)
                .whereType<String>()
                .where((String img) => img.length <= 2 * 1024 * 1024)
                .take(4)
                .toList();
          }
          msgs.add(entry);
        }

        if (useOpenAiSse) {
          uri = Uri.parse('http://127.0.0.1:$port/v1/chat/completions');
        } else {
          uri = Uri.parse('http://127.0.0.1:$port/api/chat');
        }
        reqBody = <String, dynamic>{
          'model': model,
          'messages': msgs,
          'stream': true,
        };
      } else {
        final String prompt = (data['prompt'] ?? '').toString();
        if (utf8.encode(prompt).length > 32768) {
          await sendLlmError('Prompt exceeds 32 KiB limit');
          return;
        }
        if (useOpenAiSse) {
          uri = Uri.parse('http://127.0.0.1:$port/v1/chat/completions');
          reqBody = <String, dynamic>{
            'model': model,
            'messages': <Map<String, dynamic>>[
              <String, dynamic>{'role': 'user', 'content': prompt},
            ],
            'stream': true,
          };
        } else {
          uri = Uri.parse('http://127.0.0.1:$port/api/generate');
          reqBody = <String, dynamic>{
            'model': model,
            'prompt': prompt,
            'stream': true,
          };
        }
      }

      final http.Request req = http.Request('POST', uri)
        ..followRedirects = false
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode(reqBody);
      final http.StreamedResponse resp =
          await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        await sendLlmError('Local LLM HTTP ${resp.statusCode}');
        return;
      }

      const int maxStreamBytes = 2 * 1024 * 1024;
      int totalStreamed = 0;
      bool sentDone = false;

      Future<void> emitToken(String token) async {
        if (token.isEmpty || !_running || session.isClosed) return;
        final List<int> pktBytes = reqId.isNotEmpty
            ? utf8.encode(jsonEncode(<String, dynamic>{
                'req_id': reqId,
                'token': token,
              }))
            : utf8.encode(token);
        if (totalStreamed + pktBytes.length > maxStreamBytes) return;
        totalStreamed += pktBytes.length;
        await session.sendPacket(BinaryOpcode.llmStream, pktBytes, seq: seq);
      }

      Future<void> emitDone() async {
        if (sentDone || !_running || session.isClosed) return;
        sentDone = true;
        final List<int> eofBytes = utf8.encode(jsonEncode(<String, dynamic>{
          if (reqId.isNotEmpty) 'req_id': reqId,
          'done': true,
        }));
        await session.sendPacket(BinaryOpcode.llmStream, eofBytes, seq: seq);
      }

      await for (final String rawLine in resp.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 45))) {
        if (!_running || session.isClosed) break;
        final String line = rawLine.trim();
        if (line.isEmpty) continue;

        if (line.startsWith('data:')) {
          final String dataPart = line.substring(5).trim();
          if (dataPart == '[DONE]') {
            await emitDone();
            break;
          }
          try {
            final Object? parsed = jsonDecode(dataPart);
            if (parsed is Map) {
              if (parsed['error'] != null) {
                await sendLlmError(parsed['error'].toString());
                sentDone = true;
                break;
              }
              String delta = '';
              final Object? choices = parsed['choices'];
              if (choices is List && choices.isNotEmpty && choices.first is Map) {
                final Map<dynamic, dynamic> c0 = choices.first as Map;
                if (c0['delta'] is Map && (c0['delta'] as Map)['content'] != null) {
                  delta = (c0['delta'] as Map)['content'].toString();
                } else if (c0['text'] != null) {
                  delta = c0['text'].toString();
                }
              }
              if (delta.isNotEmpty) {
                await emitToken(delta);
                if (totalStreamed >= maxStreamBytes) break;
              }
            }
          } catch (_) {}
          continue;
        }

        try {
          final Object? parsed = jsonDecode(line);
          if (parsed is Map) {
            if (parsed['error'] != null) {
              await sendLlmError(parsed['error'].toString());
              sentDone = true;
              break;
            }
            final String token = ((parsed['message'] is Map
                        ? (parsed['message'] as Map)['content']
                        : null) ??
                    parsed['response'] ??
                    '')
                .toString();
            if (token.isNotEmpty) {
              await emitToken(token);
              if (totalStreamed >= maxStreamBytes) break;
            }
            if (parsed['done'] == true) {
              await emitDone();
              break;
            }
          }
        } catch (_) {}
      }

      if (!sentDone && _running && !session.isClosed) {
        await emitDone();
      }
    } catch (e) {
      await sendLlmError('$e');
    }
  }

  Future<void> _handleHello(
    ClientSession session,
    Uint8List payload,
    int seq,
  ) async {
    Map<String, dynamic> clientInfo = <String, dynamic>{};
    if (payload.isNotEmpty) {
      try {
        final Object? obj =
            jsonDecode(utf8.decode(payload, allowMalformed: true));
        if (obj is Map) {
          clientInfo = Map<String, dynamic>.from(obj);
          session.helloCaps = clientInfo;
        }
      } catch (_) {}
    }
    final Object? pv = clientInfo['protocol_version'];
    bool compatible = true;
    bool upgradeRequired = false;
    if (pv is int && pv < kMinProtocolVersion) {
      compatible = false;
      upgradeRequired = true;
    }
    await session.sendPacket(
      BinaryOpcode.hello,
      utf8.encode(jsonEncode(<String, dynamic>{
        'event': 'HELLO',
        'app_version': appVersion,
        'version': appVersion,
        'protocol_version': kProtocolVersion,
        'min_protocol_version': kMinProtocolVersion,
        'min_compatible_client': '0.120.0',
        'capabilities': getAdvertisedCapabilities(),
        'compatible': compatible,
        'upgrade_required': upgradeRequired,
        'hostname': Platform.localHostname,
        'os': _osDisplayName(),
      })),
      seq: seq,
    );
  }

  Future<void> _handleUpdateTrigger(
    ClientSession session,
    Uint8List payload,
    int seq,
  ) async {
    String reqId = '';
    try {
      final Map<String, dynamic> data = payload.isNotEmpty
          ? Map<String, dynamic>.from(
              jsonDecode(utf8.decode(payload, allowMalformed: true)) as Map,
            )
          : <String, dynamic>{};
      reqId = (data['req_id'] ?? '').toString();
      if (reqId.length > 64) reqId = reqId.substring(0, 64);
      final String action =
          (data['action'] ?? 'status').toString().trim().toLowerCase();

      if (action == 'status') {
        final Map<String, dynamic> st = selfUpdater.getUpdateStatus();
        await session.sendPacket(
          BinaryOpcode.updateTrigger,
          utf8.encode(jsonEncode(<String, dynamic>{
            'event': 'UPDATE_STATUS',
            'req_id': reqId,
            'app_version': appVersion,
            'protocol_version': kProtocolVersion,
            ...st,
          })),
          seq: seq,
        );
        return;
      }

      if (action == 'relay_manifest') {
        final found = selfUpdater.findLocalReleaseManifest();
        final Map<String, dynamic> resp = found == null
            ? <String, dynamic>{
                'event': 'UPDATE_ERROR',
                'req_id': reqId,
                'error': 'No signed local release manifest available to relay',
              }
            : <String, dynamic>{
                'event': 'MANIFEST_RELAY',
                'req_id': reqId,
                'manifest': found.rawManifest,
                'signature_b64': found.signatureB64,
                'app_version': appVersion,
              };
        await session.sendPacket(
          BinaryOpcode.updateTrigger,
          utf8.encode(jsonEncode(resp)),
          seq: seq,
        );
        return;
      }

      if (action == 'check' || action == 'apply') {
        Map<String, dynamic>? manifestObj = data['manifest'] is Map
            ? Map<String, dynamic>.from(data['manifest'] as Map)
            : null;
        String sigB64 =
            (data['signature_b64'] ?? data['signature'] ?? '').toString().trim();
        final String manifestUrl = (data['manifest_url'] ?? '').toString().trim();
        final String? sigUrl = (data['sig_url']?.toString().trim().isNotEmpty ?? false)
            ? data['sig_url'].toString().trim()
            : null;

        if (manifestObj == null && manifestUrl.isNotEmpty) {
          final fetched = await selfUpdater.fetchAndVerifyManifest(
            manifestUrl: manifestUrl,
            sigUrl: sigUrl,
          );
          manifestObj = fetched.rawManifest;
          sigB64 = fetched.signatureB64;
        } else if (manifestObj == null) {
          final found = selfUpdater.findLocalReleaseManifest();
          if (found == null) {
            throw StateError('Missing manifest_url or signed manifest payload');
          }
          manifestObj = found.rawManifest;
          sigB64 = found.signatureB64;
        } else {
          if (selfUpdater.verifyInlineManifest(manifestObj, sigB64) == null) {
            throw const FormatException(
                'Ed25519 manifest signature verification failed');
          }
        }

        final String latestVer = (manifestObj['version'] ?? manifestObj['tag'] ?? '')
            .toString()
            .replaceFirst(_leadingVRe, '');
        final bool isNewer = compareSemver(latestVer, appVersion) > 0;

        if (action == 'check') {
          await session.sendPacket(
            BinaryOpcode.updateTrigger,
            utf8.encode(jsonEncode(<String, dynamic>{
              'event': isNewer ? 'UPDATE_AVAILABLE' : 'UPDATE_UP_TO_DATE',
              'req_id': reqId,
              'current_version': appVersion,
              'latest_version': latestVer,
              'update_available': isNewer,
              'manifest': manifestObj,
              'signature_b64': sigB64,
            })),
            seq: seq,
          );
          return;
        }

        if (!_isClientInputAllowed(session)) {
          await session.sendPacket(
            BinaryOpcode.updateTrigger,
            utf8.encode(jsonEncode(<String, dynamic>{
              'event': 'UPDATE_ERROR',
              'req_id': reqId,
              'error': 'Update apply blocked in View-Only Mode',
            })),
            seq: seq,
          );
          return;
        }

        final String prof = (config['security_profile'] ?? 'balanced').toString();
        if ((prof == 'strict' || prof == 'zero_trust') &&
            config['require_hitl_approval'] != false) {
          final bool approved = await _awaitHitlApproval(
            session: session,
            cmdStr: 'apply-update $latestVer',
            reason: 'Host self-update to v$latestVer requested remotely',
            isBinary: true,
          );
          if (!approved) {
            await session.sendPacket(
              BinaryOpcode.updateTrigger,
              utf8.encode(jsonEncode(<String, dynamic>{
                'event': 'UPDATE_ERROR',
                'req_id': reqId,
                'error': 'Update rejected by HITL gate',
              })),
              seq: seq,
            );
            return;
          }
        }

        final String? localArt = data['local_artifact_path']?.toString();
        final Map<String, dynamic> stageRes =
            await selfUpdater.stageAndPromoteUpdate(
          rawManifest: manifestObj,
          sigB64: sigB64,
          localArtifactFile:
              (localArt != null && localArt.isNotEmpty) ? File(localArt) : null,
        );
        _exitCode = (stageRes['exit_code'] as int?) ?? kExitCodeApplyUpdate;
        await session.sendPacket(
          BinaryOpcode.updateTrigger,
          utf8.encode(jsonEncode(<String, dynamic>{
            'event': 'UPDATE_APPLYING',
            'req_id': reqId,
            'version': stageRes['version'],
            'exit_code': _exitCode,
          })),
          seq: seq,
        );

        if (data['dry_run_no_exit'] != true) {
          Timer(const Duration(milliseconds: 150), () {
            unawaited(stop());
            onRequestExit?.call(_exitCode);
          });
        }
        return;
      }

      await session.sendPacket(
        BinaryOpcode.updateTrigger,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'UPDATE_ERROR',
          'req_id': reqId,
          'error': 'Unknown update action: $action',
        })),
        seq: seq,
      );
    } catch (e) {
      await session.sendPacket(
        BinaryOpcode.updateTrigger,
        utf8.encode(jsonEncode(<String, dynamic>{
          'event': 'UPDATE_ERROR',
          'req_id': reqId,
          'error': '$e',
        })),
        seq: seq,
      );
    }
  }

  // ===========================================================================
  // STREAMING PIPELINE & TELEMETRY HEARTBEAT
  // ===========================================================================

  void _startStreamLoop() {
    _streamTimer?.cancel();
    _nextFrameDeadlineUs = _streamClock.elapsedMicroseconds;
    _scheduleNextStreamTick(0);
  }

  void _scheduleNextStreamTick(int delayUs) {
    if (!_running) return;
    _streamTimer?.cancel();
    _streamTimer = Timer(
      delayUs <= 0 ? Duration.zero : Duration(microseconds: delayUs),
      () => unawaited(_streamTick()),
    );
  }

  Future<void> _streamTick() async {
    if (!_running || _streamTickInFlight) return;
    if (config['paused'] == true || _sessions.isEmpty) {
      _captureFps = 0.0;
      _nextFrameDeadlineUs = _streamClock.elapsedMicroseconds;
      _scheduleNextStreamTick(50000);
      return;
    }

    _readyScratch.clear();
    final bool aeadReq = _isAeadRequired();
    for (final ClientSession s in _sessions.values) {
      if (s.authenticated &&
          !s.streamPaused &&
          (!aeadReq || s.isVaultEstablished) &&
          (s.vault == null || s.isVaultEstablished)) {
        _readyScratch.add(s);
      }
    }
    if (_readyScratch.isEmpty) {
      _captureFps = 0.0;
      _nextFrameDeadlineUs = _streamClock.elapsedMicroseconds;
      _scheduleNextStreamTick(50000);
      return;
    }

    _streamTickInFlight = true;
    int nextIntervalUs = 1000000 ~/ _currentStreamTargetFps.clamp(5, 120);
    int activeTargetCodecId = _activeCodecId;
    bool rescheduleInFinally = true;
    try {
      if (!_encodersProbed) {
        _probeEncodersSafe();
      }

      final EffectiveStreamTarget target = abrManager.computeEffectiveTarget(
        _readyScratch.map((ClientSession s) => s.id),
        h264Available: _h264Available,
        hevcAvailable: _hevcAvailable,
      );
      activeTargetCodecId = target.codecId;
      if (target.activeClientCount == 0) {
        rescheduleInFinally = false;
        _captureFps = 0.0;
        _nextFrameDeadlineUs = _streamClock.elapsedMicroseconds;
        _scheduleNextStreamTick(50000);
        return;
      }

      // Check credit window across live clients BEFORE spending GPU/CPU capture cycles.
      // Momentary credit-window saturation is normal pacing, NOT a dropped frame —
      // never call onFrameDropped() or trigger a keyframe storm here.
      bool anyCanAccept = false;
      for (final ClientSession s in _readyScratch) {
        final ClientStreamProfile prof = abrManager.getProfile(s.id);
        if (prof.isSnapshotOnly || !prof.streamEnabled) continue;
        final ClientCongestionController ctrl = abrManager.getController(s.id);
        if (!prof.ackCapable || ctrl.canSendFrame()) {
          anyCanAccept = true;
          break;
        }
      }
      if (!anyCanAccept) {
        nextIntervalUs = 8000;
        return;
      }

      final int nowBackoffMs = DateTime.now().millisecondsSinceEpoch;
      if (_nextCaptureRetryMs > 0 && nowBackoffMs < _nextCaptureRetryMs) {
        nextIntervalUs = (_nextCaptureRetryMs - nowBackoffMs).clamp(10, 250) * 1000;
        return;
      }

      _currentStreamTargetFps = target.fps.clamp(5, 120);
      nextIntervalUs = 1000000 ~/ _currentStreamTargetFps;
      final int captureTimeoutMs = (1000 ~/ _currentStreamTargetFps).clamp(4, 24);

      final int wantCodec = target.codecId == FrameCodec.hevcAnnexB
          ? VideoCodec.hevc
          : VideoCodec.h264;
      final bool wantHw = target.codecId != FrameCodec.jpeg;
      final bool wantCursor = abrManager.cursorEnabled;

      if (_captureSession == null || _captureSession!.isDestroyed) {
        _captureSession = await _createCaptureSessionSafe(target);
      } else if (_activeCapCodec != wantCodec ||
          _activeCapWidth != target.width ||
          _activeCapHeight != target.height ||
          _activeCapFps != target.fps ||
          _activeCapCursorEnabled != wantCursor) {
        try {
          await _captureSession!.reconfigureAsync(CaptureConfig(
            monitorIndex: _activeMonitorIndex - 1,
            targetWidth: target.width,
            targetHeight: target.height,
            fps: target.fps,
            bitrateBps: target.h264BitrateBps,
            codec: wantCodec,
            preferHardware: wantHw,
            compositeCursor: wantCursor,
          ));
          _activeCapWidth = target.width;
          _activeCapHeight = target.height;
          _activeCapFps = target.fps;
          _activeCapCodec = wantCodec;
          _activeCapBitrateBps = target.h264BitrateBps;
          _activeCapCursorEnabled = wantCursor;
          _lastBitrateUpdateMs = DateTime.now().millisecondsSinceEpoch;
          for (final ClientSession s in _readyScratch) {
            s.needsKeyframe = true;
          }
        } on NativeException catch (e) {
          await _handleCaptureFailure(target.codecId, e);
          return;
        } catch (e) {
          await _handleCaptureFailure(
            target.codecId,
            NativeException(NativeStatus.internal, e.toString()),
          );
          return;
        }
      } else if (_activeCapBitrateBps > 0) {
        final int diff = (target.h264BitrateBps - _activeCapBitrateBps).abs();
        final int nowMs = DateTime.now().millisecondsSinceEpoch;
        if (diff * 10 >= _activeCapBitrateBps &&
            (nowMs - _lastBitrateUpdateMs) >= 400) {
          try {
            _captureSession!.setBitrate(target.h264BitrateBps);
            _activeCapBitrateBps = target.h264BitrateBps;
            _lastBitrateUpdateMs = nowMs;
          } catch (_) {}
        }
      }

      final CaptureSession? cap = _captureSession;
      if (cap == null) return;

      bool anyNeedKey = false;
      for (final ClientSession s in _readyScratch) {
        if (s.needsKeyframe) {
          anyNeedKey = true;
          break;
        }
      }
      if (anyNeedKey) {
        try {
          cap.requestKeyframe();
        } catch (_) {}
      }

      FrameEnvelope? envelope;
      Uint8List? midHeader;
      Uint8List? rawPayload;
      bool isKeyOrFull = false;

      if (target.codecId == FrameCodec.h264AnnexB ||
          target.codecId == FrameCodec.hevcAnnexB) {
        final EncodedPacket? pkt = await cap.encodeNext(timeoutMs: captureTimeoutMs);
        if (pkt != null && pkt.data.isNotEmpty) {
          _captureErrorBackoffMs = 0;
          _nextCaptureRetryMs = 0;
          _activeCodecId = pkt.codec == VideoCodec.hevc
              ? FrameCodec.hevcAnnexB
              : FrameCodec.h264AnnexB;
          if (pkt.backendName.isNotEmpty) _hwEncoderName = pkt.backendName;
          _hwAccel = pkt.isHardware;
          isKeyOrFull = pkt.isKeyframe;
          final int frameFlags = isKeyOrFull ? FrameFlags.keyframe : 0;
          if (target.useFrameEnvelope) {
            envelope = FrameEnvelope(
              codecId: _activeCodecId,
              frameFlags: frameFlags,
              width: pkt.width,
              height: pkt.height,
              captureTsUs: pkt.timestampUs,
              quality: target.quality,
            );
          }
          rawPayload = pkt.data;
        }
      } else {
        final DirtyJpeg? dj = await cap.dirtyJpeg(
          timeoutMs: captureTimeoutMs,
          quality: target.quality,
        );
        if (dj != null && dj.jpeg.isNotEmpty) {
          _captureErrorBackoffMs = 0;
          _nextCaptureRetryMs = 0;
          _activeCodecId = FrameCodec.jpeg;
          if (target.useFrameEnvelope) {
            final DirtyRect? dirty =
                (!dj.isFullFrame && target.useDirtyRects && dj.rects.isNotEmpty)
                    ? dj.rects.first
                    : null;
            final bool validDirtyTile = dirty != null &&
                dirty.width > 0 &&
                dirty.height > 0 &&
                dirty.x >= 0 &&
                dirty.y >= 0 &&
                dirty.x + dirty.width <= dj.frameWidth &&
                dirty.y + dirty.height <= dj.frameHeight;
            final int frameFlags =
                validDirtyTile ? FrameFlags.dirtyRects : FrameFlags.keyframe;
            isKeyOrFull = !validDirtyTile;
            if (validDirtyTile) {
              writeDirtyRectTileHeader(
                _dirtyTileHeaderScratch,
                x: dirty.x,
                y: dirty.y,
                width: dirty.width,
                height: dirty.height,
                byteLength: dj.jpeg.length,
              );
              midHeader = _dirtyTileHeaderScratch;
            }
            envelope = FrameEnvelope(
              codecId: FrameCodec.jpeg,
              frameFlags: frameFlags,
              width: dj.frameWidth,
              height: dj.frameHeight,
              captureTsUs: dj.timestampUs,
              rectCount: validDirtyTile ? 1 : 0,
              quality: target.quality,
            );
          } else {
            isKeyOrFull = true;
          }
          rawPayload = dj.jpeg;
          if (isKeyOrFull) {
            _lastFullJpegCache = dj.jpeg;
            _lastFullJpegAtMs = DateTime.now().millisecondsSinceEpoch;
          }
        }
      }

      if (rawPayload == null) return;

      final String activeCodecLabel = FrameCodec.nameOf(_activeCodecId);
      final List<Future<void>> dispatches = <Future<void>>[];
      for (final ClientSession s in _readyScratch) {
        final ClientStreamProfile prof = abrManager.getProfile(s.id);
        if (prof.isSnapshotOnly || !prof.streamEnabled) continue;
        final ClientCongestionController ctrl = abrManager.getController(s.id);
        if (prof.ackCapable && !ctrl.canSendFrame()) {
          // Per-client credit window full: skip this client cleanly without keyframe storm.
          continue;
        }
        // Prevent decoder reference corruption by holding P-frames (and partial JPEG tiles)
        // when client needs a keyframe / full frame.
        if (s.needsKeyframe && !isKeyOrFull) {
          continue;
        }
        if (isKeyOrFull) {
          s.needsKeyframe = false;
        }
        s.explicitSyncRequested = false;
        s.activeCodec = activeCodecLabel;
        final Uint8List? clientMid =
            midHeader != null ? Uint8List.fromList(midHeader) : null;
        final int t0Us = _streamClock.elapsedMicroseconds;
        final FrameEnvelope? env = envelope;
        final Uint8List payloadToSend = rawPayload;
        dispatches.add(
          (env != null
                  ? s.sendFrameEnvelope(env, payloadToSend, midHeader: clientMid)
                  : s.sendPacket(BinaryOpcode.frame, payloadToSend))
              .then((int sentSeq) {
            final double sendDtMs =
                (_streamClock.elapsedMicroseconds - t0Us) / 1000.0;
            if (sentSeq > 0) {
              ctrl.onFrameDispatched(sentSeq, sendDtMs: sendDtMs);
            }
          }).catchError((_) {}),
        );
      }
      if (dispatches.isNotEmpty) {
        await Future.wait(dispatches);
      }

      // Measure real live FPS over 1s sliding window
      _framesWindowCount++;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      final int elapsedMs = nowMs - _framesWindowStartMs;
      if (elapsedMs >= 1000) {
        _captureFps =
            double.parse((_framesWindowCount * 1000.0 / elapsedMs).toStringAsFixed(1));
        _framesWindowCount = 0;
        _framesWindowStartMs = nowMs;
      }
    } on NativeException catch (e) {
      await _handleCaptureFailure(activeTargetCodecId, e);
    } catch (e) {
      addLog('WARN', 'Stream tick error: $e');
    } finally {
      _streamTickInFlight = false;
      if (rescheduleInFinally && _running && _readyScratch.isNotEmpty) {
        final int nowUs = _streamClock.elapsedMicroseconds;
        _nextFrameDeadlineUs += nextIntervalUs;
        if (_nextFrameDeadlineUs < nowUs - nextIntervalUs) {
          _nextFrameDeadlineUs = nowUs;
        }
        _scheduleNextStreamTick(_nextFrameDeadlineUs - nowUs);
      }
    }
  }

  /// Writes a 12-byte big-endian `DirtyRectTile` header (`!HHHHI`) into [out].
  static void writeDirtyRectTileHeader(
    Uint8List out, {
    required int x,
    required int y,
    required int width,
    required int height,
    required int byteLength,
    int offset = 0,
  }) {
    final ByteData bd = ByteData.sublistView(out);
    bd.setUint16(offset, x, Endian.big);
    bd.setUint16(offset + 2, y, Endian.big);
    bd.setUint16(offset + 4, width, Endian.big);
    bd.setUint16(offset + 6, height, Endian.big);
    bd.setUint32(offset + 8, byteLength, Endian.big);
  }

  Future<void> _handleCaptureFailure(int failedCodecId, NativeException e) async {
    final String nativeMsg = e.message.isNotEmpty ? e.message : nativeApi.lastError;
    if (nativeMsg.contains('DuplicateOutput')) {
      await _destroyCaptureSessionAsync();
      _captureErrorBackoffMs = 150;
      _nextCaptureRetryMs = DateTime.now().millisecondsSinceEpoch + 150;
      addLog(
        'WARN',
        'Transient DuplicateOutput contention ($nativeMsg); retrying in 150ms without disabling encoder.',
      );
      for (final ClientSession s in _sessions.values) {
        if (s.authenticated) s.needsKeyframe = true;
      }
      return;
    }

    final bool isCodecError = e.status == NativeStatus.initFailed ||
        e.status == NativeStatus.encodeFailed ||
        e.status == NativeStatus.notSupported ||
        e.status == NativeStatus.osFailed;

    if (isCodecError && failedCodecId == FrameCodec.hevcAnnexB && _hevcAvailable) {
      _hevcAvailable = false;
      addLog(
        'WARN',
        'HEVC capture/encode failed (status=${e.status}: $nativeMsg); stepping down to ${_h264Available ? "H.264" : "Dirty-JPEG"}.',
      );
      await _destroyCaptureSessionAsync();
      for (final ClientSession s in _sessions.values) {
        if (s.authenticated) s.needsKeyframe = true;
      }
      return;
    }

    if (isCodecError && failedCodecId == FrameCodec.h264AnnexB && _h264Available) {
      _h264Available = false;
      _hwAccel = false;
      addLog(
        'WARN',
        'H.264 capture/encode failed (status=${e.status}: $nativeMsg); stepping down to Dirty-JPEG.',
      );
      await _destroyCaptureSessionAsync();
      for (final ClientSession s in _sessions.values) {
        if (s.authenticated) s.needsKeyframe = true;
      }
      return;
    }

    if (e.status == NativeStatus.accessLost ||
        e.status == NativeStatus.internal ||
        e.status == NativeStatus.osFailed ||
        isCodecError) {
      await _destroyCaptureSessionAsync();
      _captureErrorBackoffMs = _captureErrorBackoffMs <= 0
          ? 100
          : (_captureErrorBackoffMs * 2).clamp(100, 2000);
      _nextCaptureRetryMs =
          DateTime.now().millisecondsSinceEpoch + _captureErrorBackoffMs;
      addLog(
        'ERROR',
        'Capture pipeline error (status=${e.status}: $nativeMsg); retrying in ${_captureErrorBackoffMs}ms.',
      );
      for (final ClientSession s in _sessions.values) {
        if (s.authenticated) s.needsKeyframe = true;
      }
    }
  }

  Future<CaptureSession?> _createCaptureSessionSafe(
    EffectiveStreamTarget target,
  ) async {
    try {
      final int codec = target.codecId == FrameCodec.hevcAnnexB
          ? VideoCodec.hevc
          : VideoCodec.h264;
      final bool wantCursor = abrManager.cursorEnabled;
      final CaptureSession cap = nativeApi.createCapture(CaptureConfig(
        monitorIndex: _activeMonitorIndex - 1,
        targetWidth: target.width,
        targetHeight: target.height,
        fps: target.fps,
        bitrateBps: target.h264BitrateBps,
        codec: codec,
        preferHardware: target.codecId != FrameCodec.jpeg,
        compositeCursor: wantCursor,
      ));
      _activeCapWidth = target.width;
      _activeCapHeight = target.height;
      _activeCapFps = target.fps;
      _activeCapCodec = codec;
      _activeCapBitrateBps = target.h264BitrateBps;
      _activeCapCursorEnabled = wantCursor;
      _lastBitrateUpdateMs = DateTime.now().millisecondsSinceEpoch;
      return cap;
    } on NativeException catch (e) {
      await _handleCaptureFailure(target.codecId, e);
      return null;
    } catch (e) {
      await _handleCaptureFailure(
        target.codecId,
        NativeException(NativeStatus.internal, e.toString()),
      );
      return null;
    }
  }

  /// Captures a single full-frame JPEG snapshot decoupled from dirty-rect stream state,
  /// reusing the active capture session when streaming so DXGI DuplicateOutput never collides.
  Future<Uint8List?> captureSnapshotJpeg({int quality = 70}) {
    final Future<Uint8List?>? existing = _snapshotInFlight;
    if (existing != null) return existing;
    final Future<Uint8List?> fut = _captureSnapshotJpegImpl(quality: quality);
    _snapshotInFlight = fut;
    fut.whenComplete(() {
      if (identical(_snapshotInFlight, fut)) {
        _snapshotInFlight = null;
      }
    });
    return fut;
  }

  Future<Uint8List?> _captureSnapshotJpegImpl({int quality = 70}) async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final CaptureSession? active = _captureSession;
    if (active != null && !active.isDestroyed) {
      final Uint8List? cached = _lastFullJpegCache;
      if (cached != null && (nowMs - _lastFullJpegAtMs) < 2500) {
        return cached;
      }
      try {
        final DirtyJpeg? dj =
            await active.dirtyJpeg(timeoutMs: 200, quality: quality);
        if (dj != null && dj.jpeg.isNotEmpty) {
          if (dj.isFullFrame) {
            _lastFullJpegCache = dj.jpeg;
            _lastFullJpegAtMs = DateTime.now().millisecondsSinceEpoch;
          }
          return dj.jpeg;
        }
      } catch (e) {
        addLog('WARN', 'Snapshot capture (active session) failed: $e');
      }
      return cached;
    }

    try {
      final CaptureSession temp = nativeApi.createCapture(CaptureConfig(
        monitorIndex: _activeMonitorIndex - 1,
        fps: 15,
        compositeCursor: abrManager.cursorEnabled,
      ));
      try {
        final DirtyJpeg? dj =
            await temp.dirtyJpeg(timeoutMs: 250, quality: quality);
        if (dj != null && dj.jpeg.isNotEmpty) {
          _lastFullJpegCache = dj.jpeg;
          _lastFullJpegAtMs = DateTime.now().millisecondsSinceEpoch;
          return dj.jpeg;
        }
      } finally {
        await temp.destroyAsync();
      }
    } catch (e) {
      addLog('WARN', 'Snapshot capture failed: $e');
    }
    if (nativeApi.isAvailable || nativeApi.backendLabel == 'headless') {
      return _lastFullJpegCache;
    }
    return Uint8List.fromList(kMinimalValidJpeg);
  }

  /// Samples real OS CPU, RAM, and Disk counters when native DLL is loaded,
  /// falling back gracefully to process RSS when headless/fake.
  ({double cpuPercent, double ramTotalGb, double ramUsedGb, double ramPercent, double diskPercent})
      sampleSystemMetrics() {
    final double rssGb = double.parse(
        (ProcessInfo.currentRss / (1024 * 1024 * 1024)).toStringAsFixed(3));
    SystemMetrics? sys;
    try {
      sys = nativeApi.getSystemMetrics();
    } catch (_) {}
    if (sys == null) {
      return (
        cpuPercent: 0.0,
        ramTotalGb: 0.0,
        ramUsedGb: rssGb,
        ramPercent: 0.0,
        diskPercent: 0.0,
      );
    }
    final double cpu = double.parse(sys.cpuPercent.clamp(0.0, 100.0).toStringAsFixed(1));
    final double ramTotal = double.parse(sys.ramTotalGb.clamp(0.0, 1048576.0).toStringAsFixed(2));
    final double ramUsed = ramTotal > 0
        ? double.parse(sys.ramUsedGb.clamp(0.0, ramTotal).toStringAsFixed(2))
        : rssGb;
    final double ramPct = ramTotal > 0
        ? double.parse(((ramUsed / ramTotal) * 100.0).clamp(0.0, 100.0).toStringAsFixed(1))
        : 0.0;
    final double diskPct = double.parse(sys.diskPercent.clamp(0.0, 100.0).toStringAsFixed(1));
    return (
      cpuPercent: cpu,
      ramTotalGb: ramTotal,
      ramUsedGb: ramUsed,
      ramPercent: ramPct,
      diskPercent: diskPct,
    );
  }

  Future<void> _broadcastTelemetry() async {
    if (!_running || _sessions.isEmpty) return;
    final List<ClientSession> targets = authenticatedSessions
        .where((ClientSession s) => !_isAeadRequired() || s.isVaultEstablished)
        .toList();
    if (targets.isEmpty) return;

    final metrics = sampleSystemMetrics();
    final List<String> codecs = <String>[
      if (_h264Available) 'h264',
      if (_hevcAvailable) 'hevc',
      'jpeg',
    ];
    final Map<String, dynamic> telemetry = <String, dynamic>{
      'hostname': Platform.localHostname,
      'cpu_percent': metrics.cpuPercent,
      'cpu_cores': Platform.numberOfProcessors,
      'ram_percent': metrics.ramPercent,
      'ram_used_gb': metrics.ramUsedGb,
      'ram_total_gb': metrics.ramTotalGb,
      'disk_percent': metrics.diskPercent,
      'capture_fps': _captureFps,
      'target_fps': config['target_fps'] ?? 60,
      'jpeg_quality': abrManager.defaultQuality,
      'capture_backend': nativeApi.backendLabel,
      'jpeg_encoder': nativeApi.isAvailable ? 'wic' : 'fake',
      'os': _osDisplayName(),
      'version': appVersion,
      'app_version': appVersion,
      'protocol': 'CST/3.0',
      'protocol_version': kProtocolVersion,
      'min_protocol_version': kMinProtocolVersion,
      'min_compatible_client': '0.120.0',
      'local_ip': _localIpCache,
      'port': boundPort,
      'tls_enabled': _tlsActive,
      'security_profile': config['security_profile'] ?? 'balanced',
      'uptime_sec': uptimeSec,
      'view_only_mode': config['view_only_mode'] == true,
      'require_hitl_approval': config['require_hitl_approval'] != false,
      'clipboard_sync_allowed': config['clipboard_sync_allowed'] != false,
      'active_monitor': _activeMonitorIndex,
      'monitors_count': _cachedMonitorCount,
      'is_locked': false,
      'workstation_locked': false,
      'is_paused': config['paused'] == true,
      'connected_clients_count': _authenticatedCount,
      'capabilities': getAdvertisedCapabilities(),
      'update_state': selfUpdater.getUpdateStatus(),
      'stream_caps': <String, dynamic>{
        'cap_v': 2,
        'codecs': codecs,
        'dirty_rects': true,
        'chroma_modes': kValidChromaModes,
        'max_fps': kMaxStreamFps,
        'max_width': 5120,
        'max_height': 2160,
        'capture_backend': nativeApi.backendLabel,
        'hw_encoder': _hwEncoderName,
        'active_codec': FrameCodec.nameOf(_activeCodecId),
        'workstation_locked': false,
      },
      'status': config['paused'] == true ? 'paused' : 'ready',
    };
    final List<int> payload = utf8.encode(jsonEncode(telemetry));
    for (final ClientSession s in targets) {
      unawaited(s.sendPacket(BinaryOpcode.telemetry, payload).catchError((_) => 0));
    }
  }

  // ===========================================================================
  // HELPERS, POLICIES & LIFECYCLE
  // ===========================================================================

  List<String> getAdvertisedCapabilities() {
    return <String>[
      'frame_ack',
      'frame_ack_v2',
      'frame_envelope',
      'dirty_rects',
      'snapshot',
      'cursor_overlay',
      'udp_discovery',
      'x25519_aead',
      'op_hello',
      'op_update_trigger',
      'manifest_relay',
      'self_update_ab',
      if (_h264Available) 'h264',
      if (_hevcAvailable) 'hevc',
    ];
  }

  List<String> _getValidSecrets() {
    final List<String> out = <String>[];
    final String envSec = (Platform.environment['AI_AGENT_SECRET'] ??
            Platform.environment['CST_AGENT_SECRET'] ??
            '')
        .trim();
    if (envSec.isNotEmpty) out.add(envSec);
    final String cfgTok = (config['pairing_token'] ?? '').toString().trim();
    if (cfgTok.isNotEmpty && !out.contains(cfgTok)) out.add(cfgTok);
    return out;
  }

  bool _isValidPairingPin(String candidate) {
    final String pin = (config['pairing_pin'] ?? '').toString().trim();
    if (pin.isEmpty || candidate.isEmpty) return false;
    final int issuedAt = (config['pin_issued_at'] is int)
        ? config['pin_issued_at'] as int
        : 0;
    final int ttl = (config['pin_ttl_seconds'] is int)
        ? (config['pin_ttl_seconds'] as int).clamp(60, 86400)
        : 900;
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (issuedAt > 0 && (nowSec - issuedAt) > ttl) return false;
    return constantTimeEquals(utf8.encode(candidate), utf8.encode(pin));
  }

  bool _isPinLockedOut(String ip, int nowMs) {
    final ({int count, int lockedUntilMs})? rec = _pinFailuresByIp[ip];
    if (rec == null) return false;
    if (nowMs >= rec.lockedUntilMs) {
      if (rec.lockedUntilMs > 0) _pinFailuresByIp.remove(ip);
      return false;
    }
    return true;
  }

  void _recordPinFailure(String ip, int nowMs) {
    if (_pinFailuresByIp.length >= kMaxRateLimitIps) {
      _pinFailuresByIp.removeWhere((String _, ({int count, int lockedUntilMs}) r) =>
          r.lockedUntilMs > 0 && nowMs >= r.lockedUntilMs);
      while (_pinFailuresByIp.length >= kMaxRateLimitIps) {
        _pinFailuresByIp.remove(_pinFailuresByIp.keys.first);
      }
    }
    final ({int count, int lockedUntilMs})? prev = _pinFailuresByIp[ip];
    final int baseCount =
        (prev != null && (prev.lockedUntilMs == 0 || nowMs < prev.lockedUntilMs))
            ? prev.count
            : 0;
    final int nextCount = baseCount + 1;
    final int lockUntil = nextCount >= 5 ? nowMs + 5 * 60 * 1000 : 0;
    _pinFailuresByIp[ip] = (count: nextCount, lockedUntilMs: lockUntil);
  }

  void _recordAuthFailure(String ip, String clientId) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_failedAuthByIp.length >= kMaxRateLimitIps) {
      _failedAuthByIp.removeWhere(
        (String _, List<int> list) =>
            list.every((int t) => nowMs - t >= 60000),
      );
      while (_failedAuthByIp.length >= kMaxRateLimitIps) {
        _failedAuthByIp.remove(_failedAuthByIp.keys.first);
      }
    }
    final List<int> list = (_failedAuthByIp[ip] ?? <int>[])
        .where((int t) => nowMs - t < 60000)
        .toList()
      ..add(nowMs);
    _failedAuthByIp[ip] = list;
    addLog('ALERT', 'Failed authentication attempt from $clientId');

    if (list.length >= 3 && config['auto_ban_intrusion'] != false) {
      addLog('ALERT', 'AUTO-BAN TRIGGERED for $ip after 3+ failed auth attempts.');
      unawaited(configManager.update((Map<String, dynamic> cur) {
        final List<dynamic> bl = List<dynamic>.from(
            cur['blacklisted_devices'] is List ? cur['blacklisted_devices'] as List : const <dynamic>[]);
        final bool exists = bl.any((Object? x) =>
            (x is String && x.trim() == ip) ||
            (x is Map && x['ip']?.toString().trim() == ip));
        if (exists) return null;
        bl.add(ip);
        return <String, dynamic>{'blacklisted_devices': bl};
      }));
    }
  }

  void _registerAuthenticatedClient(ClientSession session, String label) {
    session.authenticated = true;
    session.deviceLabel = label;
  }

  bool _isClientInputAllowed(ClientSession session) {
    if (configManager.viewOnlyMode) return false;
    final Set<String> blockedIds = configManager.inputBlockedSet;
    if (blockedIds.contains(session.id) || blockedIds.contains(session.remoteIp)) {
      return false;
    }
    final Object? paired = config['paired_clients'];
    if (paired is List) {
      for (final Object? c in paired) {
        if (c is Map) {
          final String cid = (c['id'] ?? '').toString();
          final String cip = (c['ip'] ?? '').toString();
          if (cid == session.id || cip == session.remoteIp) {
            if (c['inputAllowed'] == false) return false;
          }
        }
      }
    }
    return true;
  }

  Future<void> forceDisconnectClient(String clientIdOrIp) async {
    final List<ClientSession> matches = _sessions.values
        .where((ClientSession s) =>
            s.id == clientIdOrIp ||
            s.remoteIp == clientIdOrIp ||
            '${s.remoteIp}:*' == clientIdOrIp)
        .toList();
    for (final ClientSession s in matches) {
      await s.close(1008, 'Disconnected by host operator');
    }
  }

  Future<void> killAllClients() async {
    hitlManager.cancelAll();
    fileWriter.abortAll();
    for (final ClientSession s in List<ClientSession>.from(_sessions.values)) {
      await s.close(1001, 'Panic kill triggered by host operator');
    }
  }

  /// Directly executes a local shell command through `CommandAstFirewall` + `NativeApi.execSandboxed`
  /// (used by HTTP `/api/command/execute` and `/api/pc-control/execute` targeting localhost).
  Future<({bool ok, bool blocked, bool requiresHitl, String riskLevel, int exitCode, String output, int durationMs, String? reason})>
      executeLocalCommand(String command, {bool preConfirmed = false}) async {
    final FirewallInspectionResult fw =
        CommandAstFirewall.inspectAndSanitize(command);
    if (!fw.isAllowed || fw.riskLevel == CommandRiskLevel.blocked) {
      return (
        ok: false,
        blocked: true,
        requiresHitl: false,
        riskLevel: 'CRITICAL',
        exitCode: -1,
        output: '',
        durationMs: 0,
        reason: fw.reason,
      );
    }
    if (fw.riskLevel == CommandRiskLevel.requiresBiometric && !preConfirmed) {
      return (
        ok: false,
        blocked: false,
        requiresHitl: true,
        riskLevel: 'HIGH',
        exitCode: -1,
        output: '',
        durationMs: 0,
        reason: fw.reason,
      );
    }

    final Stopwatch sw = Stopwatch()..start();
    final ExecResult res = await nativeApi.execSandboxed(ExecOptions(
      commandLine: fw.normalizedCommand,
      timeoutMs: 15000,
      memoryLimitBytes: 256 * 1024 * 1024,
    ));
    sw.stop();
    _commandsExecuted++;
    final List<String> parts = <String>[
      if (res.stdout.isNotEmpty) res.stdout,
      if (res.stderr.isNotEmpty) res.stderr,
    ];
    return (
      ok: !res.timedOut && res.exitCode == 0,
      blocked: false,
      requiresHitl: false,
      riskLevel: fw.riskLevel.wireName,
      exitCode: res.exitCode,
      output: parts.join('\n'),
      durationMs: sw.elapsedMilliseconds,
      reason: null,
    );
  }

  /// Directly executes a local mouse/keyboard/media PC control action.
  void executeLocalInput(Map<String, dynamic> actionPayload) {
    final String type = (actionPayload['type'] ?? '').toString().toLowerCase();
    (int, int)? resolveLocalXy() {
      if (actionPayload['nx'] is num && actionPayload['ny'] is num) {
        return _mapNormalizedXy(
          actionPayload['nx'] as num,
          actionPayload['ny'] as num,
        );
      }
      if (actionPayload['x'] is num && actionPayload['y'] is num) {
        return (
          (actionPayload['x'] as num).round(),
          (actionPayload['y'] as num).round(),
        );
      }
      return null;
    }

    switch (type) {
      case 'mouse_move':
        final (int, int) pt = resolveLocalXy() ?? (0, 0);
        nativeApi.sendMouse(MouseInput(
          action: MouseAction.moveAbs,
          x: pt.$1,
          y: pt.$2,
        ));
      case 'mouse_click':
      case 'mouse_double_click':
        final (int, int)? pt = resolveLocalXy();
        final int x = pt?.$1 ?? MouseInput.kMouseNoCoord;
        final int y = pt?.$2 ?? MouseInput.kMouseNoCoord;
        if (pt != null) {
          nativeApi.sendMouse(
              MouseInput(action: MouseAction.moveAbs, x: x, y: y));
        }
        nativeApi.sendMouse(MouseInput(
          action: type == 'mouse_double_click'
              ? MouseAction.dblclick
              : MouseAction.click,
          button: _mouseButtonCode(
              (actionPayload['button'] ?? 'left').toString()),
          x: x,
          y: y,
        ));
      case 'mouse_down':
        final (int, int)? pt = resolveLocalXy();
        if (pt != null) {
          nativeApi.sendMouse(
              MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
        }
        nativeApi.sendMouse(MouseInput(
          action: MouseAction.down,
          button: _mouseButtonCode(
              (actionPayload['button'] ?? 'left').toString()),
          x: pt?.$1 ?? MouseInput.kMouseNoCoord,
          y: pt?.$2 ?? MouseInput.kMouseNoCoord,
        ));
      case 'mouse_up':
        final (int, int)? pt = resolveLocalXy();
        if (pt != null) {
          nativeApi.sendMouse(
              MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
        }
        nativeApi.sendMouse(MouseInput(
          action: MouseAction.up,
          button: _mouseButtonCode(
              (actionPayload['button'] ?? 'left').toString()),
          x: pt?.$1 ?? MouseInput.kMouseNoCoord,
          y: pt?.$2 ?? MouseInput.kMouseNoCoord,
        ));
      case 'mouse_scroll':
        final (int, int)? pt = resolveLocalXy();
        if (pt != null) {
          nativeApi.sendMouse(
              MouseInput(action: MouseAction.moveAbs, x: pt.$1, y: pt.$2));
        }
        final int dy =
            actionPayload['dy'] is num ? (actionPayload['dy'] as num).round() : 0;
        nativeApi.sendMouse(
            MouseInput(action: MouseAction.wheel, wheelDelta: dy));
      case 'keyboard_type':
      case 'type_text':
        final String text = (actionPayload['text'] ?? '').toString();
        if (text.isNotEmpty) {
          nativeApi.sendKey(KeyInput(action: KeyAction.unicode, text: text));
        }
        if (actionPayload['pressEnter'] == true ||
            actionPayload['press_enter'] == true) {
          nativeApi.sendKey(const KeyInput(action: KeyAction.press, vk: 0x0D));
        }
      case 'keyboard_hotkey':
      case 'key_combo':
        final List<String> keys = actionPayload['keys'] is List
            ? (actionPayload['keys'] as List)
                .map((Object? e) => e.toString())
                .toList()
            : const <String>[];
        if (keys.isNotEmpty && !isBlockedHotkeyCombo(keys)) {
          final List<({int vk, bool extended})> mapped = keys
              .map(lookupVirtualKey)
              .whereType<({int vk, bool extended})>()
              .toList();
          for (final ({int vk, bool extended}) m in mapped) {
            nativeApi.sendKey(KeyInput(
              action: KeyAction.down,
              vk: m.vk,
              extended: m.extended,
            ));
          }
          for (final ({int vk, bool extended}) m in mapped.reversed) {
            nativeApi.sendKey(KeyInput(
              action: KeyAction.up,
              vk: m.vk,
              extended: m.extended,
            ));
          }
        }
      case 'media_control':
        final String cmd =
            (actionPayload['command'] ?? 'play_pause').toString().toLowerCase();
        _executeMediaAction(cmd, 1);
      case 'lock_pc':
      case 'lock':
        _executeMediaAction('lock_pc', 1);
    }
  }

  Uint8List _randomBytes(int count) {
    final Uint8List out = Uint8List(count);
    for (int i = 0; i < count; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _telemetryTimer?.cancel();
    _telemetryTimer = null;
    _streamTimer?.cancel();
    _streamTimer = null;
    _clipboardPollTimer?.cancel();
    _clipboardPollTimer = null;

    if (_configListener != null) {
      configManager.removeListener(_configListener!);
      _configListener = null;
    }
    _llmHttpClient?.close();
    _llmHttpClient = null;
    _trayStarted = false;

    if (nativeApi.isAvailable) {
      try {
        nativeApi.clipboardWatchStop();
      } catch (_) {}
      try {
        nativeApi.trayStop();
      } catch (_) {}
    }

    _captureSession?.destroy();
    _captureSession = null;

    await _discovery?.stop();
    _discovery = null;

    await killAllClients();
    await _server?.close(force: true);
    _server = null;
  }
}
