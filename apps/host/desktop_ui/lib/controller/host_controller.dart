import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/daemon_api.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';

typedef DaemonApiFactory = DaemonApi Function(Uri baseUri);

/// Central state controller for the Flutter Windows control panel.
///
/// Orchestrates periodic telemetry/HITL polling, PIN TTL countdown tracking,
/// security toggles, verified self-update progress, and minimal UI settings
/// purely against [DaemonApi].
class HostController extends ChangeNotifier {
  HostController({
    required this._api,
    DaemonApiFactory? apiFactory,
    DateTime Function()? clock,
    this._pollInterval = const Duration(seconds: 2),
    AppThemeMode initialThemeMode = AppThemeMode.dark,
    CyberAccentPreset initialAccent = CyberAccentPreset.cyan,
    DesktopRimStyle initialRimStyle = DesktopRimStyle.chromatic,
    DesktopCornerStyle initialCornerStyle = DesktopCornerStyle.squircle,
    DesktopBackdropMode initialBackdropMode = DesktopBackdropMode.caustics,
    bool autoStart = true,
  })  : _apiFactory = apiFactory ?? ((uri) => HttpDaemonApi(baseUri: uri)),
        _clock = clock ?? DateTime.now,
        _themeMode = initialThemeMode,
        _accentPreset = initialAccent,
        _rimStyle = initialRimStyle,
        _cornerStyle = initialCornerStyle,
        _backdropMode = initialBackdropMode {
    if (autoStart) {
      start();
    }
  }

  static const int defaultPinTtlSeconds = 900;
  static const int maxHistorySamples = 30;

  DaemonApi _api;
  final DaemonApiFactory _apiFactory;
  final DateTime Function() _clock;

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

  DaemonState _daemon = const DaemonState();
  SetupInfo? _setup;
  UpdateStatus? _updateStatus;
  UpdateExecuteResult? _lastUpdateResult;
  List<PendingApproval> _pendingApprovals = const [];
  final Set<String> _resolvedApprovalIds = <String>{};

  bool _connected = false;
  bool _initialLoading = true;
  String? _connectionError;
  String? _actionMessage;
  bool _actionIsError = false;

  bool _busyAction = false;
  bool _checkingUpdates = false;
  bool _applyingUpdate = false;
  bool _rotatingPin = false;
  bool _rollbackDismissed = false;

  String _trackedPin = '';
  int? _localPinSeenEpoch;

  final List<double> _fpsHistory = <double>[];
  final List<double> _cpuHistory = <double>[];
  final List<double> _ramHistory = <double>[];
  List<double> _fpsHistoryView = const <double>[];
  List<double> _cpuHistoryView = const <double>[];
  List<double> _ramHistoryView = const <double>[];

  /// Fine-grained notifiers to isolate theme, 1s PIN countdown, and telemetry
  /// updates from rebuilding the entire widget tree.
  final ValueNotifier<int> themeRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> pinClockRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> telemetryRevision = ValueNotifier<int>(0);

  // --- Read-only view ---

  Uri get controlBaseUri => _api.baseUri;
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

  bool get busyAction => _busyAction;
  bool get checkingUpdates => _checkingUpdates;
  bool get applyingUpdate => _applyingUpdate;
  bool get rotatingPin => _rotatingPin;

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
  String get activePairUri {
    final fromSetup = _setup?.ainetPairUri ?? '';
    if (fromSetup.isNotEmpty) {
      // Keep URI PIN synced if PIN was rotated after /api/setup/info loaded.
      final pin = activePin;
      if (pin.isNotEmpty && !fromSetup.contains('pin=$pin')) {
        return _buildPairUri(pin: pin);
      }
      return fromSetup;
    }
    return _buildPairUri(pin: activePin);
  }

  String _buildPairUri({required String pin}) {
    final host = _daemon.localIp.isNotEmpty
        ? _daemon.localIp
        : (_setup?.localIp ?? '127.0.0.1');
    final port = _daemon.port;
    final proto = _daemon.requireTls ? 'wss' : 'ws';
    final pinQuery = pin.isNotEmpty ? '&pin=$pin' : '';
    return 'ainet://pair?proto=$proto&host=$host&port=$port$pinQuery';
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
    _safeNotify();
  }

  void clearActionMessage() {
    _actionMessage = null;
    _actionIsError = false;
    _safeNotify();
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
    if (_disposed || _pollInFlight) return;
    _pollInFlight = true;
    try {
      final state = await _api.getDaemonState();
      if (_disposed) return;
      _applyDaemonState(state);
      _connected = true;
      _connectionError = null;
      _initialLoading = false;

      if (includeSetup || _setup == null) {
        try {
          final info = await _api.getSetupInfo();
          if (!_disposed) {
            _setup = info;
            _syncTrackedPin(activePin);
          }
        } catch (_) {
          // Non-fatal: pairing card can still build ainet:// URI from daemon state.
        }
      }

      try {
        final approvals = await _api.getPendingApprovals();
        if (!_disposed) {
          final now = nowEpochSeconds;
          _pendingApprovals = approvals
              .where(
                (a) =>
                    !_resolvedApprovalIds.contains(a.approvalId) &&
                    a.deadline > now,
              )
              .toList(growable: false);
        }
      } catch (_) {
        // Non-fatal: HITL endpoint might be temporarily unavailable.
      }

      if (effectiveUpdateState?.inFlight ?? false) {
        await refreshUpdateStatus(silent: true);
      }
    } catch (e) {
      if (_disposed) return;
      _connected = false;
      _initialLoading = false;
      _connectionError = e is DaemonApiException ? e.message : e.toString();
    } finally {
      _pollInFlight = false;
      _safeNotify();
    }
  }

  void _applyDaemonState(DaemonState state) {
    final prevRolledBack = _daemon.updateState?.rolledBack ?? false;
    _daemon = state;
    if ((state.updateState?.rolledBack ?? false) && !prevRolledBack) {
      _rollbackDismissed = false;
    }
    _syncTrackedPin(state.pairingPin);
    _appendSample(_fpsHistory, state.captureFps);
    _appendSample(_cpuHistory, state.cpuPercent);
    _appendSample(_ramHistory, state.ramPercent);
    _fpsHistoryView = List<double>.unmodifiable(_fpsHistory);
    _cpuHistoryView = List<double>.unmodifiable(_cpuHistory);
    _ramHistoryView = List<double>.unmodifiable(_ramHistory);
    telemetryRevision.value++;
    pinClockRevision.value++;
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
    }
  }

  void _appendSample(List<double> buf, double value) {
    buf.add(value);
    if (buf.length > maxHistorySamples) {
      buf.removeAt(0);
    }
  }

  // --- Daemon Actions ---

  Future<bool> sendAction(
    String action, {
    Map<String, Object?> payload = const {},
    String? successMessage,
  }) async {
    if (_disposed) return false;
    _busyAction = true;
    _safeNotify();
    try {
      final updated = await _api.sendDaemonAction(action, payload);
      if (_disposed) return false;
      _applyDaemonState(updated);
      _connected = true;
      _connectionError = null;
      if (successMessage != null) {
        _actionMessage = successMessage;
        _actionIsError = false;
      }
      return true;
    } catch (e) {
      if (_disposed) return false;
      _actionMessage = e is DaemonApiException ? e.message : e.toString();
      _actionIsError = true;
      return false;
    } finally {
      _busyAction = false;
      _safeNotify();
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
    _rotatingPin = true;
    _safeNotify();
    try {
      final updated = await _api.sendDaemonAction('rotate_pin');
      if (_disposed) return;
      _trackedPin = '';
      _localPinSeenEpoch = nowEpochSeconds;
      _applyDaemonState(updated);
      try {
        _setup = await _api.getSetupInfo();
      } catch (_) {}
      _actionMessage = '6-digit pairing PIN rotated.';
      _actionIsError = false;
    } catch (e) {
      if (_disposed) return;
      _actionMessage = e is DaemonApiException ? e.message : e.toString();
      _actionIsError = true;
    } finally {
      _rotatingPin = false;
      _safeNotify();
    }
  }

  Future<void> setTargetFps(int fps) => sendAction(
        'set_target_fps',
        payload: <String, Object?>{'fps': fps},
        successMessage: 'Target capture rate updated to $fps FPS.',
      );

  Future<void> updateDaemonPort(int port) => sendAction(
        'update_port',
        payload: <String, Object?>{'port': port},
        successMessage: 'Daemon port updated to $port (restart daemon to apply).',
      );

  Future<void> clearLogs() => sendAction(
        'clear_logs',
        successMessage: 'Daemon log cleared.',
      );

  // --- HITL Approvals ---

  Future<bool> resolveApproval(
    String approvalId, {
    required bool approved,
  }) async {
    if (_disposed) return false;
    _resolvedApprovalIds.add(approvalId);
    _pendingApprovals = _pendingApprovals
        .where((a) => a.approvalId != approvalId)
        .toList(growable: false);
    _safeNotify();

    try {
      final ok = await _api.resolveApproval(approvalId, approved: approved);
      if (_disposed) return false;
      _actionMessage = approved
          ? 'Approved command ($approvalId).'
          : 'Denied command ($approvalId).';
      _actionIsError = false;
      unawaited(pollTick());
      return ok;
    } catch (e) {
      if (_disposed) return false;
      _actionMessage = e is DaemonApiException ? e.message : e.toString();
      _actionIsError = true;
      _safeNotify();
      return false;
    }
  }

  // --- Update Manager ---

  Future<void> refreshUpdateStatus({bool silent = false}) async {
    if (_disposed) return;
    if (!silent) {
      _checkingUpdates = true;
      _safeNotify();
    }
    try {
      final status = await _api.getUpdateStatus();
      if (_disposed) return;
      _updateStatus = status;
      if (status.state?.rolledBack ?? false) {
        _rollbackDismissed = false;
      }
    } catch (e) {
      if (!silent && !_disposed) {
        _actionMessage = e is DaemonApiException ? e.message : e.toString();
        _actionIsError = true;
      }
    } finally {
      if (!silent) {
        _checkingUpdates = false;
      }
      _safeNotify();
    }
  }

  Future<void> checkForUpdates() async {
    if (_disposed || _checkingUpdates) return;
    _checkingUpdates = true;
    _safeNotify();
    try {
      final status = await _api.checkForUpdates();
      if (_disposed) return;
      _updateStatus = status;
      if (status.remoteCheckError != null &&
          status.remoteCheckError!.isNotEmpty) {
        _actionMessage = 'Update check warning: ${status.remoteCheckError}';
        _actionIsError = true;
      } else {
        _actionMessage = status.updateAvailable
            ? 'Update available: ${status.latestTag}'
            : 'Host Agent is up to date (${status.latestTag}).';
        _actionIsError = false;
      }
    } catch (e) {
      if (_disposed) return;
      _actionMessage = e is DaemonApiException ? e.message : e.toString();
      _actionIsError = true;
    } finally {
      _checkingUpdates = false;
      _safeNotify();
    }
  }

  Future<void> applyHostUpdate({bool force = false}) async {
    if (_disposed || _applyingUpdate) return;
    _applyingUpdate = true;
    _safeNotify();
    try {
      final result = await _api.executeUpdate(
        componentId: 'cst-host-agent',
        force: force,
      );
      if (_disposed) return;
      _lastUpdateResult = result;
      if (result.state?.rolledBack ?? false) {
        _rollbackDismissed = false;
      }
      if (result.success) {
        _actionMessage = 'Update status: ${result.updateStatus}';
        _actionIsError = false;
      } else {
        _actionMessage = result.error ?? 'Update failed (${result.updateStatus})';
        _actionIsError = true;
      }
      await refreshUpdateStatus(silent: true);
    } catch (e) {
      if (_disposed) return;
      _actionMessage = e is DaemonApiException ? e.message : e.toString();
      _actionIsError = true;
    } finally {
      _applyingUpdate = false;
      _safeNotify();
    }
  }

  // --- Tray-Free Minimal Settings ---

  void setThemeMode(AppThemeMode mode) {
    if (_themeMode == mode) return;
    _themeMode = mode;
    _activeAtmosphereId = '';
    themeRevision.value++;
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
    _safeNotify();
  }

  void setRimStyle(DesktopRimStyle style) {
    if (_rimStyle == style) return;
    _rimStyle = style;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _safeNotify();
  }

  void setCornerStyle(DesktopCornerStyle style) {
    if (_cornerStyle == style) return;
    _cornerStyle = style;
    _activeAtmosphereId = '';
    themeRevision.value++;
    _safeNotify();
  }

  void setBackdropMode(DesktopBackdropMode mode) {
    if (_backdropMode == mode) return;
    _backdropMode = mode;
    _activeAtmosphereId = '';
    themeRevision.value++;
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
    _safeNotify();
  }

  Future<void> reconnectEndpoint(Uri newBaseUri) async {
    if (_disposed) return;
    final oldApi = _api;
    _api = _apiFactory(newBaseUri);
    oldApi.dispose();
    _setup = null;
    _updateStatus = null;
    _lastUpdateResult = null;
    _pendingApprovals = const [];
    _resolvedApprovalIds.clear();
    _connected = false;
    _connectionError = null;
    _initialLoading = true;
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
    _api.dispose();
    super.dispose();
  }
}
