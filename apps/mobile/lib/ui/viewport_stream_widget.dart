import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../protocol/binary_protocol.dart';
import '../security/network_validators.dart';
import '../services/app_preferences.dart';
import '../services/host_connection_client.dart';
import '../services/thermal_governor.dart';
import '../services/zero_gc_video_pipeline.dart';
import '../theme/fluid_theme.dart';
import 'connection_diagnostics_sheet.dart';
import 'remote_keyboard_bar.dart';
import 'touch_coordinate_mapper.dart';
import 'touch_feedback_overlay.dart';
import 'viewport/stream_settings_popover.dart';
import 'viewport/viewport_controller_dock.dart';

export 'viewport/viewport_protocol_compat.dart';

enum _StreamInputMode { touch, drag, trackpad }

enum _TwoFingerMode { undecided, scroll, zoomPan }

// =====================================================================
// DYNAMIC VIEWPORT STREAM WIDGET WITH DIRECT TOUCHSCREEN & FULLSCREEN HUD
// =====================================================================
class ViewportStreamWidget extends StatefulWidget {
  final String hostIp;
  final String hostName;
  final int wsPort;
  final bool isInline;
  final VoidCallback? onToggleFullscreen;
  final String sharedSecret;
  final bool useTls;
  final String? certFingerprint;
  final int targetFps;
  final bool keepScreenAwake;
  final void Function(Map<String, dynamic> telemetry)? onTelemetry;

  // Alpha touchscreen, quality, and fullscreen HUD controls
  final RemoteInputMode initialInputMode;
  final bool touchVisualFeedback;
  final bool hapticsEnabled;
  final String qualityPreset;
  final double trackpadSensitivity;
  final bool instantTapMode;
  final int longPressDelayMs;
  final double scrollSensitivity;
  final bool naturalScroll;
  final bool pinchZoomEnabled;
  final bool collapsibleHud;
  final UiHandedness handedness;
  final VoidCallback? onExitFullscreen;
  final VoidCallback? onCycleOrientation;
  final String? orientationLabel;
  final IconData? orientationIcon;
  final ValueChanged<String>? onQualityPresetChanged;
  final ValueChanged<int>? onTargetFpsChanged;
  final void Function(Uint8List? frameBytes)? onAskAiAboutScreen;

  const ViewportStreamWidget({
    super.key,
    required this.hostIp,
    required this.hostName,
    this.wsPort = 8765,
    this.isInline = true,
    this.onToggleFullscreen,
    this.sharedSecret = '',
    this.useTls = false,
    this.certFingerprint,
    this.targetFps = 60,
    this.keepScreenAwake = true,
    this.onTelemetry,
    this.initialInputMode = RemoteInputMode.touchscreen,
    this.touchVisualFeedback = true,
    this.hapticsEnabled = true,
    this.qualityPreset = 'auto',
    this.trackpadSensitivity = 1.6,
    this.instantTapMode = true,
    this.longPressDelayMs = 460,
    this.scrollSensitivity = 1.6,
    this.naturalScroll = false,
    this.pinchZoomEnabled = true,
    this.collapsibleHud = false,
    this.handedness = UiHandedness.right,
    this.onExitFullscreen,
    this.onCycleOrientation,
    this.orientationLabel,
    this.orientationIcon,
    this.onQualityPresetChanged,
    this.onTargetFpsChanged,
    this.onAskAiAboutScreen,
  });

  /// Computes even, monitor-aspect-accurate negotiated stream dimensions.
  ///
  /// Never crushes portrait container height by a landscape preset cap or
  /// squeezes 20:9 landscape viewports below native 16:9 targets.
  static ({int width, int height, int maxW, int maxH})
      computeNegotiatedViewport({
    required int rawPhysicalWidth,
    required int rawPhysicalHeight,
    required String qualityPreset,
    Size? monitorSize,
    bool autoSteppedDown = false,
    double zoomScale = 1.0,
  }) {
    final bool hasKnownMonitor = monitorSize != null &&
        monitorSize.width > 0 &&
        monitorSize.height > 0;
    final double monW = hasKnownMonitor ? monitorSize.width : 1920.0;
    final double monH = hasKnownMonitor ? monitorSize.height : 1080.0;
    final bool monLandscape = monW >= monH;

    final (int maxLong, int maxShort) = switch (qualityPreset) {
      'low' => (960, 540),
      'balanced' => (1280, 720),
      'crisp' => (2560, 1440),
      'ultra' => (3840, 2160),
      _ => autoSteppedDown ? (1280, 720) : (1920, 1080),
    };

    final int capW = monLandscape ? maxLong : maxShort;
    final int capH = monLandscape ? maxShort : maxLong;

    double targetW = capW.toDouble();
    double targetH = capH.toDouble();

    final bool isExplicitHighRes =
        qualityPreset == 'crisp' || qualityPreset == 'ultra';
    if (!isExplicitHighRes && rawPhysicalWidth > 0 && rawPhysicalHeight > 0) {
      final FittedSizes fitted = applyBoxFit(
        BoxFit.contain,
        Size(monW, monH),
        Size(rawPhysicalWidth.toDouble(), rawPhysicalHeight.toDouble()),
      );
      final double zoomBoost =
          zoomScale > 1.5 ? zoomScale.clamp(1.0, 4.0) : 1.0;
      targetW = min(targetW, fitted.destination.width * zoomBoost);
      targetH = min(targetH, fitted.destination.height * zoomBoost);
    }

    if (hasKnownMonitor) {
      targetW = min(targetW, monW);
      targetH = min(targetH, monH);
    }

    final FittedSizes aspectFitted = applyBoxFit(
      BoxFit.contain,
      Size(monW, monH),
      Size(max(160.0, targetW), max(90.0, targetH)),
    );

    int outW = (aspectFitted.destination.width.round() & ~1).clamp(160, capW);
    int outH = (aspectFitted.destination.height.round() & ~1).clamp(90, capH);
    if (outW < 160) outW = 160;
    if (outH < 90) outH = 90;
    return (width: outW, height: outH, maxW: capW, maxH: capH);
  }

  @override
  State<ViewportStreamWidget> createState() => _ViewportStreamWidgetState();
}

class _ViewportStreamWidgetState extends State<ViewportStreamWidget>
    with WidgetsBindingObserver {
  static const double _tapSlopPx = 11.0;
  static const Duration _doubleTapWindow = Duration(milliseconds: 220);
  static const Duration _singleTapCommitDelay = Duration(milliseconds: 175);
  static const Duration _longPressRingDelay = Duration(milliseconds: 110);
  static const Duration _inputCoalesceInterval = Duration(milliseconds: 8);
  static const Duration _hudAutoHideDelay = Duration(seconds: 6);

  bool _holdsWakelock = false;
  bool _holdsHighRefresh = false;
  HostConnectionClient? _client;
  HostConnectionClient? _retainedClient;
  StreamSubscription<DecryptedVideoFrame>? _frameSub;
  StreamSubscription<Map<String, dynamic>>? _telemetrySub;
  StreamSubscription<HostConnectionSnapshot>? _stateSub;
  StreamSubscription<Map<String, dynamic>>? _hitlSub;
  StreamSubscription<String>? _clipSub;
  StreamSubscription<List<Map<String, dynamic>>>? _displaySub;

  final StreamController<DecryptedVideoFrame> _frameController =
      StreamController<DecryptedVideoFrame>.broadcast(sync: true);
  final TouchFeedbackController _feedbackController = TouchFeedbackController();
  final HardwareH264Decoder _hwDecoder = HardwareH264Decoder();
  final ValueNotifier<int?> _activeTextureIdNotifier = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _highZoomNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isStalledNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<StreamDiagnosticsMetrics> _diagnosticsNotifier =
      ValueNotifier<StreamDiagnosticsMetrics>(const StreamDiagnosticsMetrics());
  final ListQueue<DecryptedVideoFrame> _h264Queue =
      ListQueue<DecryptedVideoFrame>();
  final ListQueue<double> _jitterSamplesMs = ListQueue<double>();
  bool _hwH264Supported = false;
  bool _hwHevcSupported = false;
  bool _hevcDisabled = false;
  bool _h264Disabled = false;
  bool _hwH264Failed = false;
  String _preferredCodec = 'auto';
  int _hwH264FailureCount = 0;
  DateTime? _hwH264NextRetryAt;
  bool _isPumpingH264 = false;
  bool _h264HasKeyframe = false;
  bool _h264RenderedAtLeastOnce = false;
  int _h264FramesFedWithoutRender = 0;
  int _h264FirstFedAtUs = 0;
  DateTime _lastNeedKeyframeAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _awaitingFirstFrameSince;
  Timer? _initialFrameTickTimer;
  Timer? _initialFrameFallbackTimer;
  int _lastArrivalUs = 0;
  double _emaDecodeMs = 0.0;
  double _emaDecryptMs = 0.0;
  int _totalDroppedFrames = 0;
  String _activeCodecName = 'JPEG';
  bool _autoSteppedDown = false;
  int _highRttStreak = 0;
  int _lowRttStreak = 0;
  int? _lastRttChecked;
  DateTime _lastVideoFrameAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastHostTelemetryAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _hostStreamPaused = false;
  DateTime _lastStallResyncAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastStallReconnectAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _isRefreshingMonitors = false;
  bool _miniStatsPinned = false;
  bool _keyboardPeekEnabled = true;
  bool _lastWasActiveOwner = true;
  bool _isRouteVisible = true;
  final ValueNotifier<String?> _toastNotifier = ValueNotifier<String?>(null);
  Timer? _toastTimer;
  double _lastDpr = 0.0;

  HostConnectionSnapshot _connectionSnapshot = const HostConnectionSnapshot();
  bool _isConnected = false;
  bool _isAuthenticated = false;
  bool _isConnecting = true;
  bool _hasReceivedFrame = false;
  String? _errorMessage;
  String? _errorHint;
  List<Map<String, dynamic>> _monitors = const [];
  int _activeMonitorIdx = 1;

  // Viewport Resolution, Decoded Frame Size & Quality Tracking
  Size _lastContainerSize = Size.zero;
  Size? _decodedFrameSize;
  int _lastRawPhysicalWidth = 0;
  int _lastRawPhysicalHeight = 0;
  int _lastPhysicalWidth = 0;
  int _lastPhysicalHeight = 0;
  int _lastCapMaxWidth = 1440;
  int _lastCapMaxHeight = 810;
  int _lastSentPhysicalWidth = 0;
  int _lastSentPhysicalHeight = 0;
  int _lastSentCapMaxWidth = 0;
  int _lastSentCapMaxHeight = 0;
  int _lastSentQuality = 75;
  int _lastSentFps = 30;
  bool _resizeScheduled = false;
  bool _zoomClampScheduled = false;

  // Input Mode, Fit Mode, Quality Preset, Target FPS, Zoom/Pan, Keyboard & Collapsible HUD
  late _StreamInputMode _inputMode;
  late String _qualityPreset;
  late int _targetFps;
  BoxFit _videoFit = BoxFit.contain;
  final ValueNotifier<Matrix4> _zoomTransformNotifier =
      ValueNotifier<Matrix4>(Matrix4.identity());
  final ValueNotifier<Offset?> _restorePillOffsetNotifier =
      ValueNotifier<Offset?>(null);
  bool _showKeyboardBar = false;
  bool _hudVisible = true;
  bool _hostViewOnly = false;

  Matrix4 get _zoomTransform => _zoomTransformNotifier.value;
  set _zoomTransform(Matrix4 next) => _zoomTransformNotifier.value = next;

  // Multi-touch Pointer State Machine (0ms latency direct touchscreen + trackpad)
  final Map<int, Offset> _activePointers = <int, Offset>{};
  int? _primaryPointerId;
  Offset? _primaryDownPos;
  Offset? _primaryLastPos;
  bool _primaryMovedBeyondSlop = false;
  bool _longPressFired = false;
  bool _isPotentialDoubleTap = false;
  bool _mouseButtonHeld = false;
  Offset _lastNormalizedPos = const Offset(0.5, 0.5);
  bool _suppressOneFingerUntilAllUp = false;

  // 3-finger quick tap to reveal/hide HUD & 3-finger swipe desktop shortcuts
  DateTime? _threeFingerStartAt;
  final Map<int, Offset> _threeFingerStartPos = <int, Offset>{};
  Offset _threeFingerStartMid = Offset.zero;
  bool _threeFingerMoved = false;
  bool _threeFingerSwipeFired = false;

  // Single/Double tap disambiguation
  DateTime? _lastTapUpAt;
  Offset? _lastTapUpPos;
  Timer? _pendingSingleTapTimer;
  Timer? _longPressTimer;
  Timer? _longPressVisualTimer;
  Timer? _hudAutoHideTimer;

  // Two-finger pinch-zoom / pan / 2D scroll / 2-finger tap
  DateTime? _twoFingerStartAt;
  double _twoFingerStartDist = 0.0;
  Offset _twoFingerStartMid = Offset.zero;
  Offset _twoFingerPrevMid = Offset.zero;
  double _twoFingerStartScale = 1.0;
  double _twoFingerMaxMidMove = 0.0;
  _TwoFingerMode _twoFingerMode = _TwoFingerMode.undecided;

  // Leading-edge 8ms Coalesced Binary Input Buffers
  Offset? _pendingAbsMove;
  double _accumRelDx = 0.0;
  double _accumRelDy = 0.0;
  double _accumScrollDx = 0.0;
  double _accumScrollDy = 0.0;
  DateTime _lastInputFlushAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _inputFlushTimer;

  // Isolated HUD Metrics (never trigger parent video canvas rebuilds)
  int _fpsCount = 0;
  final ValueNotifier<int> _fpsNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int?> _latencyNotifier = ValueNotifier<int?>(null);
  final Stopwatch _fpsGateClock = Stopwatch()..start();
  int _lastUiFrameUs = 0;
  Timer? _fpsTimer;
  Timer? _frameRecoveryTimer;

  void _syncWakelock(bool shouldHold) {
    if (shouldHold == _holdsWakelock) return;
    _holdsWakelock = shouldHold;
    if (shouldHold) {
      unawaited(NativeDisplayBridge.acquireScreenAwake());
    } else {
      unawaited(NativeDisplayBridge.releaseScreenAwake());
    }
  }

  void _syncHighRefreshRate(bool active) {
    if (active == _holdsHighRefresh) return;
    _holdsHighRefresh = active;
    if (active) {
      unawaited(NativeDisplayBridge.acquireHighRefreshRate());
    } else {
      unawaited(NativeDisplayBridge.releaseHighRefreshRate());
    }
  }

  _StreamInputMode _modeFromPref(RemoteInputMode pref) =>
      pref == RemoteInputMode.trackpad
          ? _StreamInputMode.trackpad
          : _StreamInputMode.touch;

  String _normalizePreset(String raw) {
    final normalized = raw.trim().toLowerCase();
    return kValidStreamQualityPresets.contains(normalized) ? normalized : 'auto';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inputMode = _modeFromPref(widget.initialInputMode);
    _qualityPreset = _normalizePreset(widget.qualityPreset);
    _targetFps = widget.targetFps > 0 ? widget.targetFps : 60;
    _syncWakelock(widget.keepScreenAwake);
    _syncHighRefreshRate(true);
    ThermalGovernor.instance.ensureStarted();
    ThermalGovernor.instance.addListener(_onThermalConfigChanged);
    _zoomTransformNotifier.addListener(_onZoomTransformChanged);
    _hwDecoder.onFirstFrameRendered = _onNativeFirstFrameRendered;
    unawaited(_probeHardwareH264());
    _connect(notify: false);

    _fpsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final int fps = _fpsCount;
      _fpsCount = 0;
      _fpsNotifier.value = fps;
      _updateDiagnosticsMetrics(fps);
      _checkMidStreamStall();
    });
  }

  Future<void> _probeHardwareH264() async {
    final results = await Future.wait<bool>([
      HardwareH264Decoder.isSupported(),
      HardwareH264Decoder.isHevcSupported(),
    ]);
    if (!mounted) return;
    final bool h264Ok = results[0];
    final bool hevcOk = results[1];
    if (h264Ok != _hwH264Supported || hevcOk != _hwHevcSupported) {
      _hwH264Supported = h264Ok;
      _hwHevcSupported = hevcOk;
      _syncFusedDecoderBinding();
      _negotiateViewportIfReady();
    }
  }

  void _showHudToast(String message, {Duration duration = const Duration(milliseconds: 1800)}) {
    if (!mounted) return;
    _toastTimer?.cancel();
    _toastNotifier.value = message;
    _toastTimer = Timer(duration, () {
      if (mounted && _toastNotifier.value == message) {
        _toastNotifier.value = null;
      }
    });
  }

  void _syncFusedDecoderBinding() {
    final client = _client;
    if (client == null || !client.isActiveLiveStreamOwner(this)) return;
    final bool hevcActive = _hwHevcSupported &&
        !_hevcDisabled &&
        (_preferredCodec == 'auto' || _preferredCodec == 'hevc');
    final bool h264Active = _hwH264Supported &&
        !_h264Disabled &&
        (_preferredCodec == 'auto' || _preferredCodec == 'h264');
    final bool enableFused =
        _preferredCodec != 'jpeg' && (hevcActive || h264Active) && !_hwH264Failed;
    if (enableFused) {
      _hwDecoder.markFusedActive(active: true);
    }
    client.setFusedDecoderId(enableFused ? _hwDecoder.decoderId : null);
    client.setInterFrameQueueMode(enableFused || _preferredCodec != 'jpeg');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool visible = TickerMode.valuesOf(context).enabled;
    if (visible == _isRouteVisible) return;
    _isRouteVisible = visible;
    final client = _client;
    if (widget.isInline && client != null && !client.isDisposed) {
      if (!visible) {
        client.releaseLiveStreamOwner(this);
      } else {
        client.claimLiveStreamOwner(this, isFullscreen: false);
        if (client.isActiveLiveStreamOwner(this)) {
          _syncFusedDecoderBinding();
          _negotiateViewportIfReady();
          if (client.isVaultEstablished) {
            client.requestKeyframe();
          }
        }
      }
    }
  }

  void _onLiveStreamOwnerChanged() {
    if (!mounted) return;
    final client = _client;
    if (client == null) return;
    final bool isNowOwner = client.isActiveLiveStreamOwner(this);
    if (isNowOwner && !_lastWasActiveOwner) {
      // Fullscreen popped: cleanly re-bind inline decoder & re-sync stream.
      _lastVideoFrameAt = DateTime.now();
      if (_isStalledNotifier.value) {
        _isStalledNotifier.value = false;
      }
      _syncFusedDecoderBinding();
      _negotiateViewportIfReady();
      if (client.isVaultEstablished) {
        client.requestKeyframe();
      }
    } else if (!isNowOwner && _lastWasActiveOwner) {
      _activeTextureIdNotifier.value = null;
      _h264Queue.clear();
      unawaited(_hwDecoder.release());
    }
    _lastWasActiveOwner = isNowOwner;
  }

  void _onZoomTransformChanged() {
    if (!mounted) return;
    final double scale = TouchCoordinateMapper.extractScale(_zoomTransform);
    final bool nowHighZoom = scale > 1.5;
    if (_highZoomNotifier.value != nowHighZoom) {
      _highZoomNotifier.value = nowHighZoom;
      _negotiateViewportIfReady();
    }
  }

  double _computeP95JitterMs() {
    if (_jitterSamplesMs.isEmpty) return 0.0;
    final sorted = _jitterSamplesMs.toList()..sort();
    final int idx = ((sorted.length - 1) * 0.95).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  void _updateDiagnosticsMetrics(int presentedFps) {
    final int kbPerSec = _client?.frameKbPerSecNotifier.value ?? 0;
    final double bitrateMbps = (kbPerSec * 8.0) / 1000.0;
    _diagnosticsNotifier.value = StreamDiagnosticsMetrics(
      presentedFps: presentedFps,
      droppedFrames: _totalDroppedFrames,
      decodeMs: _emaDecodeMs,
      decryptMs: _emaDecryptMs,
      p95JitterMs: _computeP95JitterMs(),
      bitrateMbps: bitrateMbps,
      codecName: _activeCodecName,
      negotiatedSize: (_lastPhysicalWidth > 0 && _lastPhysicalHeight > 0)
          ? Size(_lastPhysicalWidth.toDouble(), _lastPhysicalHeight.toDouble())
          : null,
      decodedSize: _decodedFrameSize,
    );
  }

  void _onNativeFirstFrameRendered(int textureId, int width, int height) {
    if (!mounted) return;
    _frameRecoveryTimer?.cancel();
    _initialFrameFallbackTimer?.cancel();
    _initialFrameTickTimer?.cancel();
    _awaitingFirstFrameSince = null;
    _lastVideoFrameAt = DateTime.now();
    if (_isStalledNotifier.value) {
      _isStalledNotifier.value = false;
    }
    _h264RenderedAtLeastOnce = true;
    _h264FramesFedWithoutRender = 0;
    _h264FirstFedAtUs = 0;
    _hwH264FailureCount = 0;
    _hwH264NextRetryAt = null;
    if (_activeTextureIdNotifier.value != textureId) {
      _activeTextureIdNotifier.value = textureId;
    }
    final Size? nextSize =
        (width > 0 && height > 0) ? Size(width.toDouble(), height.toDouble()) : null;
    final bool sizeChanged = nextSize != null && _decodedFrameSize != nextSize;
    if (sizeChanged || !_isConnected || _isConnecting || !_hasReceivedFrame) {
      setState(() {
        if (nextSize != null) _decodedFrameSize = nextSize;
        _hasReceivedFrame = true;
        _isConnected = true;
        _isConnecting = false;
      });
      _armHudAutoHide();
    }
  }

  void _checkMidStreamStall() {
    final client = _client;
    if (client == null || !_isAuthenticated || !_hasReceivedFrame) return;
    if (!client.isVaultEstablished) return;
    if (!client.isActiveLiveStreamOwner(this)) return;
    if (_lastVideoFrameAt.millisecondsSinceEpoch == 0) return;
    if (_hostStreamPaused) {
      if (_isStalledNotifier.value) {
        _isStalledNotifier.value = false;
      }
      return;
    }
    final DateTime now = DateTime.now();
    // If host telemetry heartbeats are arriving recently, the WS link is live
    // and the desktop is simply static — avoid false stall banners/reconnect loops.
    final int telemetryAgeMs = now.difference(_lastHostTelemetryAt).inMilliseconds;
    if (_lastHostTelemetryAt.millisecondsSinceEpoch > 0 && telemetryAgeMs < 4500) {
      if (_isStalledNotifier.value) {
        _isStalledNotifier.value = false;
      }
      return;
    }
    final int stallMs = now.difference(_lastVideoFrameAt).inMilliseconds;
    if (stallMs < 2500) {
      if (_isStalledNotifier.value) {
        _isStalledNotifier.value = false;
      }
      return;
    }
    if (!_isStalledNotifier.value) {
      _isStalledNotifier.value = true;
    }
    if (stallMs >= 6000) {
      if (now.difference(_lastStallReconnectAt).inMilliseconds >= 6000) {
        _lastStallReconnectAt = now;
        unawaited(client.reconnectNow().catchError((_) {}));
      }
      return;
    }
    if (now.difference(_lastStallResyncAt).inMilliseconds >= 2000) {
      _lastStallResyncAt = now;
      client.requestKeyframe();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _client?.notifyAppResumed();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _releaseHeldMouseButton();
      _cancelPendingTouchTimers();
    }
  }

  @override
  void didUpdateWidget(covariant ViewportStreamWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.keepScreenAwake != widget.keepScreenAwake) {
      _syncWakelock(widget.keepScreenAwake);
    }
    if (oldWidget.initialInputMode != widget.initialInputMode) {
      _releaseHeldMouseButton();
      _inputMode = _modeFromPref(widget.initialInputMode);
    }
    if (oldWidget.qualityPreset != widget.qualityPreset) {
      final nextPreset = _normalizePreset(widget.qualityPreset);
      if (nextPreset != _qualityPreset) {
        _qualityPreset = nextPreset;
        _negotiateViewportIfReady();
      }
    }
    if (oldWidget.touchVisualFeedback != widget.touchVisualFeedback &&
        !widget.touchVisualFeedback) {
      _feedbackController.clearAll();
    }
    if (oldWidget.pinchZoomEnabled != widget.pinchZoomEnabled &&
        !widget.pinchZoomEnabled &&
        !_zoomTransform.isIdentity()) {
      _zoomTransform = Matrix4.identity();
    }
    if (oldWidget.hostIp != widget.hostIp ||
        oldWidget.wsPort != widget.wsPort ||
        oldWidget.sharedSecret.trim() != widget.sharedSecret.trim() ||
        oldWidget.useTls != widget.useTls ||
        oldWidget.certFingerprint != widget.certFingerprint) {
      _hasReceivedFrame = false;
      _decodedFrameSize = null;
      _monitors = const [];
      _activeMonitorIdx = 1;
      _hostViewOnly = false;
      _fpsCount = 0;
      _fpsNotifier.value = 0;
      _lastSentPhysicalWidth = 0;
      _lastSentPhysicalHeight = 0;
      _lastSentCapMaxWidth = 0;
      _lastSentCapMaxHeight = 0;
      _zoomTransform = Matrix4.identity();
      _connect(notify: false);
    } else if (oldWidget.targetFps != widget.targetFps) {
      _targetFps = widget.targetFps > 0 ? widget.targetFps : 60;
      _negotiateViewportIfReady();
    }
  }

  void _hapticLight() {
    if (!widget.hapticsEnabled) return;
    unawaited(HapticFeedback.selectionClick().catchError((_) {}));
  }

  void _hapticMedium() {
    if (!widget.hapticsEnabled) return;
    unawaited(HapticFeedback.mediumImpact().catchError((_) {}));
  }

  int _qualityForThermalAndPreset(ThermalConfig cfg) {
    final int thermalCap = (cfg.isSnapshotOnlyMode || cfg.targetFps <= 15)
        ? 55
        : (cfg.targetFps <= 30
            ? 78
            : (cfg.targetFps <= 45 ? 86 : 95));
    final int desired = switch (_qualityPreset) {
      'low' => 55,
      'balanced' => 74,
      'crisp' => 88,
      'ultra' => 92,
      _ => _autoSteppedDown ? 64 : 82,
    };
    return min(desired, thermalCap);
  }

  int _effectiveTargetFps(ThermalConfig cfg) {
    final int prefFps = _targetFps > 0 ? _targetFps : 60;
    final int govFps = cfg.targetFps > 0 ? cfg.targetFps : 120;
    return min(prefFps, govFps);
  }

  Duration get _effectiveLongPressDelay =>
      Duration(milliseconds: widget.longPressDelayMs.clamp(250, 700));

  Size? _activeMonitorSize() {
    for (final mon in _monitors) {
      final int idx = (mon['index'] as num?)?.toInt() ?? 0;
      if (idx == _activeMonitorIdx) {
        final double w = (mon['width'] as num?)?.toDouble() ?? 0.0;
        final double h = (mon['height'] as num?)?.toDouble() ?? 0.0;
        if (w > 0 && h > 0) return Size(w, h);
      }
    }
    if (_decodedFrameSize != null &&
        _decodedFrameSize!.width > 0 &&
        _decodedFrameSize!.height > 0) {
      return _decodedFrameSize;
    }
    return null;
  }

  void _updateAutoStepHysteresis(int? rtt, ThermalConfig cfg) {
    final bool thermalForcesDown =
        cfg.targetFps <= 30 || cfg.isSnapshotOnlyMode;
    if (thermalForcesDown) {
      _autoSteppedDown = true;
      _lowRttStreak = 0;
      return;
    }
    if (rtt == null || rtt == _lastRttChecked) return;
    _lastRttChecked = rtt;
    if (rtt > 80) {
      _highRttStreak++;
      _lowRttStreak = 0;
      if (_highRttStreak >= 3) {
        _autoSteppedDown = true;
      }
    } else if (rtt < 45) {
      _lowRttStreak++;
      _highRttStreak = 0;
      if (_autoSteppedDown && _lowRttStreak >= 5) {
        _autoSteppedDown = false;
      }
    } else {
      _highRttStreak = 0;
      _lowRttStreak = 0;
    }
  }

  ({int width, int height, int maxW, int maxH}) _computeNegotiatedViewport(
    int rawWidth,
    int rawHeight,
    ThermalConfig cfg,
  ) {
    final int? rtt = _latencyNotifier.value ?? _connectionSnapshot.latencyMs;
    _updateAutoStepHysteresis(rtt, cfg);
    return ViewportStreamWidget.computeNegotiatedViewport(
      rawPhysicalWidth: rawWidth,
      rawPhysicalHeight: rawHeight,
      qualityPreset: _qualityPreset,
      monitorSize: _activeMonitorSize(),
      autoSteppedDown: _autoSteppedDown,
      zoomScale: TouchCoordinateMapper.extractScale(_zoomTransform),
    );
  }

  void _negotiateViewportIfReady() {
    if (!mounted || !_isAuthenticated) return;
    if (_client != null && !_client!.isActiveLiveStreamOwner(this)) return;
    final int rawW =
        _lastRawPhysicalWidth > 0 ? _lastRawPhysicalWidth : _lastPhysicalWidth;
    final int rawH =
        _lastRawPhysicalHeight > 0 ? _lastRawPhysicalHeight : _lastPhysicalHeight;
    if (rawW <= 0 || rawH <= 0) return;

    final ThermalConfig cfg = ThermalGovernor.instance.currentConfig;
    final capped = _computeNegotiatedViewport(rawW, rawH, cfg);
    _lastPhysicalWidth = capped.width;
    _lastPhysicalHeight = capped.height;
    _lastCapMaxWidth = capped.maxW;
    _lastCapMaxHeight = capped.maxH;
    _sendViewportNegotiation(
      capped.width,
      capped.height,
      _qualityForThermalAndPreset(cfg),
      maxWidth: capped.maxW,
      maxHeight: capped.maxH,
    );
  }

  void _armFrameRecoveryTimer() {
    _frameRecoveryTimer?.cancel();
    _initialFrameFallbackTimer?.cancel();
    _initialFrameTickTimer?.cancel();
    if (_hasReceivedFrame) {
      _awaitingFirstFrameSince = null;
      return;
    }
    _awaitingFirstFrameSince ??= DateTime.now();
    _initialFrameTickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _hasReceivedFrame) {
        _initialFrameTickTimer?.cancel();
        return;
      }
      setState(() {});
    });
    _frameRecoveryTimer = Timer(const Duration(milliseconds: 2500), () {
      if (!mounted || _hasReceivedFrame) return;
      final client = _client;
      if (client != null && client.isVaultEstablished) {
        client.requestKeyframe();
      }
      setState(() {});
    });
    _initialFrameFallbackTimer = Timer(const Duration(milliseconds: 5000), () {
      if (!mounted || _hasReceivedFrame) return;
      final client = _client;
      if (client == null || !client.isVaultEstablished) return;
      final bool steppedDown = _stepDownHardwareCodec();
      if (steppedDown) {
        _showHudToast('No frames yet — stepping down to $_activeCodecName');
        _armFrameRecoveryTimer();
      }
    });
  }

  void _onThermalConfigChanged() {
    if (!mounted || !_isAuthenticated) return;
    final int rawW =
        _lastRawPhysicalWidth > 0 ? _lastRawPhysicalWidth : _lastPhysicalWidth;
    final int rawH =
        _lastRawPhysicalHeight > 0 ? _lastRawPhysicalHeight : _lastPhysicalHeight;
    if (rawW <= 0 || rawH <= 0) return;

    final ThermalConfig cfg = ThermalGovernor.instance.currentConfig;
    final capped = _computeNegotiatedViewport(rawW, rawH, cfg);
    _lastPhysicalWidth = capped.width;
    _lastPhysicalHeight = capped.height;
    _lastCapMaxWidth = capped.maxW;
    _lastCapMaxHeight = capped.maxH;

    final int targetQuality = _qualityForThermalAndPreset(cfg);
    final int targetFps = _effectiveTargetFps(cfg);
    if (targetQuality != _lastSentQuality ||
        targetFps != _lastSentFps ||
        (capped.width - _lastSentPhysicalWidth).abs() > 16 ||
        (capped.height - _lastSentPhysicalHeight).abs() > 16 ||
        capped.maxW != _lastSentCapMaxWidth ||
        capped.maxH != _lastSentCapMaxHeight) {
      _sendViewportNegotiation(
        capped.width,
        capped.height,
        targetQuality,
        maxWidth: capped.maxW,
        maxHeight: capped.maxH,
      );
    }
  }

  void _armHudAutoHide() {
    _hudAutoHideTimer?.cancel();
    if (!widget.collapsibleHud ||
        !_hudVisible ||
        !_hasReceivedFrame ||
        !_isConnected ||
        _showKeyboardBar) {
      return;
    }
    _hudAutoHideTimer = Timer(_hudAutoHideDelay, () {
      if (!mounted || !widget.collapsibleHud || _showKeyboardBar) return;
      if (_hudVisible && _isConnected && _hasReceivedFrame) {
        setState(() => _hudVisible = false);
      }
    });
  }

  void _setHudVisible(bool visible) {
    _hapticLight();
    setState(() => _hudVisible = visible);
    if (visible) {
      _armHudAutoHide();
    } else {
      _hudAutoHideTimer?.cancel();
      _showHudToast('HUD Hidden — tap pill or 3-finger tap');
    }
  }

  void _connect({bool notify = true}) {
    void applyState(VoidCallback fn) {
      if (notify && mounted) {
        setState(fn);
      } else {
        fn();
      }
    }

    _cleanupSocket();
    final secret = widget.sharedSecret.trim();
    if (!NetworkValidators.isValidIpOrHost(widget.hostIp) ||
        !NetworkValidators.isValidPort(widget.wsPort)) {
      const msg = 'Invalid host IP or WebSocket port.';
      applyState(() {
        _isConnected = false;
        _isAuthenticated = false;
        _isConnecting = false;
        _errorMessage = msg;
        _errorHint = HostConnectionClient.buildErrorHint(
          msg,
          port: widget.wsPort,
          useTls: widget.useTls,
        );
        _connectionSnapshot = HostConnectionSnapshot(
          phase: HostConnectionPhase.disconnected,
          errorMessage: msg,
          errorHint: _errorHint,
        );
      });
      return;
    }
    if (secret.isEmpty) {
      const msg = 'Pairing secret required before connecting to host stream.';
      applyState(() {
        _isConnected = false;
        _isAuthenticated = false;
        _isConnecting = false;
        _errorMessage = msg;
        _errorHint = HostConnectionClient.buildErrorHint(
          msg,
          port: widget.wsPort,
          useTls: widget.useTls,
        );
        _connectionSnapshot = HostConnectionSnapshot(
          phase: HostConnectionPhase.authFailed,
          errorMessage: msg,
          errorHint: _errorHint,
        );
      });
      return;
    }

    final client = HostConnectionPool.instance.acquire(
      hostIp: widget.hostIp,
      port: widget.wsPort,
      sharedSecret: secret,
      useTls: widget.useTls,
      certFingerprint: widget.certFingerprint,
    );
    client.retain();
    client.acquireLiveStream();
    if (!widget.isInline || _isRouteVisible) {
      client.claimLiveStreamOwner(this, isFullscreen: !widget.isInline);
    }
    _lastWasActiveOwner = client.isActiveLiveStreamOwner(this);
    client.activeLiveStreamOwnerNotifier.addListener(_onLiveStreamOwnerChanged);
    _client = client;
    _retainedClient = client;
    if (client.isActiveLiveStreamOwner(this)) {
      _syncFusedDecoderBinding();
    }

    // Hydrate immediately from pooled connection state so fullscreen / re-mounted viewports never stall
    final HostConnectionSnapshot initialSnap = client.snapshot;
    final Uint8List? cachedFrame = client.lastFrame;
    final bool hasCachedFrame = cachedFrame != null && cachedFrame.isNotEmpty;
    final List<Map<String, dynamic>> cachedMonitors = client.lastMonitors;
    if (hasCachedFrame || initialSnap.isVaultEstablished) {
      _lastVideoFrameAt = DateTime.now();
      _isStalledNotifier.value = false;
    }
    _latencyNotifier.value = initialSnap.latencyMs;
    applyState(() {
      _connectionSnapshot = initialSnap;
      _isConnecting = initialSnap.isConnecting ||
          initialSnap.phase == HostConnectionPhase.reconnecting ||
          !initialSnap.isVaultEstablished;
      _isConnected = initialSnap.isConnected;
      _isAuthenticated = initialSnap.isVaultEstablished;
      _hasReceivedFrame = hasCachedFrame;
      _monitors = cachedMonitors;
      _activeMonitorIdx = client.activeMonitorIndex;
      _errorMessage =
          (initialSnap.errorMessage != null && !initialSnap.isVaultEstablished)
              ? initialSnap.errorMessage
              : null;
      _errorHint =
          (initialSnap.errorHint != null && !initialSnap.isVaultEstablished)
              ? initialSnap.errorHint
              : null;
    });

    if (initialSnap.isVaultEstablished) {
      if (client.isActiveLiveStreamOwner(this)) {
        _negotiateViewportIfReady();
        client.requestDisplayEnum();
        client.requestKeyframe();
      }
      if (!hasCachedFrame) {
        _armFrameRecoveryTimer();
      } else {
        _armHudAutoHide();
      }
    }

    _stateSub = client.stateStream.listen((snap) {
      if (!mounted) return;
      final wasAuthed = _isAuthenticated;
      _latencyNotifier.value = snap.latencyMs;
      final String? nextError =
          (snap.errorMessage != null && !snap.isVaultEstablished)
              ? snap.errorMessage
              : (snap.isVaultEstablished ? null : _errorMessage);
      final String? nextHint =
          (snap.errorHint != null && !snap.isVaultEstablished)
              ? snap.errorHint
              : (snap.isVaultEstablished ? null : _errorHint);
      final bool statusChanged = _isConnecting != snap.isConnecting ||
          _isConnected != snap.isConnected ||
          _isAuthenticated != snap.isVaultEstablished ||
          _errorMessage != nextError ||
          _errorHint != nextHint ||
          _connectionSnapshot.phase != snap.phase ||
          _connectionSnapshot.reconnectAttempt != snap.reconnectAttempt;
      _connectionSnapshot = snap;
      if (statusChanged) {
        setState(() {
          _isConnecting = snap.isConnecting;
          _isConnected = snap.isConnected;
          _isAuthenticated = snap.isVaultEstablished;
          _errorMessage = nextError;
          _errorHint = nextHint;
        });
      }
      if (!wasAuthed && snap.isVaultEstablished) {
        _hwH264Failed = false;
        _hevcDisabled = false;
        _h264Disabled = false;
        _hwH264FailureCount = 0;
        _hwH264NextRetryAt = null;
        _lastVideoFrameAt = DateTime.now();
        if (_isStalledNotifier.value) {
          _isStalledNotifier.value = false;
        }
        if (client.isActiveLiveStreamOwner(this)) {
          _syncFusedDecoderBinding();
          _negotiateViewportIfReady();
          client.requestDisplayEnum();
          client.requestKeyframe();
        }
        _armFrameRecoveryTimer();
      } else if (snap.isVaultEstablished &&
          _qualityPreset == 'auto' &&
          _lastRawPhysicalWidth > 0) {
        final capped = _computeNegotiatedViewport(
          _lastRawPhysicalWidth,
          _lastRawPhysicalHeight,
          ThermalGovernor.instance.currentConfig,
        );
        if (capped.maxW != _lastSentCapMaxWidth ||
            capped.maxH != _lastSentCapMaxHeight) {
          _negotiateViewportIfReady();
        }
      }
    });

    _telemetrySub = client.telemetryStream.listen((decoded) {
      if (!mounted) return;
      _lastHostTelemetryAt = DateTime.now();
      _hostStreamPaused =
          decoded['is_paused'] == true || decoded['stream_paused'] == true;
      final bool nextViewOnly = decoded['view_only_mode'] == true;
      if (nextViewOnly != _hostViewOnly) {
        setState(() => _hostViewOnly = nextViewOnly);
      }
      widget.onTelemetry?.call(decoded);
    });

    _hitlSub = client.hitlChallengeStream.listen((chal) {
      unawaited(client.respondToHitlChallenge(chal).catchError((_) => false));
    });

    _clipSub = client.clipboardStream.listen((text) {
      if (text.isEmpty) return;
      unawaited(
        Clipboard.setData(ClipboardData(text: text)).catchError((_) {}),
      );
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                'PC clipboard synced (${text.length} chars)',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
      }
    });

    _displaySub = client.displayEnumStream.listen((mons) {
      if (!mounted) return;
      final bool wasRefreshing = _isRefreshingMonitors;
      setState(() {
        _monitors = mons;
        _activeMonitorIdx = client.activeMonitorIndex;
        _isRefreshingMonitors = false;
      });
      if (wasRefreshing) {
        _showHudToast(
          mons.length > 1
              ? 'Detected ${mons.length} displays'
              : '1 active display detected',
        );
      }
      _negotiateViewportIfReady();
    });

    _frameSub = client.videoFrameStream.listen((DecryptedVideoFrame frame) {
      if (!mounted || !_isAuthenticated) return;
      // Fullscreen <-> Inline dual-widget isolation: non-owner suspends
      // processing/ACKing so the host sees exactly one active ACK stream.
      if (!client.isActiveLiveStreamOwner(this)) return;

      if (frame.decryptTimeUs > 0) {
        final double decMs = frame.decryptTimeUs / 1000.0;
        _emaDecryptMs =
            _emaDecryptMs == 0.0 ? decMs : (_emaDecryptMs * 0.8 + decMs * 0.2);
      }

      if (frame.receivedAtUs > 0) {
        if (_lastArrivalUs > 0) {
          final double intervalMs = (frame.receivedAtUs - _lastArrivalUs) / 1000.0;
          final int targetFps = max(1, _effectiveTargetFps(ThermalGovernor.instance.currentConfig));
          final double expectedMs = 1000.0 / targetFps;
          final double jitterMs = (intervalMs - expectedMs).abs();
          if (_jitterSamplesMs.length >= 60) {
            _jitterSamplesMs.removeFirst();
          }
          _jitterSamplesMs.add(jitterMs);
        }
        _lastArrivalUs = frame.receivedAtUs;
      }

      final cfg = ThermalGovernor.instance.currentConfig;
      final int effectiveFps = _effectiveTargetFps(cfg);
      final int nowUs = _fpsGateClock.elapsedMicroseconds;
      if (effectiveFps < 120 &&
          _hasReceivedFrame &&
          !frame.isKeyframe &&
          frame.codec != FrameCodec.h264AnnexB &&
          frame.codec != FrameCodec.hevcAnnexB &&
          !frame.isDirtyRects) {
        final int minIntervalUs = (1000000 ~/ effectiveFps).clamp(1000, 1000000);
        final int jitterSlackUs = (minIntervalUs * 0.80).round();
        if (_lastUiFrameUs > 0 && (nowUs - _lastUiFrameUs) < jitterSlackUs) {
          _totalDroppedFrames += frame.droppedDelta + 1;
          client.sendFrameAckV2(
            frame.seq,
            queueDepth: frame.queueDepth,
            droppedDelta: frame.droppedDelta + 1,
          );
          return;
        }
      }
      _lastUiFrameUs = nowUs;

      _activeCodecName = FrameCodec.nameOf(frame.codec).toUpperCase();
      if (frame.isNativeDecoded) {
        // Transient cold-start buffer timeout: never kill HW decode on NEED_INPUT.
        if (frame.nativeNeedInput) {
          if (frame.nativeNeedKeyframe) {
            _requestKeyframeThrottled(client);
          }
          return;
        }
        if (frame.nativeCodecError) {
          _stepDownHardwareCodec();
          return;
        }
        // Native CSD + IDR gate rejected a pre-keyframe P-frame: ask host for IDR
        // without counting as rendered or falsely tripping the stall watchdog.
        if (frame.nativeNeedKeyframe && !frame.nativeRendered) {
          _requestKeyframeThrottled(client);
          return;
        }

        final int? texId = frame.nativeTextureId;
        if (frame.nativeRendered) {
          _frameRecoveryTimer?.cancel();
          _initialFrameFallbackTimer?.cancel();
          _initialFrameTickTimer?.cancel();
          _awaitingFirstFrameSince = null;
          _lastVideoFrameAt = DateTime.now();
          if (_isStalledNotifier.value) {
            _isStalledNotifier.value = false;
          }
          _h264RenderedAtLeastOnce = true;
          _h264FramesFedWithoutRender = 0;
          _h264FirstFedAtUs = 0;
          _hwH264FailureCount = 0;
          _hwH264NextRetryAt = null;
          if (texId != null && _activeTextureIdNotifier.value != texId) {
            _activeTextureIdNotifier.value = texId;
          }
          _fpsCount++;
          if (!_isConnected || _isConnecting || !_hasReceivedFrame) {
            setState(() {
              _hasReceivedFrame = true;
              _isConnected = true;
              _isConnecting = false;
            });
            _armHudAutoHide();
          }
        } else {
          // Fused unrendered-frame watchdog: step down HEVC -> H.264 -> JPEG
          // after >=12 fed frames or >2.5s without MediaCodec output.
          if (_h264FirstFedAtUs == 0) {
            _h264FirstFedAtUs = nowUs;
          }
          _h264FramesFedWithoutRender++;
          if (_h264FramesFedWithoutRender >= 12 ||
              (nowUs - _h264FirstFedAtUs) > 2500000) {
            _stepDownHardwareCodec();
            return;
          }
        }

        final double decMs = frame.decryptTimeUs / 1000.0;
        _emaDecodeMs =
            _emaDecodeMs == 0.0 ? decMs : (_emaDecodeMs * 0.8 + decMs * 0.2);
        _totalDroppedFrames += frame.droppedDelta;
        if (frame.nativeWidth > 0 && frame.nativeHeight > 0) {
          final Size nextSize = Size(
            frame.nativeWidth.toDouble(),
            frame.nativeHeight.toDouble(),
          );
          if (_decodedFrameSize != nextSize) {
            setState(() => _decodedFrameSize = nextSize);
          }
        }
        client.sendFrameAckV2(
          frame.seq,
          decodeTimeUs: frame.decryptTimeUs,
          queueDepth: frame.queueDepth,
          droppedDelta: frame.droppedDelta,
        );
        return;
      } else {
        _frameRecoveryTimer?.cancel();
        _initialFrameFallbackTimer?.cancel();
        _initialFrameTickTimer?.cancel();
        _awaitingFirstFrameSince = null;
        _lastVideoFrameAt = DateTime.now();
        if (_isStalledNotifier.value) {
          _isStalledNotifier.value = false;
        }
        if (_hwH264Failed &&
            _preferredCodec != 'jpeg' &&
            (_hwH264Supported || _hwHevcSupported) &&
            _hwH264NextRetryAt != null &&
            DateTime.now().isAfter(_hwH264NextRetryAt!)) {
          // Capped backoff elapsed (no longer starved by dirty-rect JPEGs).
          _hwH264Failed = false;
          _hevcDisabled = false;
          _h264Disabled = false;
          _hwH264NextRetryAt = null;
          _syncFusedDecoderBinding();
          _negotiateViewportIfReady();
          client.requestKeyframe();
        }
        final bool isRawAnnexB = frame.codec == FrameCodec.h264AnnexB ||
            frame.codec == FrameCodec.hevcAnnexB;
        final bool hwCanHandle =
            (frame.codec == FrameCodec.h264AnnexB && _hwH264Supported && !_h264Disabled) ||
                (frame.codec == FrameCodec.hevcAnnexB && _hwHevcSupported && !_hevcDisabled);
        if (isRawAnnexB && !hwCanHandle) {
          // Host sent Annex-B codec we cannot decode in HW -> negotiate step-down
          // instead of silently dropping inside ZeroGcVideoRenderer.
          _stepDownHardwareCodec();
          return;
        }
        if (isRawAnnexB &&
            hwCanHandle &&
            !_hwH264Failed &&
            frame.parsed?.mediaBytes != null &&
            frame.parsed?.envelope != null) {
          _enqueueH264Frame(frame);
        } else {
          if (_activeTextureIdNotifier.value != null) {
            _activeTextureIdNotifier.value = null;
            _h264HasKeyframe = false;
            _h264RenderedAtLeastOnce = false;
            _h264FramesFedWithoutRender = 0;
            _h264FirstFedAtUs = 0;
            _h264Queue.clear();
            unawaited(_hwDecoder.release());
          }
          if (!_frameController.isClosed) {
            _frameController.add(frame);
          }
        }
      }

      if (!_isConnected || _isConnecting || !_hasReceivedFrame) {
        setState(() {
          _hasReceivedFrame = true;
          _isConnected = true;
          _isConnecting = false;
        });
        _armHudAutoHide();
      }
    });

    if (!initialSnap.isVaultEstablished) {
      unawaited(client.ensureConnected().catchError((_) {}));
    }
  }

  void _enqueueH264Frame(DecryptedVideoFrame frame) {
    final env = frame.parsed!.envelope!;
    if (!_h264HasKeyframe && !env.isKeyframe) {
      _client?.sendFrameAckV2(frame.seq, droppedDelta: 1);
      _client?.requestKeyframe();
      return;
    }
    if (env.isKeyframe) {
      _h264HasKeyframe = true;
      if (_h264Queue.length > 4) {
        while (_h264Queue.isNotEmpty) {
          final dropped = _h264Queue.removeFirst();
          _totalDroppedFrames++;
          _client?.sendFrameAckV2(dropped.seq, droppedDelta: 1);
        }
      }
    } else if (_h264Queue.length >= 16) {
      while (_h264Queue.isNotEmpty) {
        final dropped = _h264Queue.removeFirst();
        _totalDroppedFrames++;
        _client?.sendFrameAckV2(dropped.seq, droppedDelta: 1);
      }
      _h264HasKeyframe = false;
      _client?.requestKeyframe();
    }
    _h264Queue.add(frame);
    if (!_isPumpingH264) {
      unawaited(_pumpH264Queue());
    }
  }

  Future<void> _pumpH264Queue() async {
    if (_isPumpingH264) return;
    _isPumpingH264 = true;
    try {
      while (_h264Queue.isNotEmpty && mounted) {
        final DecryptedVideoFrame frame = _h264Queue.removeFirst();
        final env = frame.parsed?.envelope;
        final bytes = frame.parsed?.mediaBytes;
        if (env == null || bytes == null) continue;

        final String mime = frame.codec == FrameCodec.hevcAnnexB
            ? 'video/hevc'
            : 'video/avc';
        final Stopwatch decodeSw = Stopwatch()..start();
        final int? texId = await _hwDecoder.createOrResize(
          env.width,
          env.height,
          fps: _effectiveTargetFps(ThermalGovernor.instance.currentConfig).toDouble(),
          mime: mime,
        );
        if (!mounted) return;
        if (texId == null) {
          _fallbackFromHardwareH264();
          return;
        }
        final H264FeedResult feedRes = await _hwDecoder.feedAnnexB(
          bytes,
          ptsUs: env.captureTsUs > 0 ? env.captureTsUs : _fpsGateClock.elapsedMicroseconds,
          isKeyframe: env.isKeyframe,
          width: env.width,
          height: env.height,
          mime: mime,
        );
        decodeSw.stop();
        if (!mounted) return;
        if (!feedRes.ok) {
          if (feedRes.needInput) {
            if (feedRes.needKeyframe && _client != null) {
              _requestKeyframeThrottled(_client!);
            }
            continue;
          }
          if (feedRes.needKeyframe) {
            _h264HasKeyframe = false;
            if (_client != null) {
              _requestKeyframeThrottled(_client!);
            }
            continue;
          }
          _fallbackFromHardwareH264();
          return;
        }
        if (feedRes.needKeyframe && !feedRes.rendered) {
          if (_client != null) {
            _requestKeyframeThrottled(_client!);
          }
          continue;
        }

        if (feedRes.rendered) {
          _h264RenderedAtLeastOnce = true;
          _h264FramesFedWithoutRender = 0;
          _h264FirstFedAtUs = 0;
          _hwH264FailureCount = 0;
          _hwH264NextRetryAt = null;
          if (_activeTextureIdNotifier.value != texId) {
            _activeTextureIdNotifier.value = texId;
          }
        } else if (!_h264RenderedAtLeastOnce) {
          final int nowUs = _fpsGateClock.elapsedMicroseconds;
          if (_h264FirstFedAtUs == 0) {
            _h264FirstFedAtUs = nowUs;
          }
          _h264FramesFedWithoutRender++;
          if (_h264FramesFedWithoutRender >= 6 ||
              (nowUs - _h264FirstFedAtUs) > 1500000) {
            _fallbackFromHardwareH264();
            return;
          }
        }

        final double decMs = decodeSw.elapsedMicroseconds / 1000.0;
        _emaDecodeMs =
            _emaDecodeMs == 0.0 ? decMs : (_emaDecodeMs * 0.8 + decMs * 0.2);
        _totalDroppedFrames += frame.droppedDelta;
        _fpsCount++;

        final Size nextSize = Size(env.width.toDouble(), env.height.toDouble());
        if (_decodedFrameSize != nextSize) {
          setState(() => _decodedFrameSize = nextSize);
        }
        _client?.sendFrameAckV2(
          frame.seq,
          decodeTimeUs: decodeSw.elapsedMicroseconds,
          queueDepth: _h264Queue.length + frame.queueDepth,
          droppedDelta: frame.droppedDelta,
        );
      }
    } finally {
      _isPumpingH264 = false;
    }
  }

  void _requestKeyframeThrottled(HostConnectionClient client) {
    final now = DateTime.now();
    if (now.difference(_lastNeedKeyframeAt).inMilliseconds < 900) return;
    _lastNeedKeyframeAt = now;
    client.requestKeyframe();
  }

  /// Steps down active HW codec gracefully: `HEVC -> H.264 -> JPEG`.
  /// Returns true if a step-down occurred.
  bool _stepDownHardwareCodec() {
    if (_hwHevcSupported && !_hevcDisabled && _preferredCodec != 'h264' && _preferredCodec != 'jpeg') {
      _hevcDisabled = true;
      _h264HasKeyframe = false;
      _h264RenderedAtLeastOnce = false;
      _h264FramesFedWithoutRender = 0;
      _h264FirstFedAtUs = 0;
      _h264Queue.clear();
      _activeTextureIdNotifier.value = null;
      _activeCodecName = (_hwH264Supported && !_h264Disabled) ? 'H.264' : 'JPEG';
      unawaited(_hwDecoder.release());
      _syncFusedDecoderBinding();
      _negotiateViewportIfReady();
      _client?.requestKeyframe();
      return true;
    }
    if (_hwH264Supported && !_h264Disabled && _preferredCodec != 'jpeg') {
      _h264Disabled = true;
      _fallbackFromHardwareH264();
      return true;
    }
    if (!_hwH264Failed) {
      _fallbackFromHardwareH264();
      return true;
    }
    return false;
  }

  void _fallbackFromHardwareH264() {
    _hwH264Failed = true;
    _hwH264FailureCount++;
    final int shift = (_hwH264FailureCount - 1).clamp(0, 5);
    final int backoffSec = min(60, 2 << shift);
    _hwH264NextRetryAt = DateTime.now().add(Duration(seconds: backoffSec));
    _h264HasKeyframe = false;
    _h264RenderedAtLeastOnce = false;
    _h264FramesFedWithoutRender = 0;
    _h264FirstFedAtUs = 0;
    _h264Queue.clear();
    _activeTextureIdNotifier.value = null;
    _activeCodecName = 'JPEG';
    _client?.setFusedDecoderId(null);
    unawaited(_hwDecoder.release());
    _negotiateViewportIfReady();
    _client?.requestKeyframe();
  }

  void _handleReconnect() {
    _hapticLight();
    _hwH264Failed = false;
    _hevcDisabled = false;
    _h264Disabled = false;
    _hwH264FailureCount = 0;
    _hwH264NextRetryAt = null;
    _h264RenderedAtLeastOnce = false;
    _h264FramesFedWithoutRender = 0;
    _h264FirstFedAtUs = 0;
    _syncFusedDecoderBinding();
    final client = _client;
    if (client == null) {
      _connect();
      return;
    }
    setState(() {
      _isConnecting = true;
      _errorMessage = null;
      _errorHint = null;
    });
    unawaited(client.reconnectNow().catchError((_) {}));
  }

  List<String> _buildNegotiatedCodecList() {
    if (_preferredCodec == 'jpeg' || _hwH264Failed) {
      return const <String>['jpeg'];
    }
    if (_preferredCodec == 'hevc') {
      return <String>[
        if (_hwHevcSupported && !_hevcDisabled) 'hevc',
        'jpeg',
      ];
    }
    if (_preferredCodec == 'h264') {
      return <String>[
        if (_hwH264Supported && !_h264Disabled) 'h264',
        'jpeg',
      ];
    }
    return <String>[
      if (_hwHevcSupported && !_hevcDisabled) 'hevc',
      if (_hwH264Supported && !_h264Disabled) 'h264',
      'jpeg',
    ];
  }

  void _selectCodecPreference(String nextCodec) {
    _hapticLight();
    setState(() {
      _preferredCodec = nextCodec;
      _hevcDisabled = false;
      _h264Disabled = false;
      _hwH264Failed = (nextCodec == 'jpeg');
      _h264RenderedAtLeastOnce = false;
      _h264FramesFedWithoutRender = 0;
      _h264FirstFedAtUs = 0;
      _h264HasKeyframe = false;
      _h264Queue.clear();
      if (nextCodec == 'jpeg') {
        _activeTextureIdNotifier.value = null;
        _activeCodecName = 'JPEG';
      }
    });
    if (nextCodec == 'jpeg') {
      unawaited(_hwDecoder.release());
    }
    _syncFusedDecoderBinding();
    _negotiateViewportIfReady();
    _client?.requestKeyframe();
    _showHudToast('Codec: ${nextCodec.toUpperCase()}');
  }

  void _sendViewportNegotiation(
    int width,
    int height,
    int quality, {
    int? maxWidth,
    int? maxHeight,
  }) {
    final client = _client;
    if (client == null ||
        !client.isVaultEstablished ||
        !client.isActiveLiveStreamOwner(this)) {
      return;
    }
    final int fps = _effectiveTargetFps(ThermalGovernor.instance.currentConfig);
    final List<String> codecs = _buildNegotiatedCodecList();
    final bool videoActive =
        codecs.contains('hevc') || codecs.contains('h264');
    // Host ABR treats (quality_mode='sharp' && chroma='444') as JPEG-only.
    // Only send sharp+444 when JPEG is active so crisp/ultra stay on HW video!
    final String chroma = (!videoActive &&
            (_qualityPreset == 'crisp' || _qualityPreset == 'ultra'))
        ? '444'
        : (_qualityPreset == 'low' ? '420' : 'auto');
    final String qualityMode = (!videoActive &&
            (_qualityPreset == 'crisp' || _qualityPreset == 'ultra'))
        ? 'sharp'
        : (_qualityPreset == 'low' ? 'smooth' : 'balanced');
    if (client.sendViewportConfig(
      width: width,
      height: height,
      quality: quality,
      fps: fps,
      frameAck: true,
      streamEnabled: true,
      maxWidth: maxWidth ?? _lastCapMaxWidth,
      maxHeight: maxHeight ?? _lastCapMaxHeight,
      codecs: codecs,
      codecPreference: _preferredCodec,
      chroma: chroma,
      qualityMode: qualityMode,
      frameEnvelope: true,
      dirtyRects: true,
    )) {
      _lastSentPhysicalWidth = width;
      _lastSentPhysicalHeight = height;
      _lastSentCapMaxWidth = maxWidth ?? _lastCapMaxWidth;
      _lastSentCapMaxHeight = maxHeight ?? _lastCapMaxHeight;
      _lastSentQuality = quality;
      _lastSentFps = fps;
      unawaited(_hwDecoder.setFrameRate(fps.toDouble()));
    }
  }

  /// Sends 0x0A VIEWPORT_RESIZE when container layout changes (deferred post-frame)
  void _syncPhysicalViewport(BoxConstraints constraints, BuildContext context) {
    if (!constraints.hasBoundedWidth || constraints.maxWidth <= 0) return;

    final renderWidth = constraints.maxWidth;
    final renderHeight =
        (constraints.hasBoundedHeight && constraints.maxHeight > 0)
            ? constraints.maxHeight
            : renderWidth * (9.0 / 16.0);
    final Size nextContainerSize = Size(renderWidth, renderHeight);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final bool containerChanged =
        (_lastContainerSize.width - nextContainerSize.width).abs() > 1.0 ||
            (_lastContainerSize.height - nextContainerSize.height).abs() > 1.0;
    final bool dprChanged = (dpr - _lastDpr).abs() > 0.01;
    if (!containerChanged && !dprChanged && _lastRawPhysicalWidth > 0) {
      return;
    }
    _lastContainerSize = nextContainerSize;
    _lastDpr = dpr;

    if (containerChanged &&
        !_zoomTransform.isIdentity() &&
        !_zoomClampScheduled) {
      _zoomClampScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _zoomClampScheduled = false;
        if (!mounted || _zoomTransform.isIdentity()) return;
        _zoomTransform = TouchCoordinateMapper.clampZoomTransform(
          transform: _zoomTransform,
          containerSize: _lastContainerSize,
        );
      });
    }

    final int rawPhysicalWidth = (renderWidth * dpr).round();
    final int rawPhysicalHeight = (renderHeight * dpr).round();
    _lastRawPhysicalWidth = rawPhysicalWidth;
    _lastRawPhysicalHeight = rawPhysicalHeight;

    final ThermalConfig thermalCfg = ThermalGovernor.instance.currentConfig;
    final capped = _computeNegotiatedViewport(
      rawPhysicalWidth,
      rawPhysicalHeight,
      thermalCfg,
    );
    _lastPhysicalWidth = capped.width;
    _lastPhysicalHeight = capped.height;
    _lastCapMaxWidth = capped.maxW;
    _lastCapMaxHeight = capped.maxH;

    final int targetQuality = _qualityForThermalAndPreset(thermalCfg);
    final int targetFps = _effectiveTargetFps(thermalCfg);
    final dimensionsChanged =
        (capped.width - _lastSentPhysicalWidth).abs() > 16 ||
            (capped.height - _lastSentPhysicalHeight).abs() > 16 ||
            capped.maxW != _lastSentCapMaxWidth ||
            capped.maxH != _lastSentCapMaxHeight ||
            targetQuality != _lastSentQuality ||
            targetFps != _lastSentFps;
    if (dimensionsChanged &&
        _client != null &&
        _client!.isActiveLiveStreamOwner(this) &&
        _isConnected &&
        _isAuthenticated &&
        !_resizeScheduled) {
      _resizeScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _resizeScheduled = false;
        if (!mounted || _client == null || !_isAuthenticated) return;
        _sendViewportNegotiation(
          _lastPhysicalWidth,
          _lastPhysicalHeight,
          targetQuality,
          maxWidth: _lastCapMaxWidth,
          maxHeight: _lastCapMaxHeight,
        );
      });
    }
  }

  // ===================================================================
  // VIRTUAL INPUT & DIRECT TOUCHSCREEN ENGINE (OPCODE 0x08 OVER AEAD)
  // ===================================================================
  void _sendLegacyBinaryInputPacket(
    int eventType,
    int dx,
    int dy,
    int btnCode,
  ) {
    final client = _client;
    if (client == null || !client.isVaultEstablished) return;
    client.sendLegacyBinaryInput(eventType, dx, dy, btnCode);
  }

  void _flushCoalescedInput() {
    _lastInputFlushAt = DateTime.now();
    final client = _client;
    if (client == null || !client.isVaultEstablished) {
      _pendingAbsMove = null;
      _accumRelDx = 0.0;
      _accumRelDy = 0.0;
      _accumScrollDx = 0.0;
      _accumScrollDy = 0.0;
      return;
    }

    final Offset? pendingAbs = _pendingAbsMove;
    if (pendingAbs != null) {
      _pendingAbsMove = null;
      client.sendAbsoluteMouseMove(pendingAbs.dx, pendingAbs.dy);
    }

    if (_accumRelDx.abs() >= 1.0 || _accumRelDy.abs() >= 1.0) {
      final int dx = _accumRelDx.round().clamp(-5000, 5000);
      final int dy = _accumRelDy.round().clamp(-5000, 5000);
      _accumRelDx -= dx;
      _accumRelDy -= dy;
      if (dx != 0 || dy != 0) {
        _sendLegacyBinaryInputPacket(1, dx, dy, 0);
      }
    }

    if (_accumScrollDx.abs() >= 1.0 || _accumScrollDy.abs() >= 1.0) {
      final int sdx = _accumScrollDx.round().clamp(-5000, 5000);
      final int sdy = _accumScrollDy.round().clamp(-5000, 5000);
      _accumScrollDx -= sdx;
      _accumScrollDy -= sdy;
      if (sdx != 0 || sdy != 0) {
        client.sendScroll2D(sdx, sdy);
      }
    }
  }

  bool _hasPendingCoalescedInput() =>
      _pendingAbsMove != null ||
      _accumRelDx.abs() >= 1.0 ||
      _accumRelDy.abs() >= 1.0 ||
      _accumScrollDx.abs() >= 1.0 ||
      _accumScrollDy.abs() >= 1.0;

  void _onCoalesceWindowEnd() {
    if (!mounted || !_hasPendingCoalescedInput()) return;
    _flushCoalescedInput();
  }

  void _scheduleInputFlush() {
    if (_inputFlushTimer?.isActive ?? false) return;
    final DateTime now = DateTime.now();
    final Duration sinceLast = now.difference(_lastInputFlushAt);
    if (sinceLast >= _inputCoalesceInterval) {
      _flushCoalescedInput();
      _inputFlushTimer = Timer(_inputCoalesceInterval, _onCoalesceWindowEnd);
    } else {
      final Duration remaining = _inputCoalesceInterval - sinceLast;
      _inputFlushTimer = Timer(remaining, _onCoalesceWindowEnd);
    }
  }

  void _sendVirtualInput(Map<String, dynamic> actionMap) {
    final client = _client;
    if (client == null || !client.isVaultEstablished) return;
    try {
      final payload = Uint8List.fromList(utf8.encode(jsonEncode(actionMap)));
      client.sendEncrypted(BinaryOpcode.input, payload);
    } catch (e) {
      debugPrint('Virtual input send error: $e');
    }
  }

  void _sendTrackpadRel(double dx, double dy) {
    if (dx.abs() < 0.08 && dy.abs() < 0.08) return;
    final double speed = sqrt(dx * dx + dy * dy);
    final double sensitivity = widget.trackpadSensitivity.clamp(0.6, 3.0);
    // Smooth velocity curve: surgical precision on slow drags, brisk traversal on flicks
    final double accel = 0.72 + (0.50 * (speed / 12.0).clamp(0.0, 2.2));
    final double gain = sensitivity * accel;
    _accumRelDx += (dx * gain).clamp(-160.0, 160.0);
    _accumRelDy += (dy * gain).clamp(-160.0, 160.0);
    _scheduleInputFlush();
  }

  void _sendRelativeMouseClick(String button) {
    _flushCoalescedInput();
    final int code = switch (button) {
      'right' => 2,
      'middle' => 3,
      'double' => 4,
      _ => 1,
    };
    _sendLegacyBinaryInputPacket(2, 0, 0, code);
  }

  void _sendKeyboardText(String text, {bool pressEnter = false}) {
    _sendVirtualInput({
      'action': 'type',
      'text': text,
      'press_enter': pressEnter,
    });
  }

  void _sendHotkey(List<String> keys) {
    _sendVirtualInput({'action': 'hotkey', 'keys': keys});
  }

  void _sendKey(String key) {
    _sendVirtualInput({'action': 'key', 'key': key});
  }

  Size get _effectiveFrameSize {
    if (_decodedFrameSize != null &&
        _decodedFrameSize!.width > 0 &&
        _decodedFrameSize!.height > 0) {
      return _decodedFrameSize!;
    }
    if (_lastPhysicalWidth > 0 && _lastPhysicalHeight > 0) {
      return Size(
        _lastPhysicalWidth.toDouble(),
        _lastPhysicalHeight.toDouble(),
      );
    }
    return _lastContainerSize;
  }

  MappedTouchPoint _mapLocalPosition(Offset localPosition) {
    return TouchCoordinateMapper.mapToNormalized(
      localPosition: localPosition,
      containerSize: _lastContainerSize,
      frameSize: _effectiveFrameSize,
      fit: _videoFit,
      transform: _zoomTransform,
    );
  }

  Offset _visualPositionForMapped(MappedTouchPoint mapped, Offset rawLocal) {
    if (mapped.isInsideVideo) return rawLocal;
    return TouchCoordinateMapper.normalizedToViewport(
      normalized: mapped.normalized,
      containerSize: _lastContainerSize,
      frameSize: _effectiveFrameSize,
      fit: _videoFit,
      transform: _zoomTransform,
    );
  }

  void _cancelLongPressTimers() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _longPressVisualTimer?.cancel();
    _longPressVisualTimer = null;
    _feedbackController.cancelLongPress();
  }

  void _cancelPendingTouchTimers() {
    _cancelLongPressTimers();
    _pendingSingleTapTimer?.cancel();
    _pendingSingleTapTimer = null;
  }

  void _releaseHeldMouseButton() {
    if (!_mouseButtonHeld) return;
    _mouseButtonHeld = false;
    _flushCoalescedInput();
    _client?.sendAbsoluteMouseButton(
      _lastNormalizedPos.dx,
      _lastNormalizedPos.dy,
      actionCode: 2,
    );
    _feedbackController.clearCursor();
  }

  void _handlePointerDown(PointerDownEvent event) {
    _activePointers[event.pointer] = event.localPosition;

    if (_activePointers.length == 1) {
      _suppressOneFingerUntilAllUp = false;
      _primaryPointerId = event.pointer;
      _primaryDownPos = event.localPosition;
      _primaryLastPos = event.localPosition;
      _primaryMovedBeyondSlop = false;
      _longPressFired = false;

      if (_hostViewOnly) {
        return;
      }

      final DateTime now = DateTime.now();
      final bool withinDoubleTap = _lastTapUpAt != null &&
          _lastTapUpPos != null &&
          now.difference(_lastTapUpAt!) <= _doubleTapWindow &&
          (event.localPosition - _lastTapUpPos!).distance <= 36.0;
      _isPotentialDoubleTap = withinDoubleTap;
      if (withinDoubleTap) {
        // Cancel pending single tap so tap 2 becomes either double-click or double-tap-drag
        _pendingSingleTapTimer?.cancel();
        _pendingSingleTapTimer = null;
      }

      if (_inputMode != _StreamInputMode.trackpad) {
        final MappedTouchPoint mapped = _mapLocalPosition(event.localPosition);
        _lastNormalizedPos = mapped.normalized;
        final Offset visualPos =
            _visualPositionForMapped(mapped, event.localPosition);

        if (_inputMode == _StreamInputMode.drag) {
          _mouseButtonHeld = true;
          _client?.sendAbsoluteMouseButton(
            mapped.nx,
            mapped.ny,
            actionCode: 1,
          );
          _feedbackController.updateCursor(visualPos, isDragging: true);
          _feedbackController.triggerRipple(
            visualPos,
            style: TouchRippleStyle.dragStart,
          );
          _hapticLight();
          return;
        }

        // Direct Touchscreen mode: snap cursor under finger immediately
        _client?.sendAbsoluteMouseMove(mapped.nx, mapped.ny);
        _feedbackController.updateCursor(visualPos, isDragging: false);
      }

      // Arm long-press right-click (suppressed on double-tap-and-hold)
      if (!_isPotentialDoubleTap) {
        final Offset downPos = event.localPosition;
        final Duration longPressDelay = _effectiveLongPressDelay;
        _longPressVisualTimer?.cancel();
        _longPressVisualTimer = Timer(_longPressRingDelay, () {
          if (!mounted || _primaryMovedBeyondSlop || _activePointers.length != 1) {
            return;
          }
          final Offset ringPos = _inputMode == _StreamInputMode.trackpad
              ? downPos
              : _visualPositionForMapped(_mapLocalPosition(downPos), downPos);
          _feedbackController.startLongPress(
            ringPos,
            duration: longPressDelay - _longPressRingDelay,
          );
        });

        _longPressTimer?.cancel();
        _longPressTimer = Timer(longPressDelay, () {
          if (!mounted || _primaryMovedBeyondSlop || _activePointers.length != 1) {
            return;
          }
          _longPressFired = true;
          _hapticMedium();
          if (_inputMode == _StreamInputMode.trackpad) {
            _feedbackController.completeLongPress(downPos);
            _sendRelativeMouseClick('right');
          } else {
            final MappedTouchPoint mapped = _mapLocalPosition(downPos);
            _lastNormalizedPos = mapped.normalized;
            final Offset visualPos = _visualPositionForMapped(mapped, downPos);
            _feedbackController.completeLongPress(visualPos);
            _client?.sendAbsoluteMouseClick(
              mapped.nx,
              mapped.ny,
              buttonCode: 2,
            );
          }
        });
      }
    } else if (_activePointers.length == 2) {
      // Transition cleanly into 2-finger mode (scroll / pinch-zoom / 2-finger tap)
      _cancelPendingTouchTimers();
      _releaseHeldMouseButton();
      _suppressOneFingerUntilAllUp = true;

      final Iterator<Offset> it = _activePointers.values.iterator;
      it.moveNext();
      final Offset p0 = it.current;
      it.moveNext();
      final Offset p1 = it.current;
      _twoFingerStartAt = DateTime.now();
      _twoFingerStartDist = (p0 - p1).distance;
      _twoFingerStartMid = (p0 + p1) * 0.5;
      _twoFingerPrevMid = _twoFingerStartMid;
      _twoFingerStartScale = TouchCoordinateMapper.extractScale(_zoomTransform);
      _twoFingerMaxMidMove = 0.0;
      _twoFingerMode = _TwoFingerMode.undecided;
    } else {
      // 3+ fingers: abort single-finger timers cleanly & arm 3-finger swipe/tap
      _cancelPendingTouchTimers();
      _releaseHeldMouseButton();
      _suppressOneFingerUntilAllUp = true;
      if (_activePointers.length == 3) {
        Offset sum = Offset.zero;
        for (final pos in _activePointers.values) {
          sum += pos;
        }
        _threeFingerStartAt = DateTime.now();
        _threeFingerStartPos
          ..clear()
          ..addAll(_activePointers);
        _threeFingerStartMid = sum / 3.0;
        _threeFingerMoved = false;
        _threeFingerSwipeFired = false;
      } else {
        _threeFingerStartAt = null;
        _threeFingerStartPos.clear();
        _threeFingerSwipeFired = false;
      }
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (!_activePointers.containsKey(event.pointer)) return;
    _activePointers[event.pointer] = event.localPosition;

    if (_activePointers.length == 3 && _threeFingerStartAt != null) {
      final Offset? start = _threeFingerStartPos[event.pointer];
      if (start != null && (event.localPosition - start).distance > 18.0) {
        _threeFingerMoved = true;
      }
      if (!_threeFingerSwipeFired && !_hostViewOnly) {
        Offset sum = Offset.zero;
        for (final pos in _activePointers.values) {
          sum += pos;
        }
        final Offset delta = (sum / 3.0) - _threeFingerStartMid;
        if (delta.dy < -44.0 && delta.dy.abs() > delta.dx.abs()) {
          _threeFingerSwipeFired = true;
          _hapticMedium();
          _sendHotkey(const ['win', 'tab']);
          _showHudToast('Task View (Win + Tab)');
        } else if (delta.dy > 44.0 && delta.dy.abs() > delta.dx.abs()) {
          _threeFingerSwipeFired = true;
          _hapticMedium();
          _sendHotkey(const ['win', 'd']);
          _showHudToast('Show Desktop (Win + D)');
        } else if (delta.dx.abs() > 44.0 && delta.dx.abs() >= delta.dy.abs()) {
          _threeFingerSwipeFired = true;
          _hapticMedium();
          _sendHotkey(const ['alt', 'tab']);
          _showHudToast('Switch App (Alt + Tab)');
        }
      }
      return;
    }

    if (_activePointers.length == 2) {
      final Iterator<Offset> it = _activePointers.values.iterator;
      it.moveNext();
      final Offset p0 = it.current;
      it.moveNext();
      final Offset p1 = it.current;
      final double dist = (p0 - p1).distance;
      final Offset mid = (p0 + p1) * 0.5;
      final Offset midDelta = mid - _twoFingerPrevMid;
      final double midMoveFromStart = (mid - _twoFingerStartMid).distance;
      if (midMoveFromStart > _twoFingerMaxMidMove) {
        _twoFingerMaxMidMove = midMoveFromStart;
      }

      // If 2 fingers landed very close together (< 12px), latch the first valid
      // separation once they spread >= 12px so pinch-to-zoom never deadlocks at 1x.
      if (_twoFingerStartDist < 12.0 && dist >= 12.0) {
        _twoFingerStartDist = dist;
      }

      final double scaleRatio =
          _twoFingerStartDist >= 12.0 ? (dist / _twoFingerStartDist) : 1.0;

      if (_twoFingerMode == _TwoFingerMode.undecided) {
        final bool alreadyZoomed =
            widget.pinchZoomEnabled && _twoFingerStartScale > 1.02;
        if (alreadyZoomed) {
          if (midMoveFromStart > 4.0 || (scaleRatio - 1.0).abs() > 0.04) {
            _twoFingerMode = _TwoFingerMode.zoomPan;
          }
        } else if (widget.pinchZoomEnabled &&
            (scaleRatio - 1.0).abs() > 0.10) {
          _twoFingerMode = _TwoFingerMode.zoomPan;
        } else if (!_hostViewOnly && midMoveFromStart > 10.0) {
          _twoFingerMode = _TwoFingerMode.scroll;
        }
      }

      if (_twoFingerMode == _TwoFingerMode.zoomPan && widget.pinchZoomEnabled) {
        final double nextScale =
            (_twoFingerStartScale * scaleRatio).clamp(1.0, 4.0);
        final Matrix4 nextTransform = TouchCoordinateMapper.computeZoomPanMatrix(
          currentTransform: _zoomTransform,
          targetScale: nextScale,
          previousFocalPoint: _twoFingerPrevMid,
          currentFocalPoint: mid,
          containerSize: _lastContainerSize,
        );
        // Update ValueNotifier directly so 120Hz pinch-zoom never rebuilds parent HUD
        _zoomTransform = nextTransform;
      } else if (_twoFingerMode == _TwoFingerMode.scroll && !_hostViewOnly) {
        final double dir = widget.naturalScroll ? 1.0 : -1.0;
        final double sens = widget.scrollSensitivity.clamp(0.5, 3.0);
        _accumScrollDx += (midDelta.dx * dir) * sens;
        _accumScrollDy += (midDelta.dy * dir) * (sens * 1.25);
        _scheduleInputFlush();
      }

      _twoFingerPrevMid = mid;
      return;
    }

    if (_hostViewOnly ||
        _activePointers.length != 1 ||
        _suppressOneFingerUntilAllUp ||
        event.pointer != _primaryPointerId) {
      return;
    }

    final Offset? downPos = _primaryDownPos;
    final Offset? prevPos = _primaryLastPos;
    _primaryLastPos = event.localPosition;

    if (downPos != null &&
        !_primaryMovedBeyondSlop &&
        (event.localPosition - downPos).distance > _tapSlopPx) {
      _primaryMovedBeyondSlop = true;
      _cancelLongPressTimers();

      // Double-tap-and-hold drag engagement in direct touchscreen mode!
      if (_isPotentialDoubleTap &&
          !_mouseButtonHeld &&
          _inputMode == _StreamInputMode.touch) {
        final MappedTouchPoint startMapped = _mapLocalPosition(downPos);
        _lastNormalizedPos = startMapped.normalized;
        _mouseButtonHeld = true;
        _client?.sendAbsoluteMouseButton(
          startMapped.nx,
          startMapped.ny,
          actionCode: 1,
        );
        final Offset visualStart =
            _visualPositionForMapped(startMapped, downPos);
        _feedbackController.triggerRipple(
          visualStart,
          style: TouchRippleStyle.dragStart,
        );
        _hapticLight();
      }
    }

    if (_longPressFired) return;

    if (_inputMode == _StreamInputMode.trackpad) {
      if (prevPos != null) {
        final double dx = event.localPosition.dx - prevPos.dx;
        final double dy = event.localPosition.dy - prevPos.dy;
        _sendTrackpadRel(dx, dy);
      }
      return;
    }

    // Direct Touchscreen / Drag cursor tracking (leading-edge 8ms coalesced)
    final MappedTouchPoint mapped = _mapLocalPosition(event.localPosition);
    _lastNormalizedPos = mapped.normalized;
    _pendingAbsMove = mapped.normalized;
    _scheduleInputFlush();
    final Offset visualPos =
        _visualPositionForMapped(mapped, event.localPosition);
    _feedbackController.updateCursor(visualPos, isDragging: _mouseButtonHeld);
  }

  void _handlePointerUpOrCancel(
    int pointer,
    Offset localPosition, {
    required bool isCancel,
  }) {
    final int countBefore = _activePointers.length;
    _activePointers.remove(pointer);

    // 3-finger quick tap toggles collapsible fullscreen HUD effortlessly
    if (countBefore == 3 && !isCancel) {
      final DateTime? threeStart = _threeFingerStartAt;
      if (widget.collapsibleHud &&
          !_threeFingerMoved &&
          !_threeFingerSwipeFired &&
          threeStart != null &&
          DateTime.now().difference(threeStart) <=
              const Duration(milliseconds: 300)) {
        _threeFingerStartAt = null;
        _threeFingerStartPos.clear();
        _threeFingerSwipeFired = false;
        _setHudVisible(!_hudVisible);
      } else {
        _threeFingerStartAt = null;
        _threeFingerStartPos.clear();
        _threeFingerSwipeFired = false;
      }
    }

    // Detect crisp 2-finger tap -> right-click when leaving 2-finger state
    if (countBefore == 2 && !isCancel && !_hostViewOnly) {
      final DateTime? startAt = _twoFingerStartAt;
      final bool isQuickTwoFingerTap =
          _twoFingerMode == _TwoFingerMode.undecided &&
              _twoFingerMaxMidMove < 14.0 &&
              startAt != null &&
              DateTime.now().difference(startAt) <=
                  const Duration(milliseconds: 280);
      if (isQuickTwoFingerTap) {
        _twoFingerStartAt = null;
        _hapticMedium();
        if (_inputMode == _StreamInputMode.trackpad) {
          _feedbackController.triggerRipple(
            _twoFingerStartMid,
            style: TouchRippleStyle.rightClick,
          );
          _sendRelativeMouseClick('right');
        } else {
          final MappedTouchPoint mapped =
              _mapLocalPosition(_twoFingerStartMid);
          _lastNormalizedPos = mapped.normalized;
          final Offset visualPos =
              _visualPositionForMapped(mapped, _twoFingerStartMid);
          _feedbackController.triggerRipple(
            visualPos,
            style: TouchRippleStyle.rightClick,
          );
          _client?.sendAbsoluteMouseClick(
            mapped.nx,
            mapped.ny,
            buttonCode: 2,
          );
        }
      }
    }

    if (pointer == _primaryPointerId) {
      _cancelLongPressTimers();
      _inputFlushTimer?.cancel();
      _inputFlushTimer = null;
      _flushCoalescedInput();

      if (_mouseButtonHeld) {
        final MappedTouchPoint mapped = _mapLocalPosition(localPosition);
        _lastNormalizedPos = mapped.normalized;
        _mouseButtonHeld = false;
        _client?.sendAbsoluteMouseButton(
          mapped.nx,
          mapped.ny,
          actionCode: 2,
        );
        final Offset visualPos =
            _visualPositionForMapped(mapped, localPosition);
        _feedbackController.triggerRipple(
          visualPos,
          style: TouchRippleStyle.dragEnd,
        );
        _feedbackController.clearCursor();
      } else if (!_hostViewOnly &&
          !_suppressOneFingerUntilAllUp &&
          !_primaryMovedBeyondSlop &&
          !_longPressFired &&
          !isCancel) {
        if (_isPotentialDoubleTap) {
          _lastTapUpAt = null;
          _lastTapUpPos = null;
          _hapticLight();
          if (widget.instantTapMode) {
            if (_inputMode == _StreamInputMode.trackpad) {
              _feedbackController.triggerRipple(
                localPosition,
                style: TouchRippleStyle.doubleTap,
              );
              _sendRelativeMouseClick('left');
            } else {
              final MappedTouchPoint mapped = _mapLocalPosition(localPosition);
              _lastNormalizedPos = mapped.normalized;
              final Offset visualPos =
                  _visualPositionForMapped(mapped, localPosition);
              _feedbackController.triggerRipple(
                visualPos,
                style: TouchRippleStyle.doubleTap,
              );
              _client?.sendAbsoluteMouseClick(
                mapped.nx,
                mapped.ny,
                buttonCode: 1,
              );
            }
          } else {
            if (_inputMode == _StreamInputMode.trackpad) {
              _feedbackController.triggerRipple(
                localPosition,
                style: TouchRippleStyle.doubleTap,
              );
              _sendRelativeMouseClick('double');
            } else {
              final MappedTouchPoint mapped = _mapLocalPosition(localPosition);
              _lastNormalizedPos = mapped.normalized;
              final Offset visualPos =
                  _visualPositionForMapped(mapped, localPosition);
              _feedbackController.triggerRipple(
                visualPos,
                style: TouchRippleStyle.doubleTap,
              );
              _client?.sendAbsoluteMouseClick(
                mapped.nx,
                mapped.ny,
                buttonCode: 4,
              );
            }
          }
        } else {
          _lastTapUpAt = DateTime.now();
          _lastTapUpPos = localPosition;
          _hapticLight();
          final bool wasTrackpad = _inputMode == _StreamInputMode.trackpad;
          final MappedTouchPoint mapped = _mapLocalPosition(localPosition);
          _lastNormalizedPos = mapped.normalized;
          final Offset visualPos = wasTrackpad
              ? localPosition
              : _visualPositionForMapped(mapped, localPosition);
          _feedbackController.triggerRipple(
            visualPos,
            style: TouchRippleStyle.tap,
          );

          if (widget.instantTapMode) {
            // Zero-delay instant click on finger-up
            if (wasTrackpad) {
              _sendRelativeMouseClick('left');
            } else {
              _client?.sendAbsoluteMouseClick(
                mapped.nx,
                mapped.ny,
                buttonCode: 1,
              );
            }
          } else {
            // Brief disambiguation prevents a 3-click sequence on double-tap
            _pendingSingleTapTimer?.cancel();
            _pendingSingleTapTimer = Timer(_singleTapCommitDelay, () {
              if (!mounted) return;
              if (wasTrackpad) {
                _sendRelativeMouseClick('left');
              } else {
                _client?.sendAbsoluteMouseClick(
                  mapped.nx,
                  mapped.ny,
                  buttonCode: 1,
                );
              }
            });
          }
        }
        _feedbackController.clearCursor();
      } else {
        _feedbackController.clearCursor();
      }

      _primaryPointerId = null;
      _primaryDownPos = null;
      _primaryLastPos = null;
      _isPotentialDoubleTap = false;
    }

    if (_activePointers.isEmpty) {
      _suppressOneFingerUntilAllUp = false;
      _twoFingerMode = _TwoFingerMode.undecided;
      _threeFingerStartAt = null;
      _threeFingerStartPos.clear();
      _threeFingerMoved = false;
    }
  }

  void _cycleQualityPreset() {
    _hapticLight();
    final int idx = kValidStreamQualityPresets.indexOf(_qualityPreset);
    final String next =
        kValidStreamQualityPresets[(idx + 1) % kValidStreamQualityPresets.length];
    setState(() => _qualityPreset = next);
    widget.onQualityPresetChanged?.call(next);
    _negotiateViewportIfReady();
    _armHudAutoHide();
  }

  void _cycleTargetFps() {
    _hapticLight();
    final int idx = kValidTargetFps.indexOf(_targetFps);
    final int nextFps =
        kValidTargetFps[(idx + 1) % kValidTargetFps.length];
    setState(() => _targetFps = nextFps);
    widget.onTargetFpsChanged?.call(nextFps);
    _negotiateViewportIfReady();
    _armHudAutoHide();
  }

  Future<void> _pushPhoneClipboard() async {
    final client = _client;
    if (client == null || !client.isVaultEstablished || !mounted) return;
    _hapticLight();
    _armHudAutoHide();
    final data = await Clipboard.getData('text/plain');
    final txt = data?.text ?? '';
    if (!mounted) return;
    if (txt.isEmpty) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text(
              'Phone clipboard is empty',
              style: TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      return;
    }
    client.sendClipboard(txt);
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'Pushed phone clipboard to PC (${txt.length} chars)',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  void _pullPcClipboard() {
    final client = _client;
    if (client == null || !client.isVaultEstablished) return;
    _hapticLight();
    _armHudAutoHide();
    client.requestClipboard();
  }

  void _toggleFitMode() {
    _hapticLight();
    setState(() {
      _videoFit = _videoFit == BoxFit.contain ? BoxFit.cover : BoxFit.contain;
    });
    _armHudAutoHide();
  }

  void _resetZoom() {
    _hapticLight();
    _zoomTransform = Matrix4.identity();
    _armHudAutoHide();
  }

  void _selectInputMode(_StreamInputMode nextMode) {
    _hapticLight();
    _releaseHeldMouseButton();
    setState(() => _inputMode = nextMode);
    _showHudToast(
      switch (nextMode) {
        _StreamInputMode.drag => 'Drag Lock ON',
        _StreamInputMode.trackpad => 'Trackpad Mode',
        _StreamInputMode.touch => 'Direct Touch Mode',
      },
    );
    _armHudAutoHide();
  }

  void _openStreamSettingsPopover() {
    _hapticLight();
    _hudAutoHideTimer?.cancel();
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.transparent,
        isScrollControlled: true,
        builder: (sheetCtx) => StatefulBuilder(
          builder: (ctx, setSheetState) => StreamSettingsPopover(
            qualityPreset: _qualityPreset,
            targetFps: _targetFps,
            preferredCodec: _preferredCodec,
            activeCodecName: _activeCodecName,
            hwHevcSupported: _hwHevcSupported,
            hwH264Supported: _hwH264Supported,
            videoFit: _videoFit,
            miniStatsPinned: _miniStatsPinned,
            hostViewOnly: _hostViewOnly,
            isRefreshingMonitors: _isRefreshingMonitors,
            monitors: _monitors,
            activeMonitorIdx: _activeMonitorIdx,
            keyboardPeekEnabled: _keyboardPeekEnabled,
            onQualityChanged: (preset) {
              _hapticLight();
              setState(() => _qualityPreset = preset);
              setSheetState(() {});
              widget.onQualityPresetChanged?.call(preset);
              _negotiateViewportIfReady();
              _showHudToast('Quality: ${preset.toUpperCase()}');
            },
            onFpsChanged: (fps) {
              _hapticLight();
              setState(() => _targetFps = fps);
              setSheetState(() {});
              widget.onTargetFpsChanged?.call(fps);
              _negotiateViewportIfReady();
              _showHudToast('Target FPS: $fps');
            },
            onCodecChanged: (codec) {
              _selectCodecPreference(codec);
              setSheetState(() {});
            },
            onFitChanged: (fit) {
              _hapticLight();
              setState(() => _videoFit = fit);
              setSheetState(() {});
            },
            onMiniStatsToggled: (pinned) {
              _hapticLight();
              setState(() => _miniStatsPinned = pinned);
              setSheetState(() {});
            },
            onKeyboardPeekChanged: (enabled) {
              _hapticLight();
              setState(() => _keyboardPeekEnabled = enabled);
              setSheetState(() {});
            },
            onSelectMonitor: (idx) {
              Navigator.of(sheetCtx).pop();
              _zoomTransform = Matrix4.identity();
              setState(() => _activeMonitorIdx = idx);
              _client?.requestDisplayEnum(switchMonitorIndex: idx);
              _negotiateViewportIfReady();
              _showHudToast('Switched to Display $idx');
            },
            onRefreshMonitors: () {
              final client = _client;
              if (client == null || !client.isVaultEstablished) return;
              _hapticLight();
              setState(() => _isRefreshingMonitors = true);
              setSheetState(() {});
              client.requestDisplayEnum();
              Timer(const Duration(seconds: 3), () {
                if (mounted && _isRefreshingMonitors) {
                  setState(() => _isRefreshingMonitors = false);
                }
              });
            },
            onShowAudio: _showAudioControlSheet,
            onOpenDiagnostics: _openDiagnosticsSheet,
            onAskAi: widget.onAskAiAboutScreen == null
                ? null
                : () {
                    final DecryptedVideoFrame? vf = _client?.lastVideoFrame;
                    final bool canReuseLastFrame = vf == null ||
                        (vf.codec == FrameCodec.jpeg &&
                            !(vf.parsed?.isDirtyRects ?? false));
                    widget.onAskAiAboutScreen!(
                      canReuseLastFrame ? _client?.lastFrame : null,
                    );
                  },
          ),
        ),
      ).whenComplete(() {
        if (mounted) _armHudAutoHide();
      }),
    );
  }

  void _toggleKeyboardBar() {
    _hapticLight();
    setState(() {
      _showKeyboardBar = !_showKeyboardBar;
      if (_showKeyboardBar) {
        _hudVisible = true;
        _hudAutoHideTimer?.cancel();
      } else {
        _armHudAutoHide();
      }
    });
  }

  void _openDiagnosticsSheet() {
    _hapticLight();
    _hudAutoHideTimer?.cancel();
    _updateDiagnosticsMetrics(_fpsNotifier.value);
    unawaited(
      ConnectionDiagnosticsSheet.show(
        context,
        hostName: widget.hostName,
        hostIp: widget.hostIp,
        wsPort: widget.wsPort,
        useTls: widget.useTls,
        snapshot: _connectionSnapshot,
        currentFps: _fpsNotifier.value,
        frameSize: _decodedFrameSize,
        qualityPreset: _qualityPreset,
        liveMetrics: _diagnosticsNotifier,
        stateStream: _client?.stateStream,
        onReconnect: _handleReconnect,
        onRequestKeyframe: () {
          _client?.requestKeyframe();
        },
      ).whenComplete(() {
        if (mounted) _armHudAutoHide();
      }),
    );
  }

  void _cleanupSocket() {
    _releaseHeldMouseButton();
    _cancelPendingTouchTimers();
    _frameRecoveryTimer?.cancel();
    _frameRecoveryTimer = null;
    _initialFrameFallbackTimer?.cancel();
    _initialFrameFallbackTimer = null;
    _initialFrameTickTimer?.cancel();
    _initialFrameTickTimer = null;
    _inputFlushTimer?.cancel();
    _inputFlushTimer = null;
    _isConnected = false;
    _isAuthenticated = false;
    _h264HasKeyframe = false;
    _h264Queue.clear();
    _activeTextureIdNotifier.value = null;
    unawaited(_frameSub?.cancel());
    unawaited(_telemetrySub?.cancel());
    unawaited(_stateSub?.cancel());
    unawaited(_hitlSub?.cancel());
    unawaited(_clipSub?.cancel());
    unawaited(_displaySub?.cancel());
    _frameSub = null;
    _telemetrySub = null;
    _stateSub = null;
    _hitlSub = null;
    _clipSub = null;
    _displaySub = null;

    final retained = _retainedClient;
    _retainedClient = null;
    _client = null;
    if (retained != null) {
      final bool wasOwner = retained.isActiveLiveStreamOwner(this);
      if (!retained.isDisposed) {
        retained.activeLiveStreamOwnerNotifier.removeListener(_onLiveStreamOwnerChanged);
        if (wasOwner) {
          retained.setFusedDecoderId(null);
        }
      }
      unawaited(_hwDecoder.release());
      retained.releaseLiveStreamOwner(this);
      retained.releaseLiveStream();
      // If no live stream consumer remains (e.g. HostSnapshotPreview still
      // retains the pooled client), tell the host to stop streaming 60fps.
      if (!retained.isDisposed &&
          !retained.hasActiveLiveStream &&
          retained.isVaultEstablished) {
        retained.setStreamEnabled(false);
      }
      if (!retained.isDisposed) {
        retained.release();
      }
    } else {
      unawaited(_hwDecoder.release());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ThermalGovernor.instance.removeListener(_onThermalConfigChanged);
    _zoomTransformNotifier.removeListener(_onZoomTransformChanged);
    _hudAutoHideTimer?.cancel();
    _hudAutoHideTimer = null;
    _toastTimer?.cancel();
    _toastTimer = null;
    _fpsTimer?.cancel();
    _fpsTimer = null;
    _cleanupSocket();
    _hwDecoder.dispose();
    _feedbackController.dispose();
    _fpsNotifier.dispose();
    _latencyNotifier.dispose();
    _zoomTransformNotifier.dispose();
    _restorePillOffsetNotifier.dispose();
    _activeTextureIdNotifier.dispose();
    _highZoomNotifier.dispose();
    _isStalledNotifier.dispose();
    _diagnosticsNotifier.dispose();
    _toastNotifier.dispose();
    unawaited(_frameController.close());
    _syncWakelock(false);
    _syncHighRefreshRate(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final EdgeInsets safePad =
        widget.isInline ? EdgeInsets.zero : MediaQuery.paddingOf(context);
    final double keyboardInset =
        widget.isInline ? 0.0 : MediaQuery.viewInsetsOf(context).bottom;

    return LayoutBuilder(
      builder: (context, constraints) {
        _syncPhysicalViewport(constraints, context);
        final double maxW =
            constraints.maxWidth.isFinite ? constraints.maxWidth : 390.0;
        final double maxH =
            constraints.maxHeight.isFinite ? constraints.maxHeight : 220.0;

        return RepaintBoundary(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(widget.isInline ? 16 : 0),
            child: Container(
              width: double.infinity,
              height: double.infinity,
              color: Colors.black,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 1. Hardware-accelerated video canvas with ValueNotifier Matrix4 zoom/pan & 0ms pointer engine
                  Positioned.fill(
                    child: AnimatedSlide(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      offset: (_showKeyboardBar && _keyboardPeekEnabled && keyboardInset > 0)
                          ? const Offset(0, -0.22)
                          : Offset.zero,
                      child: Listener(
                      key: const ValueKey('viewport-touch-surface'),
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: _handlePointerDown,
                      onPointerMove: _handlePointerMove,
                      onPointerUp: (e) => _handlePointerUpOrCancel(
                        e.pointer,
                        e.localPosition,
                        isCancel: false,
                      ),
                      onPointerCancel: (e) => _handlePointerUpOrCancel(
                        e.pointer,
                        e.localPosition,
                        isCancel: true,
                      ),
                      child: ClipRect(
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child: ValueListenableBuilder<Matrix4>(
                                valueListenable: _zoomTransformNotifier,
                                builder: (_, matrix, child) => Transform(
                                  transform: matrix,
                                  child: child,
                                ),
                                child: ValueListenableBuilder<int?>(
                                  valueListenable: _activeTextureIdNotifier,
                                  builder: (_, texId, _) {
                                    return ValueListenableBuilder<bool>(
                                      valueListenable: _highZoomNotifier,
                                      builder: (_, highZoom, _) {
                                        final FilterQuality fq = highZoom
                                            ? FilterQuality.high
                                            : FilterQuality.medium;
                                        if (texId != null) {
                                          final double texW =
                                              _decodedFrameSize?.width ??
                                                  max(1, _lastPhysicalWidth)
                                                      .toDouble();
                                          final double texH =
                                              _decodedFrameSize?.height ??
                                                  max(1, _lastPhysicalHeight)
                                                      .toDouble();
                                          return RepaintBoundary(
                                            child: FittedBox(
                                              fit: _videoFit,
                                              alignment: Alignment.center,
                                              clipBehavior: Clip.hardEdge,
                                              child: SizedBox(
                                                width: texW,
                                                height: texH,
                                                child: Texture(
                                                  textureId: texId,
                                                  filterQuality: fq,
                                                ),
                                              ),
                                            ),
                                          );
                                        }
                                        return ZeroGcVideoRenderer(
                                          videoFrameStream:
                                              _frameController.stream,
                                          initialFrame: _client?.lastFrame,
                                          fit: _videoFit,
                                          filterQuality: fq,
                                          showLoadingSpinner: false,
                                          onFrameDecoded: (
                                            int seq,
                                            int decodeTimeUs,
                                            int queueDepth,
                                            int droppedDelta,
                                          ) {
                                            final double decMs =
                                                decodeTimeUs / 1000.0;
                                            if (decMs > 0) {
                                              _emaDecodeMs = _emaDecodeMs == 0.0
                                                  ? decMs
                                                  : (_emaDecodeMs * 0.8 +
                                                      decMs * 0.2);
                                            }
                                            _totalDroppedFrames += droppedDelta;
                                            final client = _client;
                                            if (client != null &&
                                                client.isVaultEstablished &&
                                                seq > 0) {
                                              client.sendFrameAckV2(
                                                seq,
                                                decodeTimeUs: decodeTimeUs,
                                                queueDepth: queueDepth,
                                                droppedDelta: droppedDelta,
                                              );
                                            }
                                          },
                                          onFramePresented: () {
                                            _fpsCount++;
                                          },
                                          onFrameSizeChanged: (Size frameSize) {
                                            if (!mounted) return;
                                            if (_decodedFrameSize !=
                                                frameSize) {
                                              setState(
                                                () => _decodedFrameSize =
                                                    frameSize,
                                              );
                                            }
                                          },
                                          onRequestKeyframe: (_) {
                                            final client = _client;
                                            if (client != null &&
                                                client.isVaultEstablished) {
                                              client.requestKeyframe();
                                            }
                                          },
                                        );
                                      },
                                    );
                                  },
                                ),
                              ),
                            ),
                            Positioned.fill(
                              child: TouchFeedbackOverlay(
                                controller: _feedbackController,
                                enabled: widget.touchVisualFeedback,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    ),
                  ),

                  // 2. Connection / Handshake / Actionable Error Status Overlay
                  if (!_hasReceivedFrame)
                    Positioned.fill(
                      child: IgnorePointer(
                        ignoring: !_isStatusOverlayInteractive,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 360),
                              child: _buildStatusOverlay(context),
                            ),
                          ),
                        ),
                      ),
                    )
                  else
                    _buildMidStreamBanner(
                      context,
                      topOffset: safePad.top +
                          ((!widget.collapsibleHud || _hudVisible)
                              ? 58.0
                              : 14.0),
                    ),

                  // 3. Top Liquid Glass HUD Bar (collapsible in fullscreen)
                  if (!widget.collapsibleHud || _hudVisible)
                    Positioned(
                      top: safePad.top + 10.0,
                      left: safePad.left + 10.0,
                      right: safePad.right + 10.0,
                      child: RepaintBoundary(
                        child: _buildHudHeader(context),
                      ),
                    ),

                  // 3b. Pinnable Compact Floating Mini-Stats Corner HUD Pill
                  if (_miniStatsPinned && _hasReceivedFrame)
                    Positioned(
                      top: safePad.top +
                          ((!widget.collapsibleHud || _hudVisible) ? 58.0 : 12.0),
                      left: widget.handedness == UiHandedness.left
                          ? null
                          : safePad.left + 12.0,
                      right: widget.handedness == UiHandedness.left
                          ? safePad.right + 12.0
                          : null,
                      child: _buildMiniStatsPill(context),
                    ),

                  // 3c. Transient Cyber-Glass Gesture / State Toast Pill
                  Positioned(
                    top: safePad.top +
                        ((!widget.collapsibleHud || _hudVisible) ? 62.0 : 54.0),
                    left: 16,
                    right: 16,
                    child: IgnorePointer(
                      child: ValueListenableBuilder<String?>(
                        valueListenable: _toastNotifier,
                        builder: (ctx, msg, _) {
                          if (msg == null) return const SizedBox.shrink();
                          final p = ctx.palette;
                          return Center(
                            child: Container(
                              key: const ValueKey('viewport-gesture-toast'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: p.surfaceElevated.withValues(alpha: 0.94),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: p.primary.withValues(alpha: 0.65),
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.28),
                                    blurRadius: 12,
                                  ),
                                ],
                              ),
                              child: Text(
                                msg,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),

                  // 4. Floating 1-Tap Zoom Reset Pill (ValueListenable-isolated, shown when zoomed > 1.02x)
                  Positioned(
                    top: safePad.top +
                        ((!widget.collapsibleHud || _hudVisible)
                            ? 58.0
                            : 12.0),
                    right: safePad.right + 12.0,
                    child: ValueListenableBuilder<Matrix4>(
                      valueListenable: _zoomTransformNotifier,
                      builder: (ctx, matrix, _) {
                        final double scale =
                            TouchCoordinateMapper.extractScale(matrix);
                        if (scale <= 1.02) {
                          return const SizedBox.shrink();
                        }
                        return _buildZoomResetPill(ctx, scale);
                      },
                    ),
                  ),

                  // 5. Inline Live Remote Keyboard Bar
                  if (_showKeyboardBar)
                    Positioned(
                      left: safePad.left + 10.0,
                      right: safePad.right + 10.0,
                      bottom: max(safePad.bottom, keyboardInset) + 10.0,
                      child: RemoteKeyboardBar(
                        autofocus: false,
                        hapticsEnabled: widget.hapticsEnabled,
                        onTypeText: (text, {bool pressEnter = false}) =>
                            _sendKeyboardText(text, pressEnter: pressEnter),
                        onKey: _sendKey,
                        onHotkey: _sendHotkey,
                        onPushClipboard: _pushPhoneClipboard,
                        onPullClipboard: _pullPcClipboard,
                        onClose: _toggleKeyboardBar,
                      ),
                    ),

                  // 6. Bottom Interactive Remote Control Dock (handedness-aware)
                  if (_isConnected &&
                      !_showKeyboardBar &&
                      (!widget.collapsibleHud || _hudVisible))
                    Positioned(
                      bottom: safePad.bottom + 10.0,
                      left: safePad.left +
                          (widget.onToggleFullscreen != null &&
                                  widget.handedness == UiHandedness.left
                              ? 58.0
                              : 10.0),
                      right: safePad.right +
                          (widget.onToggleFullscreen != null &&
                                  widget.handedness != UiHandedness.left
                              ? 58.0
                              : 10.0),
                      child: RepaintBoundary(
                        child: Align(
                          alignment: switch (widget.handedness) {
                            UiHandedness.left => Alignment.bottomRight,
                            UiHandedness.center => Alignment.bottomCenter,
                            UiHandedness.right => Alignment.bottomLeft,
                          },
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            physics: const BouncingScrollPhysics(),
                            child: _buildInteractiveControllerDock(context),
                          ),
                        ),
                      ),
                    ),

                  // 7. Fullscreen Toggle Orb (handedness-aware corner placement)
                  if (widget.onToggleFullscreen != null &&
                      !_showKeyboardBar &&
                      (!widget.collapsibleHud || _hudVisible))
                    Positioned(
                      bottom: safePad.bottom + 10.0,
                      left: widget.handedness == UiHandedness.left
                          ? safePad.left + 10.0
                          : null,
                      right: widget.handedness == UiHandedness.left
                          ? null
                          : safePad.right + 10.0,
                      child: _buildFullscreenToggleOrb(context),
                    ),

                  // 8. Sleek Draggable Restore Pill (when HUD is collapsed in fullscreen)
                  if (widget.collapsibleHud && !_hudVisible)
                    _buildDraggableRestorePill(
                      context: context,
                      maxW: maxW,
                      maxH: maxH,
                      safePad: safePad,
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildZoomResetPill(BuildContext context, double scale) {
    final CyberPalette palette = context.palette;
    return Tooltip(
      message: 'Reset zoom to 1.0x',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const ValueKey('viewport-zoom-reset-pill'),
          onTap: _resetZoom,
          borderRadius: BorderRadius.circular(999),
          child: Container(
            constraints: const BoxConstraints(minHeight: 34),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
            decoration: BoxDecoration(
              color: palette.surfaceElevated.withValues(
                alpha: palette.isDaylight ? 0.94 : 0.90,
              ),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: palette.primary.withValues(alpha: 0.72),
                width: 1.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28),
                  blurRadius: 12,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.zoom_out_map_rounded,
                  size: 14,
                  color: palette.primary,
                ),
                const SizedBox(width: 5),
                Text(
                  '${scale.toStringAsFixed(1)}x · 1x',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: palette.primary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDraggableRestorePill({
    required BuildContext context,
    required double maxW,
    required double maxH,
    required EdgeInsets safePad,
  }) {
    final CyberPalette palette = context.palette;
    const double pillW = 112.0;
    const double pillH = 38.0;
    final double minX = safePad.left + 10.0;
    final double maxX = max(minX, maxW - safePad.right - pillW - 10.0);
    final double minY = safePad.top + 10.0;
    final double maxY = max(minY, maxH - safePad.bottom - pillH - 10.0);

    return Positioned.fill(
      child: ValueListenableBuilder<Offset?>(
        valueListenable: _restorePillOffsetNotifier,
        builder: (_, storedOffset, _) {
          final Offset defaultCorner = widget.handedness == UiHandedness.right
              ? Offset(maxX, minY)
              : Offset(minX, minY);
          final Offset current = storedOffset ?? defaultCorner;
          final double clampedX = current.dx.clamp(minX, maxX);
          final double clampedY = current.dy.clamp(minY, maxY);

          return Stack(
            children: [
              Positioned(
                left: clampedX,
                top: clampedY,
                child: Tooltip(
                  message: 'Tap to show HUD · Drag to move · 3-finger tap anywhere',
                  child: GestureDetector(
                    key: const ValueKey('viewport-hud-restore-pill'),
                    onPanUpdate: (details) {
                      _restorePillOffsetNotifier.value = Offset(
                        (clampedX + details.delta.dx).clamp(minX, maxX),
                        (clampedY + details.delta.dy).clamp(minY, maxY),
                      );
                    },
                    onTap: () => _setHudVisible(true),
                    child: Container(
                      height: pillH,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      decoration: BoxDecoration(
                        color: palette.surfaceElevated.withValues(
                          alpha: palette.isDaylight ? 0.92 : 0.86,
                        ),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: palette.primary.withValues(alpha: 0.60),
                          width: 1.2,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.30),
                            blurRadius: 14,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color:
                                  _isConnected ? palette.success : palette.accent,
                            ),
                          ),
                          const SizedBox(width: 6),
                          ValueListenableBuilder<int?>(
                            valueListenable: _latencyNotifier,
                            builder: (_, latency, _) => Text(
                              '${latency ?? '--'}ms',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: _latencyColor(palette, latency),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            Icons.tune_rounded,
                            size: 15,
                            color: palette.primary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildFullscreenToggleOrb(BuildContext context) {
    final palette = context.palette;
    return Container(
      decoration: BoxDecoration(
        color: palette.surfaceElevated
            .withValues(alpha: palette.isDaylight ? 0.90 : 0.82),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: palette.glassBorderIdle),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 12,
          ),
        ],
      ),
      child: IconButton(
        constraints: const BoxConstraints(
          minWidth: 38,
          minHeight: 38,
        ),
        padding: const EdgeInsets.all(6),
        icon: Icon(
          widget.isInline
              ? Icons.fullscreen_rounded
              : Icons.fullscreen_exit_rounded,
          color: palette.primary,
          size: 20,
        ),
        onPressed: widget.onToggleFullscreen,
        tooltip: 'Toggle Fullscreen',
      ),
    );
  }

  Color _latencyColor(CyberPalette palette, int? latencyMs) {
    if (latencyMs == null) return palette.textSecondary;
    if (latencyMs <= 30) return palette.success;
    if (latencyMs <= 80) return palette.primary;
    return palette.warning;
  }

  Widget _buildMiniStatsPill(BuildContext context) {
    final palette = context.palette;
    return IgnorePointer(
      child: ValueListenableBuilder<StreamDiagnosticsMetrics>(
        valueListenable: _diagnosticsNotifier,
        builder: (ctx, metrics, _) => ValueListenableBuilder<int?>(
          valueListenable: _latencyNotifier,
          builder: (_, rtt, _) {
            final String hwPrefix =
                (_activeTextureIdNotifier.value != null) ? 'HW ' : '';
            final String text =
                '$hwPrefix${metrics.codecName} • ${metrics.presentedFps}fps • '
                '${rtt ?? '--'}ms • ${metrics.bitrateMbps.toStringAsFixed(1)} Mbps • '
                '${metrics.decodeMs.toStringAsFixed(1)}ms dec';
            return Container(
              key: const ValueKey('viewport-mini-stats-pill'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: palette.surfaceElevated.withValues(alpha: 0.88),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: palette.primary.withValues(alpha: 0.45),
                ),
              ),
              child: Text(
                text,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9.5,
                  fontWeight: FontWeight.w800,
                  color: palette.textPrimary,
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildHudHeader(BuildContext context) {
    final palette = context.palette;
    final sigma = palette.effectiveBlurSigma;

    final hudBody = LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: palette.surfaceElevated.withValues(
              alpha: sigma > 0 ? (palette.isDaylight ? 0.90 : 0.84) : 0.96,
            ),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: palette.isDaylight
                  ? Colors.white.withValues(alpha: 0.90)
                  : palette.primary.withValues(alpha: 0.38),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(
                  alpha: palette.isDaylight ? 0.14 : 0.28,
                ),
                blurRadius: 14,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Row(
            children: [
              // Cluster 1: [Back + Live Dot + Host Name]
              Flexible(
                flex: 3,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.onExitFullscreen != null) ...[
                      Tooltip(
                        message: 'Exit fullscreen',
                        child: InkWell(
                          key: const ValueKey('viewport-exit-fullscreen-btn'),
                          onTap: widget.onExitFullscreen,
                          borderRadius: BorderRadius.circular(999),
                          child: Container(
                            width: 30,
                            height: 30,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: palette.isDaylight
                                  ? palette.primary.withValues(alpha: 0.08)
                                  : Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Icon(
                              Icons.arrow_back_rounded,
                              size: 17,
                              color: palette.textPrimary,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _isConnected ? palette.success : palette.accent,
                        boxShadow: [
                          BoxShadow(
                            color: (_isConnected ? palette.success : palette.accent)
                                .withValues(alpha: 0.8),
                            blurRadius: 4,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        widget.hostName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.bold,
                          fontSize: context.fluidFont(11),
                          color: palette.textPrimary,
                        ),
                      ),
                    ),
                    if (_hostViewOnly) ...[
                      const SizedBox(width: 4),
                      Icon(
                        Icons.visibility_rounded,
                        size: 12,
                        color: palette.accent,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),

              // Cluster 2: [Compact Codec • FPS • RTT Pill -> Live Stats]
              Expanded(
                flex: 4,
                child: Center(
                  child: InkWell(
                    key: const ValueKey('viewport-open-diagnostics-btn'),
                    onTap: _openDiagnosticsSheet,
                    borderRadius: BorderRadius.circular(999),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 28),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: palette.primary.withValues(
                          alpha: palette.isDaylight ? 0.10 : 0.15,
                        ),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: palette.primary.withValues(alpha: 0.35),
                        ),
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _activeCodecName,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                                color: palette.textSecondary,
                              ),
                            ),
                            Text(
                              ' • ',
                              style: TextStyle(
                                fontSize: 9.5,
                                color: palette.textTertiary,
                              ),
                            ),
                            ValueListenableBuilder<int>(
                              valueListenable: _fpsNotifier,
                              builder: (_, fps, _) => Text(
                                '$fps FPS',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w800,
                                  color: palette.primary,
                                ),
                              ),
                            ),
                            Text(
                              ' • ',
                              style: TextStyle(
                                fontSize: 9.5,
                                color: palette.textTertiary,
                              ),
                            ),
                            ValueListenableBuilder<int?>(
                              valueListenable: _latencyNotifier,
                              builder: (_, latency, _) => Text(
                                '${latency ?? '--'}ms',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w800,
                                  color: _latencyColor(palette, latency),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),

              // Cluster 3: [Stream Settings Gear (+ compact Rotate) + Hide HUD]
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildHeaderOpticPill(
                    key: const ValueKey('viewport-stream-settings-btn'),
                    palette: palette,
                    icon: Icons.settings_rounded,
                    label: maxW >= 430 ? 'STREAM' : '',
                    highlighted: true,
                    onTap: _openStreamSettingsPopover,
                  ),
                  if (widget.onCycleOrientation != null) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message:
                          'Switch Orientation (${widget.orientationLabel ?? 'Auto'})',
                      child: InkWell(
                        key: const ValueKey('viewport-rotate-btn'),
                        onTap: () {
                          _hapticLight();
                          widget.onCycleOrientation!();
                          _armHudAutoHide();
                        },
                        borderRadius: BorderRadius.circular(9),
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 30),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: palette.primary.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(
                              color: palette.primary.withValues(alpha: 0.38),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                widget.orientationIcon ??
                                    Icons.screen_rotation_rounded,
                                size: 13,
                                color: palette.primary,
                              ),
                              if (widget.orientationLabel != null &&
                                  maxW >= 320) ...[
                                const SizedBox(width: 3),
                                Text(
                                  widget.orientationLabel!,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 9,
                                    fontWeight: FontWeight.w800,
                                    color: palette.primary,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (widget.collapsibleHud) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: 'Hide HUD for unobstructed desktop',
                      child: InkWell(
                        key: const ValueKey('viewport-collapse-hud-btn'),
                        onTap: () => _setHudVisible(false),
                        borderRadius: BorderRadius.circular(9),
                        child: Container(
                          width: 30,
                          height: 30,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: palette.isDaylight
                                ? palette.primary.withValues(alpha: 0.06)
                                : Colors.white.withValues(alpha: 0.06),
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: Icon(
                            Icons.visibility_off_rounded,
                            size: 15,
                            color: palette.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        );
      },
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(15),
      child: hudBody,
    );
  }

  Widget _buildMidStreamBanner(
    BuildContext context, {
    required double topOffset,
  }) {
    return Positioned(
      top: topOffset,
      left: 16,
      right: 16,
      child: ValueListenableBuilder<bool>(
        valueListenable: _isStalledNotifier,
        builder: (context, isStalled, _) {
          final HostConnectionPhase phase = _connectionSnapshot.phase;
          final bool isReconnecting =
              phase == HostConnectionPhase.reconnecting ||
              phase == HostConnectionPhase.connecting ||
              phase == HostConnectionPhase.authenticating ||
              phase == HostConnectionPhase.securingVault;
          final bool hasError = _errorMessage != null && !isReconnecting;
          if (!isReconnecting && !hasError && !isStalled) {
            return const SizedBox.shrink();
          }
          final palette = context.palette;
          final Color accent = hasError ? palette.accent : palette.warning;
          final String text = hasError
              ? _errorMessage!
              : (isReconnecting
                  ? ConnectionDiagnosticsSheet.phaseLabel(
                      phase,
                      reconnectAttempt: _connectionSnapshot.reconnectAttempt,
                    )
                  : 'Re-syncing stalled stream...');

          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Container(
                key: const ValueKey('viewport-midstream-banner'),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                decoration: BoxDecoration(
                  color: palette.surfaceElevated.withValues(alpha: 0.94),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: accent.withValues(alpha: 0.65)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.28),
                      blurRadius: 12,
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 13,
                      height: 13,
                      child: hasError
                          ? Icon(Icons.wifi_off_rounded,
                              size: 14, color: accent)
                          : CircularProgressIndicator(
                              strokeWidth: 2,
                              color: accent,
                            ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: _handleReconnect,
                      borderRadius: BorderRadius.circular(999),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        child: Text(
                          'RETRY',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            color: palette.primary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  bool get _showStatusSpinner {
    final HostConnectionPhase phase = _connectionSnapshot.phase;
    return _isConnecting ||
        phase == HostConnectionPhase.connecting ||
        phase == HostConnectionPhase.authenticating ||
        phase == HostConnectionPhase.securingVault ||
        phase == HostConnectionPhase.reconnecting;
  }

  bool get _isStatusOverlayInteractive {
    if (_errorMessage != null) return true;
    if (_showStatusSpinner) {
      return _connectionSnapshot.phase == HostConnectionPhase.reconnecting;
    }
    final int elapsedSec = _awaitingFirstFrameSince == null
        ? 0
        : DateTime.now().difference(_awaitingFirstFrameSince!).inSeconds;
    return !_hasReceivedFrame && elapsedSec >= 2;
  }

  Widget _wrapStatusCard(
    CyberPalette palette, {
    required Widget child,
    Color? borderColor,
  }) {
    // High-contrast Liquid Glass card ensures legibility over the black video
    // backdrop in BOTH Daylight (light) and Vibrant Dark themes.
    return Container(
      key: const ValueKey('viewport-status-card'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: palette.surfaceElevated.withValues(
          alpha: palette.isDaylight ? 0.94 : 0.88,
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: borderColor ??
              (palette.isDaylight
                  ? Colors.white.withValues(alpha: 0.92)
                  : palette.primary.withValues(alpha: 0.35)),
          width: 1.15,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.36),
            blurRadius: 20,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _buildStatusOverlay(BuildContext context) {
    final palette = context.palette;
    final HostConnectionPhase phase = _connectionSnapshot.phase;

    if (_showStatusSpinner) {
      final String phaseText = ConnectionDiagnosticsSheet.phaseLabel(
        phase,
        reconnectAttempt: _connectionSnapshot.reconnectAttempt,
      );
      final Color accent = phase == HostConnectionPhase.reconnecting
          ? palette.warning
          : palette.primary;
      return SingleChildScrollView(
        child: _wrapStatusCard(
          palette,
          borderColor: accent.withValues(alpha: 0.45),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: accent,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                phaseText,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: context.fluidFont(12),
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                  fontFamily: 'monospace',
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '${widget.hostIp}:${widget.wsPort}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: context.fluidFont(10.5),
                  color: palette.textSecondary,
                  fontFamily: 'monospace',
                ),
              ),
              if (phase == HostConnectionPhase.reconnecting) ...[
                const SizedBox(height: 8),
                TextButton.icon(
                  onPressed: _handleReconnect,
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 15,
                    color: palette.primary,
                  ),
                  label: Text(
                    'RETRY NOW',
                    style: TextStyle(
                      color: palette.primary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (_errorMessage != null) {
      return SingleChildScrollView(
        child: _wrapStatusCard(
          palette,
          borderColor: palette.accent.withValues(alpha: 0.45),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                phase == HostConnectionPhase.authFailed
                    ? Icons.gpp_bad_rounded
                    : Icons.signal_wifi_off_rounded,
                color: palette.accent,
                size: 30,
              ),
              const SizedBox(height: 6),
              Text(
                _errorMessage!,
                style: TextStyle(
                  color: palette.textPrimary,
                  fontSize: context.fluidFont(11.5),
                  fontWeight: FontWeight.w700,
                ),
                textAlign: TextAlign.center,
              ),
              if (_errorHint != null && _errorHint!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  constraints: const BoxConstraints(maxWidth: 340),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: palette.warning.withValues(
                      alpha: palette.isDaylight ? 0.12 : 0.16,
                    ),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: palette.warning.withValues(alpha: 0.42),
                    ),
                  ),
                  child: Text(
                    _errorHint!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: palette.textSecondary,
                      fontSize: context.fluidFont(10.5),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  TextButton.icon(
                    key: const ValueKey('viewport-reconnect-btn'),
                    onPressed: _handleReconnect,
                    icon: Icon(
                      Icons.refresh_rounded,
                      size: 16,
                      color: palette.primary,
                    ),
                    label: Text(
                      'RECONNECT',
                      style: TextStyle(
                        color: palette.primary,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _openDiagnosticsSheet,
                    icon: Icon(
                      Icons.analytics_outlined,
                      size: 16,
                      color: palette.textSecondary,
                    ),
                    label: Text(
                      'DIAGNOSTICS',
                      style: TextStyle(color: palette.textSecondary),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final int elapsedSec = _awaitingFirstFrameSince == null
        ? 0
        : DateTime.now().difference(_awaitingFirstFrameSince!).inSeconds;
    final bool showRecoveryActions = elapsedSec >= 2;
    return _wrapStatusCard(
      palette,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: palette.primary,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  showRecoveryActions
                      ? 'Awaiting frames (${elapsedSec}s) · $_activeCodecName'
                      : 'Awaiting incoming video frames...',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: context.fluidFont(11.5),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (showRecoveryActions) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.center,
              children: [
                TextButton.icon(
                  key: const ValueKey('viewport-stall-keyframe-btn'),
                  onPressed: () {
                    _hapticLight();
                    _client?.requestKeyframe();
                    _showHudToast('Requested keyframe');
                  },
                  icon: Icon(Icons.key_rounded, size: 15, color: palette.primary),
                  label: Text(
                    'Force Keyframe',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: palette.primary,
                    ),
                  ),
                ),
                TextButton.icon(
                  key: const ValueKey('viewport-stall-compat-jpeg-btn'),
                  onPressed: () => _selectCodecPreference('jpeg'),
                  icon: Icon(Icons.image_outlined, size: 15, color: palette.warning),
                  label: Text(
                    'JPEG Mode',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: palette.warning,
                    ),
                  ),
                ),
                TextButton.icon(
                  key: const ValueKey('viewport-stall-reconnect-btn'),
                  onPressed: _handleReconnect,
                  icon: Icon(Icons.refresh_rounded, size: 15, color: palette.textPrimary),
                  label: Text(
                    'Reconnect',
                    style: TextStyle(fontSize: 11, color: palette.textPrimary),
                  ),
                ),
                TextButton.icon(
                  key: const ValueKey('viewport-stall-diagnostics-btn'),
                  onPressed: _openDiagnosticsSheet,
                  icon: Icon(Icons.analytics_outlined, size: 15, color: palette.textSecondary),
                  label: Text(
                    'Diagnostics',
                    style: TextStyle(fontSize: 11, color: palette.textSecondary),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showMonitorSwitcherSheet() async {
    final client = _client;
    if (client == null || !client.isVaultEstablished) return;
    if (_monitors.length <= 1) {
      _hapticLight();
      setState(() => _isRefreshingMonitors = true);
      client.requestDisplayEnum();
      _showHudToast('Refreshing host displays...');
      Timer(const Duration(seconds: 3), () {
        if (mounted && _isRefreshingMonitors) {
          setState(() => _isRefreshingMonitors = false);
        }
      });
      _armHudAutoHide();
      return;
    }
    _hapticLight();
    _hudAutoHideTimer?.cancel();
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: context.palette.surfaceElevated,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (ctx) {
          final palette = ctx.palette;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Select Host Display',
                    style: TextStyle(
                      color: palette.textPrimary,
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ..._monitors.map((mon) {
                    final int idx = (mon['index'] as num?)?.toInt() ?? 1;
                    final int w = (mon['width'] as num?)?.toInt() ?? 0;
                    final int h = (mon['height'] as num?)?.toInt() ?? 0;
                    final String res =
                        (w > 0 && h > 0) ? '$w×$h' : 'Active Display';
                    final bool selected = idx == _activeMonitorIdx;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        Icons.desktop_windows_rounded,
                        color:
                            selected ? palette.primary : palette.textSecondary,
                      ),
                      title: Text(
                        'Display $idx',
                        style: TextStyle(
                          color: palette.textPrimary,
                          fontWeight:
                              selected ? FontWeight.w800 : FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        res,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          color: palette.textSecondary,
                        ),
                      ),
                      trailing: selected
                          ? Icon(
                              Icons.check_circle_rounded,
                              color: palette.primary,
                            )
                          : null,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _zoomTransform = Matrix4.identity();
                        setState(() => _activeMonitorIdx = idx);
                        client.requestDisplayEnum(switchMonitorIndex: idx);
                        _negotiateViewportIfReady();
                      },
                    );
                  }),
                ],
              ),
            ),
          );
        },
      );
    } finally {
      if (mounted) _armHudAutoHide();
    }
  }

  Future<void> _showClipboardSheet() async {
    final client = _client;
    if (client == null || !client.isVaultEstablished || !mounted) return;
    _hapticLight();
    _hudAutoHideTimer?.cancel();
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: context.palette.surfaceElevated,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (ctx) {
          final sheetPalette = ctx.palette;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    leading:
                        Icon(Icons.upload_rounded, color: sheetPalette.primary),
                    title: const Text('Push Phone Clipboard -> PC'),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      unawaited(_pushPhoneClipboard());
                    },
                  ),
                  ListTile(
                    leading: Icon(
                      Icons.download_rounded,
                      color: sheetPalette.primary,
                    ),
                    title: const Text('Pull PC Clipboard -> Phone'),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _pullPcClipboard();
                    },
                  ),
                ],
              ),
            ),
          );
        },
      );
    } finally {
      if (mounted) _armHudAutoHide();
    }
  }

  Future<void> _showAudioControlSheet() async {
    final client = _client;
    if (client == null || !client.isVaultEstablished || !mounted) return;
    _hapticLight();
    _hudAutoHideTimer?.cancel();
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: context.palette.surfaceElevated,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (ctx) {
          final palette = ctx.palette;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              child: Wrap(
                spacing: 10,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  ActionChip(
                    avatar: const Icon(Icons.skip_previous_rounded, size: 18),
                    label: const Text('Prev'),
                    onPressed: () {
                      _hapticLight();
                      client.sendAudioCommand('prev');
                    },
                  ),
                  ActionChip(
                    avatar: Icon(
                      Icons.play_arrow_rounded,
                      size: 18,
                      color: palette.primary,
                    ),
                    label: const Text('Play/Pause'),
                    onPressed: () {
                      _hapticLight();
                      client.sendAudioCommand('play_pause');
                    },
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.skip_next_rounded, size: 18),
                    label: const Text('Next'),
                    onPressed: () {
                      _hapticLight();
                      client.sendAudioCommand('next');
                    },
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.volume_down_rounded, size: 18),
                    label: const Text('Vol -'),
                    onPressed: () {
                      _hapticLight();
                      client.sendAudioCommand('volume_down');
                    },
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.volume_off_rounded, size: 18),
                    label: const Text('Mute'),
                    onPressed: () {
                      _hapticLight();
                      client.sendAudioCommand('mute');
                    },
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.volume_up_rounded, size: 18),
                    label: const Text('Vol +'),
                    onPressed: () {
                      _hapticLight();
                      client.sendAudioCommand('volume_up');
                    },
                  ),
                  ActionChip(
                    avatar: Icon(
                      Icons.lock_rounded,
                      size: 18,
                      color: palette.accent,
                    ),
                    label: const Text('Lock PC'),
                    onPressed: () {
                      _hapticMedium();
                      Navigator.of(ctx).pop();
                      client.sendAudioCommand('lock_pc');
                    },
                  ),
                ],
              ),
            ),
          );
        },
      );
    } finally {
      if (mounted) _armHudAutoHide();
    }
  }

  Widget _buildHeaderOpticPill({
    Key? key,
    required CyberPalette palette,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlighted = false,
  }) {
    final active = highlighted ? palette.primary : palette.textSecondary;
    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(9),
      child: Container(
        constraints: const BoxConstraints(minHeight: 30),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(
          color: highlighted
              ? palette.primary.withValues(alpha: 0.16)
              : (palette.isDaylight
                  ? palette.primary.withValues(alpha: 0.06)
                  : Colors.white.withValues(alpha: 0.07)),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: highlighted
                ? palette.primary.withValues(alpha: 0.45)
                : palette.dividerColor,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: active),
            if (label.isNotEmpty) ...[
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9.5,
                  fontWeight: FontWeight.w800,
                  color: highlighted ? palette.primary : palette.textPrimary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _qualityShortLabel() {
    return switch (_qualityPreset) {
      'low' => 'LOW',
      'balanced' => 'BAL',
      'crisp' => 'CRISP',
      'ultra' => 'ULTRA',
      _ => 'AUTO',
    };
  }

  Widget _buildInteractiveControllerDock(BuildContext context) {
    final double curScale = TouchCoordinateMapper.extractScale(_zoomTransform);
    return ViewportControllerDock(
      isTouchMode: _inputMode == _StreamInputMode.touch,
      isDragMode: _inputMode == _StreamInputMode.drag,
      isTrackpadMode: _inputMode == _StreamInputMode.trackpad,
      showKeyboardBar: _showKeyboardBar,
      videoFit: _videoFit,
      qualityShortLabel: _qualityShortLabel(),
      targetFps: _targetFps,
      monitorsCount: _monitors.length,
      activeMonitorIdx: _activeMonitorIdx,
      isZoomed: curScale > 1.02,
      zoomScale: curScale,
      onResetZoom: _resetZoom,
      handedness: widget.handedness,
      onSelectTouch: () => _selectInputMode(_StreamInputMode.touch),
      onToggleDrag: () => _selectInputMode(
        _inputMode == _StreamInputMode.drag
            ? _StreamInputMode.touch
            : _StreamInputMode.drag,
      ),
      onSelectTrackpad: () => _selectInputMode(_StreamInputMode.trackpad),
      onToggleKeyboardBar: _toggleKeyboardBar,
      onToggleFitMode: _toggleFitMode,
      onCycleQualityPreset: _cycleQualityPreset,
      onCycleTargetFps: _cycleTargetFps,
      onShowMonitorSwitcher: _showMonitorSwitcherSheet,
      onLeftClick: () {
        _hapticLight();
        _sendRelativeMouseClick('left');
        _armHudAutoHide();
      },
      onRightClick: () {
        _hapticLight();
        _sendRelativeMouseClick('right');
        _armHudAutoHide();
      },
      onWinKey: () {
        _hapticLight();
        _sendHotkey(const ['win']);
        _armHudAutoHide();
      },
      onAltTab: () {
        _hapticLight();
        _sendHotkey(const ['alt', 'tab']);
        _armHudAutoHide();
      },
      onWinTab: () {
        _hapticLight();
        _sendHotkey(const ['win', 'tab']);
        _armHudAutoHide();
      },
      onWinD: () {
        _hapticLight();
        _sendHotkey(const ['win', 'd']);
        _armHudAutoHide();
      },
      onEscKey: () {
        _hapticLight();
        _sendKey('esc');
        _armHudAutoHide();
      },
      onShowClipboard: _showClipboardSheet,
      onShowAudio: _showAudioControlSheet,
      onOpenDiagnostics: _openDiagnosticsSheet,
    );
  }
}
