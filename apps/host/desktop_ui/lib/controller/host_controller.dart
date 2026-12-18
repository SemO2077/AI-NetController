import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../api/daemon_api.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';
import 'host_preferences.dart';

typedef DaemonApiFactory = DaemonApi Function(Uri baseUri);
typedef DaemonApiTokenFactory = DaemonApi Function(
  Uri baseUri, {
  String? controlToken,
});

/// Fixed-capacity ring buffer for telemetry sparklines with zero per-tick
/// list shifting or `List.unmodifiable` copies.
class _DoubleRingBuffer {
  _DoubleRingBuffer(this.capacity) : _data = List<double>.filled(capacity, 0);

  final int capacity;
  final List<double> _data;
  int _head = 0;
  int _length = 0;

  int get length => _length;

  void add(double value) {
    if (_length < capacity) {
      _data[_length] = value;
      _length++;
    } else {
      _data[_head] = value;
      _head = (_head + 1) % capacity;
    }
  }

  double operator [](int index) => _data[(_head + index) % capacity];

  void clear() {
    _head = 0;
    _length = 0;
  }

  List<double> snapshot() => List<double>.generate(
        _length,
        (i) => _data[(_head + i) % capacity],
        growable: false,
      );
}

class _RingBufferView extends ListBase<double> {
  _RingBufferView(this._buffer);
  final _DoubleRingBuffer _buffer;

  @override
  int get length => _buffer.length;

  @override
  set length(int newLength) =>
      throw UnsupportedError('Sparkline ring buffer view is read-only');

  @override
  double operator [](int index) => _buffer[index];

  @override
  void operator []=(int index, double value) =>
      throw UnsupportedError('Sparkline ring buffer view is read-only');
}

/// Central state controller for the Flutter Windows control panel.
///
/// Orchestrates periodic telemetry/HITL polling, PIN TTL countdown tracking,
/// stream & display controls, security toggles, verified self-update progress,
/// and persisted UI settings purely against [DaemonApi].
class HostController extends ChangeNotifier {
  HostController({
    required this._api,
    DaemonApiFactory? apiFactory,
    DaemonApiTokenFactory? apiTokenFactory,
    String? initialControlToken,
    this._prefsStore,
    DateTime Function()? clock,
    this._daemonLauncher,
    this._pollInterval = const Duration(seconds: 2),
    AppThemeMode initialThemeMode = AppThemeMode.dark,
    CyberAccentPreset initialAccent = CyberAccentPreset.cyan,
    DesktopRimStyle initialRimStyle = DesktopRimStyle.chromatic,
    DesktopCornerStyle initialCornerStyle = DesktopCornerStyle.squircle,
    DesktopBackdropMode initialBackdropMode = DesktopBackdropMode.caustics,
    bool autoStart = true,
  })  : _apiTokenFactory = apiTokenFactory ??
            (apiFactory != null
                ? ((uri, {controlToken}) => apiFactory(uri))
                : ((uri, {controlToken}) => HttpDaemonApi(
                      baseUri: uri,
                      controlToken: controlToken,
                    ))),
        _controlToken = initialControlToken,
        _clock = clock ?? DateTime.now,
        _themeMode = initialThemeMode,
        _accentPreset = initialAccent,
        _rimStyle = initialRimStyle,
        _cornerStyle = initialCornerStyle,
        _backdropMode = initialBackdropMode {
    _fpsHistoryView = _RingBufferView(_fpsHistory);
    _cpuHistoryView = _RingBufferView(_cpuHistory);
    _ramHistoryView = _RingBufferView(_ramHistory);
    if (autoStart) {
      start();
    }
  }

  static const int defaultPinTtlSeconds = 900;
  static const int maxHistorySamples = 30;
  static const int maxResolvedApprovalIds = 200;

  DaemonApi _api;
  final DaemonApiTokenFactory _apiTokenFactory;
  final HostPreferencesStore? _prefsStore;
  final DateTime Function() _clock;
  final Future<String?> Function()? _daemonLauncher;

  String? _controlToken;
  Duration _pollInterval;
  AppThemeMode _themeMode;
  CyberAccentPreset _accentPreset;
  DesktopRimStyle _rimStyle;
  DesktopCornerStyle _cornerStyle;
  DesktopBackdropMode _backdropMode;
  String _activeAtmosphereId = 'neon_cyber';

  Timer? _pollTimer;
  Timer? _clockTimer;
  bool _disposed = false;
  bool _pollInFlight = false;
  int _pollInFlightGen = 0;
  int _endpointGeneration = 0;

  DaemonState _daemon = const DaemonState();
  SetupInfo? _setup;
  UpdateStatus? _updateStatus;
  UpdateExecuteResult? _lastUpdateResult;
  List<PendingApproval> _pendingApprovals = const [];
  final LinkedHashSet<String> _resolvedApprovalIds = LinkedHashSet<String>();

  bool _connected = false;
  bool _initialLoading = true;
  String? _connectionError;
  String? _actionMessage;
  bool _actionIsError = false;
  int _toastSequence = 0;

  bool _busyAction = false;
  bool _checkingUpdates = false;
  bool _applyingUpdate = false;
  bool _rotatingPin = false;
  bool _startingDaemon = false;
  bool _rollbackDismissed = false;

  String _trackedPin = '';
  int? _localPinSeenEpoch;

  final _DoubleRingBuffer _fpsHistory = _DoubleRingBuffer(maxHistorySamples);
  final _DoubleRingBuffer _cpuHistory = _DoubleRingBuffer(maxHistorySamples);
  final _DoubleRingBuffer _ramHistory = _DoubleRingBuffer(maxHistorySamples);
  late final List<double> _fpsHistoryView;
  late final List<double> _cpuHistoryView;
  late final List<double> _ramHistoryView;

  /// Fine-grained notifiers to isolate rebuilds per domain/tab instead of
  /// rebuilding all mounted `IndexedStack` screens on every poll.
  final ValueNotifier<int> themeRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> pinClockRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> telemetryRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> streamRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> connectionRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> securityRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> updateRevision = ValueNotifier<int>(0);

  // --- Read-only view ---

  Uri get controlBaseUri => _api.baseUri;
  String? get controlToken => _controlToken;
  Duration get pollInterval => _pollInterval;
  AppThemeMode get themeMode => _themeMode;
  CyberAccentPreset get accentPreset => _accentPreset;
  DesktopRimStyle get rimStyle => _rimStyle;
  DesktopCornerStyle get cornerStyle => _cornerStyle;
  DesktopBackdropMode get backdropMode => _backdropMode;
  String get activeAtmosphereId => _activeAtmosphereId;

  CyberPalette get palette => CyberPalette.fromPreset(
        _accentPreset,
        themeMode: _themeMode,
        rimStyle: _rimStyle,
        cornerStyle: _cornerStyle,
      );

  DaemonState get daemon => _daemon;
  SetupInfo? get setup => _setup;
  UpdateStatus? get updateStatus => _updateStatus;
  UpdateExecuteResult? get lastUpdateResult => _lastUpdateResult;
  List<PendingApproval> get pendingApprovals => _pendingApprovals;

  bool get connected => _connected;
  bool get initialLoading => _initialLoading;
  String? get connectionError => _connectionError;
  String? get actionMessage => _actionMessage;
  bool get actionIsError => _actionIsError;
  int get toastSequence => _toastSequence;

  bool get busyAction => _busyAction;
  bool get checkingUpdates => _checkingUpdates;
  bool get applyingUpdate => _applyingUpdate;
  bool get rotatingPin => _rotatingPin;
  bool get startingDaemon => _startingDaemon;

  List<double> get fpsHistory => _fpsHistoryView;
  List<double> get cpuHistory => _cpuHistoryView;
  List<double> get ramHistory => _ramHistoryView;

  int get nowEpochSeconds => _clock().millisecondsSinceEpoch ~/ 1000;

  /// Effective pairing PIN from daemon state or setup info.
  String get activePin {
    if (_daemon.pairingPin.isNotEmpty) return _daemon.pairingPin;
    return _setup?.pairingPin ?? '';
  }

  /// Effective `ainet://pair?...` URI encoded in the QR card.
  /// Always preserves `&fp=<tlsFingerprint>` (and other setup query params)
  /// across PIN rotations.
  String get activePairUri {
    final pin = activePin;
    final fromSetup = _setup?.ainetPairUri ?? '';
    if (fromSetup.isNotEmpty) {
      final parsed = Uri.tryParse(fromSetup);
      if (parsed != null && parsed.hasQuery) {
        final params = Map<String, String>.from(parsed.queryParameters);
        var changed = false;
        if (pin.isNotEmpty && params['pin'] != pin) {
          params['pin'] = pin;
          changed = true;
        }
        final fp = _daemon.tlsFingerprint;
        if (_daemon.requireTls &&
            fp != null &&
            fp.isNotEmpty &&
            (params['fp'] == null || params['fp']!.isEmpty)) {
          params['fp'] = fp;
          changed = true;
        }
        if (changed) {
          return _formatPairUri(params);
        }
      } else if (pin.isNotEmpty && !fromSetup.contains('pin=$pin')) {
        return _buildPairUri(pin: pin);
      }
      return fromSetup;
    }
    return _buildPairUri(pin: pin);
  }

  String _buildPairUri({required String pin}) {
    final host = _daemon.localIp.isNotEmpty
        ? _daemon.localIp
        : (_setup?.localIp ?? '127.0.0.1');
    final port = _daemon.port;
    final proto = _daemon.requireTls ? 'wss' : 'ws';
    final params = <String, String>{
      'proto': proto,
      'host': host,
      'port': '$port',
      if (pin.isNotEmpty) 'pin': pin,
      if (_daemon.requireTls &&
          _daemon.tlsFingerprint != null &&
          _daemon.tlsFingerprint!.isNotEmpty)
        'fp': _daemon.tlsFingerprint!,
    };
    return _formatPairUri(params);
  }

  String _formatPairUri(Map<String, String> params) {
    final query = params.entries
        .map((e) => '${Uri.encodeQueryComponent(e.key)}=${_encodePairVal(e.key, e.value)}')
        .join('&');
    return 'ainet://pair?$query';
  }

  String _encodePairVal(String key, String value) {
    // Keep readable IPv4/colon fingerprints (`fp=AB:CD:...`) unescaped where
    // safe while escaping spaces, &, =, etc.
    if (key == 'fp') {
      return value.replaceAll(' ', '');
    }
    return Uri.encodeQueryComponent(value);
  }

  int get pinTtlSeconds =>
      (_daemon.pinTtlSeconds != null && _daemon.pinTtlSeconds! > 0)
          ? _daemon.pinTtlSeconds!
          : defaultPinTtlSeconds;

  int get pinSecondsRemaining {
    if (activePin.isEmpty) return 0;
    final issued = _daemon.pinIssuedAt ?? _localPinSeenEpoch;
    if (issued == null) return pinTtlSeconds;
    final remaining = (issued + pinTtlSeconds) - nowEpochSeconds;
    return remaining < 0 ? 0 : remaining;
  }

  double get pinTtlFraction {
    if (activePin.isEmpty || pinTtlSeconds <= 0) return 0;
    return (pinSecondsRemaining / pinTtlSeconds).clamp(0.0, 1.0);
  }

  AgentUpdateState? get effectiveUpdateState =>
      _daemon.updateState ?? _lastUpdateResult?.state ?? _updateStatus?.state;

  bool get showRollbackBanner =>
      (effectiveUpdateState?.rolledBack ?? false) && !_rollbackDismissed;

  void dismissRollbackBanner() {
    _rollbackDismissed = true;
    updateRevision.value++;
    _safeNotify();
  }

  void _setToast(String message, {bool isError = false}) {
    _actionMessage = message;
    _actionIsError = isError;
    _toastSequence++;
    connectionRevision.value++;
  }

  void clearActionMessage() {
    _actionMessage = null;
    _actionIsError = false;
    connectionRevision.value++;
    _safeNotify();
  }

  void _rememberResolvedApproval(String approvalId) {
    _resolvedApprovalIds.remove(approvalId);
    _resolvedApprovalIds.add(approvalId);
    while (_resolvedApprovalIds.length > maxResolvedApprovalIds) {
      _resolvedApprovalIds.remove(_resolvedApprovalIds.first);
    }
  }

  // --- Lifecycle & Polling ---

  void start() {
    if (_disposed) return;
    _pollTimer?.cancel();
    _clockTimer?.cancel();
    _pollTimer = Timer.periodic(_pollInterval, (_) {
      unawaited(pollTick());
    });
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed) return;
      final hasTickingPin = activePin.isNotEmpty;
      final hasApprovals = _pendingApprovals.isNotEmpty;
      bool approvalsChanged = false;
      if (hasApprovals) {
        final now = nowEpochSeconds;
        final prevLen = _pendingApprovals.length;
        _pendingApprovals = _pendingApprovals
            .where((a) => a.deadline > now)
            .toList(growable: false);
        approvalsChanged = _pendingApprovals.length != prevLen;
      }
      if (hasTickingPin) {
        pinClockRevision.value++;
      }
      if (approvalsChanged) {
        securityRevision.value++;
        _safeNotify();
      }
    });
    unawaited(refreshAll());
  }

  Future<void> refreshAll() async {
    await Future.wait<void>(<Future<void>>[
      pollTick(includeSetup: true),
      refreshUpdateStatus(silent: true),
    ]);
  }

  Future<void> pollTick({bool includeSetup = false}) async {
    if (_disposed) return;
    final gen = _endpointGeneration;
    if (_pollInFlight && _pollInFlightGen == gen) return;
    _pollInFlight = true;
    _pollInFlightGen = gen;
    try {
      final state = await _api.getDaemonState();
      if (_disposed || gen != _endpointGeneration) return;
      _applyDaemonState(state);
      final wasConnected = _connected;
      final hadErr = _connectionError != null;
      _connected = true;
      _connectionError = null;
      _initialLoading = false;
      if (!wasConnected || hadErr) {
        connectionRevision.value++;
      }

      if (includeSetup || _setup == null) {
        try {
          final info = await _api.getSetupInfo();
          if (!_disposed && gen == _endpointGeneration) {
            _setup = info;
            _syncTrackedPin(activePin);
            pinClockRevision.value++;
          }
        } catch (_) {
          // Non-fatal: pairing card can still build ainet:// URI from daemon state.
        }
      }

      // Prefer approvals folded directly into GET /api/daemon/state (1 req/tick).
      // Only call /api/hitl/pending when talking to an older daemon that omits it.
      if (state.pendingApprovals != null) {
        _applyPendingApprovals(state.pendingApprovals!);
      } else {
        try {
          final approvals = await _api.getPendingApprovals();
          if (!_disposed && gen == _endpointGeneration) {
            _applyPendingApprovals(approvals);
          }
        } catch (_) {
          // Non-fatal: HITL endpoint might be temporarily unavailable.
        }
      }

      if (gen == _endpointGeneration &&
          (effectiveUpdateState?.inFlight ?? false)) {
        await refreshUpdateStatus(silent: true);
      }
    } catch (e) {
      if (_disposed || gen != _endpointGeneration) return;
      _connected = false;
      _initialLoading = false;
      _connectionError = e is DaemonApiException ? e.message : e.toString();
      connectionRevision.value++;
    } finally {
      if (_pollInFlightGen == gen) {
        _pollInFlight = false;
      }
      if (!_disposed && gen == _endpointGeneration) {
        _safeNotify();
      }
    }
  }

  void _applyPendingApprovals(List<PendingApproval> approvals) {
    final now = nowEpochSeconds;
    final filtered = approvals
        .where(
          (a) =>
              !_resolvedApprovalIds.contains(a.approvalId) &&
              a.deadline > now,
        )
        .toList(growable: false);
    final changed = filtered.length != _pendingApprovals.length ||
        !_sameApprovalIds(filtered, _pendingApprovals);
    _pendingApprovals = filtered;
    if (changed) {
      securityRevision.value++;
    }
  }

  bool _sameApprovalIds(List<PendingApproval> a, List<PendingApproval> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i].approvalId != b[i].approvalId) return false;
    }
    return true;
  }

  void _applyDaemonState(DaemonState state) {
    final prev = _daemon;
    final prevRolledBack = prev.updateState?.rolledBack ?? false;
    _daemon = state;
    if ((state.updateState?.rolledBack ?? false) && !prevRolledBack) {
      _rollbackDismissed = false;
      updateRevision.value++;
    }
    if (state.updateState?.state != prev.updateState?.state ||
        state.updateState?.progress != prev.updateState?.progress) {
      updateRevision.value++;
    }
    _syncTrackedPin(state.pairingPin);
    _fpsHistory.add(state.captureFps);
    _cpuHistory.add(state.cpuPercent);
    _ramHistory.add(state.ramPercent);

    telemetryRevision.value++;
    streamRevision.value++;
    pinClockRevision.value++;

    // Bump securityRevision when security posture, clients, or bans change.
    if (state.securityProfile != prev.securityProfile ||
        state.requireHitlApproval != prev.requireHitlApproval ||
        state.viewOnlyMode != prev.viewOnlyMode ||
        state.clipboardSyncAllowed != prev.clipboardSyncAllowed ||
        state.autoBanIntrusion != prev.autoBanIntrusion ||
        state.subnetGeofenceOnly != prev.subnetGeofenceOnly ||
        state.autoLockOnDisconnect != prev.autoLockOnDisconnect ||
        state.fileTransferEnabled != prev.fileTransferEnabled ||
        state.audioControlEnabled != prev.audioControlEnabled ||
        state.blacklistedCount != prev.blacklistedCount ||
        state.blacklistedDevices.length != prev.blacklistedDevices.length ||
        state.connectedClients.length != prev.connectedClients.length) {
      securityRevision.value++;
    }
  }

  void _syncTrackedPin(String pin) {
    if (pin.isEmpty) {
      _trackedPin = '';
      _localPinSeenEpoch = null;
      return;
    }
    if (pin != _trackedPin) {
      _trackedPin = pin;
      _localPinSeenEpoch = _daemon.pinIssuedAt ?? nowEpochSeconds;
    } else if (_daemon.pinIssuedAt != null) {
      _localPinSeenEpoch = _daemon.pinIssuedAt;
    }
  }

  // --- Daemon Actions ---

  Future<bool> sendAction(
    String action, {
    Map<String, Object?> payload = const {},
    String? successMessage,
  }) async {
    if (_disposed) return false;
    final gen = _endpointGeneration;
    _busyAction = true;
    connectionRevision.value++;
    _safeNotify();
    try {
      final updated = await _api.sendDaemonAction(action, payload);
      if (_disposed || gen != _endpointGeneration) return false;
      _applyDaemonState(updated);
      if (updated.pendingApprovals != null) {
        _applyPendingApprovals(updated.pendingApprovals!);
      }
      _connected = true;
      _connectionError = null;
      if (successMessage != null) {
        _setToast(successMessage, isError: false);
      }
      return true;
    } catch (e) {
      if (_disposed || gen != _endpointGeneration) return false;
      _setToast(
        e is DaemonApiException ? e.message : e.toString(),
        isError: true,
      );
      return false;
    } finally {
      if (!_disposed && gen == _endpointGeneration) {
        _busyAction = false;
        connectionRevision.value++;
        _safeNotify();
      }
    }
  }

  Future<void> applySecurityProfile(SecurityProfile profile) => sendAction(
        'apply_security_profile',
        payload: <String, Object?>{'profile': profile.wireId},
        successMessage: 'Applied ${profile.label} security profile.',
      );

  Future<void> togglePause() => sendAction(
        'toggle_pause',
        successMessage:
            _daemon.isPaused ? 'Daemon intake resumed.' : 'Daemon intake paused.',
      );

  Future<void> panicDisconnect() => sendAction(
        'panic_disconnect',
        successMessage: 'Panic disconnect dispatched to all clients.',
      );

  Future<void> rotatePin() async {
    if (_disposed) return;
    final gen = _endpointGeneration;
    _rotatingPin = true;
    pinClockRevision.value++;
    _safeNotify();
    try {
      final updated = await _api.sendDaemonAction('rotate_pin');
      if (_disposed || gen != _endpointGeneration) return;
      _trackedPin = '';
      _localPinSeenEpoch = nowEpochSeconds;
      _applyDaemonState(updated);
      try {
        final info = await _api.getSetupInfo();
        if (!_disposed && gen == _endpointGeneration) {
          _setup = info;
        }
      } catch (_) {}
      _setToast('6-digit pairing PIN rotated.', isError: false);
    } catch (e) {
      if (_disposed || gen != _endpointGeneration) return;
      _setToast(
        e is DaemonApiException ? e.message : e.toString(),
        isError: true,
      );
    } finally {
      if (!_disposed && gen == _endpointGeneration) {
        _rotatingPin = false;
        pinClockRevision.value++;
        _safeNotify();
      }
    }
  }

  Future<void> setTargetFps(int fps) => sendAction(
        'set_target_fps',
        payload: <String, Object?>{'fps': fps},
        successMessage: 'Target capture rate updated to $fps FPS.',
      );

  Future<void> selectMonitor(int monitorIndex) => sendAction(
        'select_monitor',
        payload: <String, Object?>{'monitor': monitorIndex},
        successMessage: 'Switched capture display to Monitor #$monitorIndex.',
      );

  Future<void> setCodecPolicy(String policy) => sendAction(
        'set_codec_policy',
        payload: <String, Object?>{'policy': policy},
        successMessage: 'Codec policy set to ${policy.toUpperCase()}.',
      );

  Future<void> toggleCursorCapture(bool enabled) => sendAction(
        'toggle_cursor_capture',
        payload: <String, Object?>{'enabled': enabled},
        successMessage: enabled
            ? 'Cursor compositing enabled.'
            : 'Cursor compositing disabled.',
      );

  Future<void> forceKeyframe() => sendAction(
        'force_keyframe',
        successMessage: 'Forced IDR keyframe on active stream.',
      );

  Future<void> restartCapture() => sendAction(
        'restart_capture',
        successMessage: 'Capture pipeline restart requested.',
      );

  Future<void> probeEncoders() => sendAction(
        'probe_encoders',
        successMessage: 'Hardware encoder probe completed.',
      );

  Future<void> runDiagnostics() => sendAction(
        'run_diagnostics',
        successMessage: 'Live stream diagnostics completed.',
      );

  Future<void> toggleClientTrust(ConnectedClient client) => sendAction(
        'toggle_client_trust',
        payload: <String, Object?>{
          'clientId': client.id,
          'ip': client.ip ?? '',
        },
        successMessage: client.trusted
            ? 'Removed trust flag from ${client.name}.'
            : 'Marked ${client.name} as trusted.',
      );

  Future<void> toggleClientInput(ConnectedClient client) => sendAction(
        'toggle_client_input',
        payload: <String, Object?>{
          'clientId': client.id,
          'ip': client.ip ?? '',
        },
        successMessage: client.inputEnabled
            ? 'Locked remote input for ${client.name}.'
            : 'Unlocked remote input for ${client.name}.',
      );

  Future<void> disconnectClient(ConnectedClient client) => sendAction(
        'disconnect_client',
        payload: <String, Object?>{
          'clientId': client.id,
          'ip': client.ip ?? '',
        },
        successMessage: 'Disconnected ${client.name}.',
      );

  Future<void> blacklistClient(ConnectedClient client, {String? reason}) =>
      sendAction(
        'blacklist_client',
        payload: <String, Object?>{
          'ip': client.ip ?? '',
          'clientId': client.id,
          'device': client.name,
          'reason': reason ?? 'Blacklisted via Desktop UI',
        },
        successMessage: 'Banned ${client.name}.',
      );

  Future<void> unbanDevice(BlacklistedDevice device) => sendAction(
        'unban_device',
        payload: <String, Object?>{
          'banId': device.id,
          'ip': device.ip,
        },
        successMessage: 'Unbanned ${device.device}.',
      );

  Future<void> clearBlacklist() => sendAction(
        'clear_blacklist',
        successMessage: 'Cleared banned devices list.',
      );

  Future<void> updateDaemonPort(int port) => sendAction(
        'update_port',
        payload: <String, Object?>{'port': port},
        successMessage:
            'Daemon port updated to $port (restart daemon to apply).',
      );

  Future<void> clearLogs() => sendAction(
        'clear_logs',
        successMessage: 'Daemon log cleared.',
      );

  // --- Offline Recovery ---

  /// Searches sibling/installed locations for `ainet_host.exe` and starts it
  /// detached. Returns true if a launch was initiated.
  Future<bool> startLocalDaemon() async {
    if (_disposed || _startingDaemon) return false;
    _startingDaemon = true;
    connectionRevision.value++;
    _safeNotify();
    try {
      String? launchedPath;
      if (_daemonLauncher != null) {
        launchedPath = await _daemonLauncher();
      } else {
        launchedPath = await _defaultStartLocalDaemon();
      }
      if (_disposed) return false;
      if (launchedPath == null) {
        _setToast(
          'Could not locate ainet_host.exe next to this app or in %LOCALAPPDATA%\\Programs\\AI NetController.',
          isError: true,
        );
        return false;
      }
      _setToast('Started local daemon ($launchedPath). Reconnecting...',
          isError: false);
      unawaited(Future<void>.delayed(
        const Duration(milliseconds: 1200),
        () => refreshAll(),
      ));
      return true;
    } catch (e) {
      if (_disposed) return false;
      _setToast('Failed to start daemon: $e', isError: true);
      return false;
    } finally {
      if (!_disposed) {
        _startingDaemon = false;
        connectionRevision.value++;
        _safeNotify();
      }
    }
  }

  static Future<String?> _defaultStartLocalDaemon() async {
    final sep = Platform.pathSeparator;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      '$exeDir${sep}ainet_host.exe',
      '$exeDir$sep..${sep}daemon${sep}build${sep}ainet_host.exe',
    ];
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.isNotEmpty) {
      final installRoot = '$localAppData${sep}Programs${sep}AI NetController';
      candidates.add('$installRoot${sep}ainet_host.exe');
      final currentJson = File('$installRoot${sep}current.json');
      if (await currentJson.exists()) {
        try {
          final parsed = jsonDecode(await currentJson.readAsString());
          if (parsed is Map) {
            final ver = (parsed['version'] ?? parsed['current'])?.toString();
            if (ver != null && ver.isNotEmpty) {
              candidates.insert(
                0,
                '$installRoot${sep}versions$sep$ver${sep}ainet_host.exe',
              );
            }
          }
        } catch (_) {}
      }
    }
    for (final path in candidates) {
      final f = File(path);
      if (await f.exists()) {
        await Process.start(
          f.path,
          const <String>[],
          workingDirectory: f.parent.path,
          mode: ProcessStartMode.detached,
        );
        return f.path;
      }
    }
    return null;
  }

  // --- HITL Approvals ---

  Future<bool> resolveApproval(
    String approvalId, {
    required bool approved,
  }) async {
    if (_disposed) return false;
    final gen = _endpointGeneration;
    _rememberResolvedApproval(approvalId);
    _pendingApprovals = _pendingApprovals
        .where((a) => a.approvalId != approvalId)
        .toList(growable: false);
    securityRevision.value++;
    _safeNotify();

    try {
      final ok = await _api.resolveApproval(approvalId, approved: approved);
      if (_disposed || gen != _endpointGeneration) return false;
      if (!ok) {
        _setToast(
          'Approval $approvalId already expired or resolved on host.',
          isError: true,
        );
      } else {
        _setToast(
          approved
              ? 'Approved command ($approvalId).'
              : 'Denied command ($approvalId).',
          isError: false,
        );
      }
      unawaited(pollTick());
      return ok;
    } catch (e) {
      if (_disposed || gen != _endpointGeneration) return false;
      _setToast(
        e is DaemonApiException ? e.message : e.toString(),
        isError: true,
      );
      _safeNotify();
      return false;
    }
  }

  // --- Update Manager ---

  Future<void> refreshUpdateStatus({bool silent = false}) async {
    if (_disposed) return;
    final gen = _endpointGeneration;
    if (!silent) {
      _checkingUpdates = true;
      updateRevision.value++;
      _safeNotify();
    }
    try {
      final status = await _api.getUpdateStatus();
      if (_disposed || gen != _endpointGeneration) return;
      _updateStatus = status;
      if (status.state?.rolledBack ?? false) {
        _rollbackDismissed = false;
      }
      updateRevision.value++;
    } catch (e) {
      if (!silent && !_disposed && gen == _endpointGeneration) {
        _setToast(
          e is DaemonApiException ? e.message : e.toString(),
          isError: true,
        );
      }
    } finally {
      if (!silent && !_disposed && gen == _endpointGeneration) {
        _checkingUpdates = false;
        updateRevision.value++;
      }
      if (!_disposed && gen == _endpointGeneration) {
        _safeNotify();
      }
    }
  }

  Future<void> checkForUpdates() async {
    if (_disposed || _checkingUpdates) return;
    final gen = _endpointGeneration;
    _checkingUpdates = true;
    updateRevision.value++;
    _safeNotify();
    try {
      final status = await _api.checkForUpdates();
      if (_disposed || gen != _endpointGeneration) return;
      _updateStatus = status;
      if (status.remoteCheckError != null &&
          status.remoteCheckError!.isNotEmpty) {
        _setToast(
          'Update check warning: ${status.remoteCheckError}',
          isError: true,
        );
      } else {
        _setToast(
          status.updateAvailable
              ? 'Update available: ${status.latestTag}'
              : 'Host Agent is up to date (${status.latestTag}).',
          isError: false,
        );
      }
    } catch (e) {
      if (_disposed || gen != _endpointGeneration) return;
      _setToast(
        e is DaemonApiException ? e.message : e.toString(),
        isError: true,
      );
    } finally {
      if (!_disposed && gen == _endpointGeneration) {
        _checkingUpdates = false;
        updateRevision.value++;
        _safeNotify();
      }
    }
  }

  Future<void> applyHostUpdate({bool force = false}) async {
    if (_disposed || _applyingUpdate) return;
    final gen = _endpointGeneration;
    _applyingUpdate = true;
    updateRevision.value++;
    _safeNotify();
    try {
      final result = await _api.executeUpdate(
        componentId: 'cst-host-agent',
        force: force,
      );
      if (_disposed || gen != _endpointGeneration) return;
      _lastUpdateResult = result;
      if (result.state?.rolledBack ?? false) {
        _rollbackDismissed = false;
      }
      if (result.success) {
        _setToast('Update status: ${result.updateStatus}', isError: false);
      } else {
        _setToast(
          result.error ?? 'Update failed (${result.updateStatus})',
          isError: true,
        );
      }
      await refreshUpdateStatus(silent: true);
    } catch (e) {
      if (_disposed || gen != _endpointGeneration) return;
      _setToast(
        e is DaemonApiException ? e.message : e.toString(),
        isError: true,
      );
    } finally {
      if (!_disposed && gen == _endpointGeneration) {
        _applyingUpdate = false;
        updateRevision.value++;
        _safeNotify();
      }
    }
  }

  // --- Persisted UI Settings ---

  void _persistPrefs() {
    final store = _prefsStore;
    if (store == null) return;
    unawaited(
      store.save(
        DesktopUiPreferences(
          themeMode: _themeMode,
          accentPreset: _accentPreset,
          rimStyle: _rimStyle,
          cornerStyle: _cornerStyle,
          backdropMode: _backdropMode,
          pollIntervalSeconds: _pollInterval.inSeconds,
          controlBaseUri: _api.baseUri,
        ),
      ),
    );
  }

  void setThemeMode(AppThemeMode mode) {
    if (_themeMode == mode) return;
    _themeMode = mode;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _persistPrefs();
    _safeNotify();
  }

  void cycleThemeMode() {
    final next = switch (_themeMode) {
      AppThemeMode.dark => AppThemeMode.amoled,
      AppThemeMode.amoled => AppThemeMode.daylight,
      AppThemeMode.daylight => AppThemeMode.dark,
    };
    setThemeMode(next);
  }

  void setAccentPreset(CyberAccentPreset preset) {
    if (_accentPreset == preset) return;
    _accentPreset = preset;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _persistPrefs();
    _safeNotify();
  }

  void setRimStyle(DesktopRimStyle style) {
    if (_rimStyle == style) return;
    _rimStyle = style;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _persistPrefs();
    _safeNotify();
  }

  void setCornerStyle(DesktopCornerStyle style) {
    if (_cornerStyle == style) return;
    _cornerStyle = style;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _persistPrefs();
    _safeNotify();
  }

  void setBackdropMode(DesktopBackdropMode mode) {
    if (_backdropMode == mode) return;
    _backdropMode = mode;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _persistPrefs();
    _safeNotify();
  }

  void applyAtmospherePreset(String id) {
    for (final preset in kDesktopAtmospherePresets) {
      if (preset.id == id) {
        _themeMode = preset.themeMode;
        _accentPreset = preset.accent;
        _rimStyle = preset.rimStyle;
        _cornerStyle = preset.cornerStyle;
        _backdropMode = preset.backdropMode;
        _activeAtmosphereId = preset.id;
        themeRevision.value++;
        _persistPrefs();
        _safeNotify();
        return;
      }
    }
  }

  void setPollInterval(Duration interval) {
    if (_pollInterval == interval) return;
    _pollInterval = interval;
    if (_pollTimer != null) {
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(_pollInterval, (_) {
        unawaited(pollTick());
      });
    }
    _persistPrefs();
    _safeNotify();
  }

  Future<void> reconnectEndpoint(
    Uri newBaseUri, {
    String? controlToken,
  }) async {
    if (_disposed) return;
    _endpointGeneration++;
    _pollInFlight = false;
    if (controlToken != null) {
      _controlToken = controlToken.trim().isEmpty ? null : controlToken.trim();
    }
    final oldApi = _api;
    _api = _apiTokenFactory(newBaseUri, controlToken: _controlToken);
    oldApi.dispose();
    _setup = null;
    _updateStatus = null;
    _lastUpdateResult = null;
    _pendingApprovals = const [];
    _resolvedApprovalIds.clear();
    _fpsHistory.clear();
    _cpuHistory.clear();
    _ramHistory.clear();
    _connected = false;
    _connectionError = null;
    _initialLoading = true;
    _busyAction = false;
    _checkingUpdates = false;
    _applyingUpdate = false;
    _rotatingPin = false;
    connectionRevision.value++;
    telemetryRevision.value++;
    streamRevision.value++;
    securityRevision.value++;
    updateRevision.value++;
    _persistPrefs();
    _safeNotify();
    await refreshAll();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pollTimer?.cancel();
    _clockTimer?.cancel();
    themeRevision.dispose();
    pinClockRevision.dispose();
    telemetryRevision.dispose();
    streamRevision.dispose();
    connectionRevision.dispose();
    securityRevision.dispose();
    updateRevision.dispose();
    _api.dispose();
    super.dispose();
  }
}
