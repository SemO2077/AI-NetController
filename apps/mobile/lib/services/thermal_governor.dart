import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Device Thermal & Battery Hardware Governance Engine
/// ============================================================================
/// Protects mobile SoCs from aggressive thermal throttling, battery degradation,
/// and frame drops during high-frequency encrypted video decompression while
/// preserving smooth FPS steps (`120 -> 60 -> 45 -> 30 -> 15`).
/// ============================================================================

enum ThermalProfile {
  nominal,  // Unthrottled (up to 120 FPS)
  light,    // Warm device, gentle cap (60 FPS)
  fair,     // Moderate thermal pressure (45 FPS)
  severe,   // High thermal pressure (30 FPS)
  critical, // Critical device temperature (15 FPS)
}

class ThermalConfig {
  final int targetFps;
  final double blurSigma;
  final bool enableMeshGradient;
  final bool enablePulsingAnimations;
  final bool forceFlatAcrylic;
  final bool isSnapshotOnlyMode;

  const ThermalConfig({
    required this.targetFps,
    required this.blurSigma,
    required this.enableMeshGradient,
    required this.enablePulsingAnimations,
    required this.forceFlatAcrylic,
    required this.isSnapshotOnlyMode,
  });

  static const nominal = ThermalConfig(
    targetFps: 120,
    blurSigma: 24.0,
    enableMeshGradient: true,
    enablePulsingAnimations: true,
    forceFlatAcrylic: false,
    isSnapshotOnlyMode: false,
  );

  static const light = ThermalConfig(
    targetFps: 60,
    blurSigma: 16.0,
    enableMeshGradient: true,
    enablePulsingAnimations: true,
    forceFlatAcrylic: false,
    isSnapshotOnlyMode: false,
  );

  static const fair = ThermalConfig(
    targetFps: 45,
    blurSigma: 8.0,
    enableMeshGradient: true,
    enablePulsingAnimations: false,
    forceFlatAcrylic: false,
    isSnapshotOnlyMode: false,
  );

  static const severe = ThermalConfig(
    targetFps: 30,
    blurSigma: 4.0,
    enableMeshGradient: false,
    enablePulsingAnimations: false,
    forceFlatAcrylic: true,
    isSnapshotOnlyMode: false,
  );

  static const critical = ThermalConfig(
    targetFps: 15,
    blurSigma: 0.0,
    enableMeshGradient: false,
    enablePulsingAnimations: false,
    forceFlatAcrylic: true,
    isSnapshotOnlyMode: false,
  );

  static const lowBattery = ThermalConfig(
    targetFps: 15,
    blurSigma: 0.0,
    enableMeshGradient: false,
    enablePulsingAnimations: false,
    forceFlatAcrylic: true,
    isSnapshotOnlyMode: true,
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ThermalConfig &&
        other.targetFps == targetFps &&
        other.blurSigma == blurSigma &&
        other.enableMeshGradient == enableMeshGradient &&
        other.enablePulsingAnimations == enablePulsingAnimations &&
        other.forceFlatAcrylic == forceFlatAcrylic &&
        other.isSnapshotOnlyMode == isSnapshotOnlyMode;
  }

  @override
  int get hashCode => Object.hash(
        targetFps,
        blurSigma,
        enableMeshGradient,
        enablePulsingAnimations,
        forceFlatAcrylic,
        isSnapshotOnlyMode,
      );
}

class ThermalGovernor extends ChangeNotifier {
  static final ThermalGovernor instance = ThermalGovernor._internal();
  ThermalGovernor._internal();

  static const EventChannel _thermalEventChannel = EventChannel(
    'com.cst.autonomouslan/thermal',
  );

  StreamSubscription<dynamic>? _platformSub;
  bool _platformStarted = false;

  ThermalProfile _currentProfile = ThermalProfile.nominal;
  int _batteryPercentage = 100;
  bool _isCharging = false;
  String _governorStatusMessage =
      'Operating in Nominal Hardware Profile (up to 120 FPS)';

  ThermalProfile get profile => _currentProfile;
  int get batteryPercentage => _batteryPercentage;
  bool get isCharging => _isCharging;
  bool get isLowBatteryOverride => _batteryPercentage <= 15 && !_isCharging;
  String get statusMessage => _governorStatusMessage;

  /// Binds native Android PowerManager thermal + BatteryManager listeners once.
  void ensureStarted() {
    if (_platformStarted || !Platform.isAndroid) return;
    _platformStarted = true;
    try {
      _platformSub = _thermalEventChannel.receiveBroadcastStream().listen(
        (dynamic event) {
          if (event is Map) {
            final dynamic thermalRaw = event['thermalStatus'];
            final dynamic battRaw = event['batteryPct'];
            final dynamic chargingRaw = event['isCharging'];
            if (battRaw is num && battRaw.isFinite) {
              updateBatteryState(
                percentage: battRaw.toInt(),
                isCharging: chargingRaw == true,
              );
            }
            if (thermalRaw is num && thermalRaw.isFinite) {
              updateThermalState(thermalRaw.toInt());
            }
          }
        },
        onError: (_) {},
      );
    } on MissingPluginException {
      // Headless / test environment
    } catch (_) {}
  }

  ThermalConfig get currentConfig {
    if (isLowBatteryOverride) {
      return ThermalConfig.lowBattery;
    }

    switch (_currentProfile) {
      case ThermalProfile.nominal:
        return ThermalConfig.nominal;
      case ThermalProfile.light:
        return ThermalConfig.light;
      case ThermalProfile.fair:
        return ThermalConfig.fair;
      case ThermalProfile.severe:
        return ThermalConfig.severe;
      case ThermalProfile.critical:
        return ThermalConfig.critical;
    }
  }

  void _refreshStatusMessage() {
    if (isLowBatteryOverride) {
      _governorStatusMessage =
          'Low Battery (<15%): Stream collapsed to On-Demand Snapshot Mode';
    } else {
      _governorStatusMessage = _statusForProfile(_currentProfile);
    }
  }

  /// Ingests system thermal state updates from Android `PowerManager`:
  /// `0=NONE, 1=LIGHT, 2=MODERATE, 3=SEVERE, >=4=CRITICAL/EMERGENCY`.
  void updateThermalState(int thermalIndex) {
    final ThermalProfile newProfile;
    if (thermalIndex <= 0) {
      newProfile = ThermalProfile.nominal;
    } else if (thermalIndex == 1) {
      newProfile = ThermalProfile.light;
    } else if (thermalIndex == 2) {
      newProfile = ThermalProfile.fair;
    } else if (thermalIndex == 3) {
      newProfile = ThermalProfile.severe;
    } else {
      newProfile = ThermalProfile.critical;
    }

    if (newProfile != _currentProfile) {
      _currentProfile = newProfile;
      _refreshStatusMessage();
      notifyListeners();
    }
  }

  /// Updates battery state.
  void updateBatteryState({required int percentage, required bool isCharging}) {
    final int clamped = percentage.clamp(0, 100);
    final bool changed =
        (_batteryPercentage != clamped) || (_isCharging != isCharging);
    _batteryPercentage = clamped;
    _isCharging = isCharging;
    _refreshStatusMessage();

    if (changed) {
      notifyListeners();
    }
  }

  static String _statusForProfile(ThermalProfile profile) {
    switch (profile) {
      case ThermalProfile.nominal:
        return 'Nominal: Full Hardware Pipeline Active (up to 120 FPS)';
      case ThermalProfile.light:
        return 'Light: Gentle Thermal Cap (60 FPS)';
      case ThermalProfile.fair:
        return 'Fair: Thermal Throttling Activated (45 FPS, Sigma 8)';
      case ThermalProfile.severe:
        return 'Severe: Thermal Protection Active (30 FPS)';
      case ThermalProfile.critical:
        return 'Critical: GPU Throttling Active (15 FPS, Flat Acrylic)';
    }
  }

  /// Manually force a profile for testing / benchmarking.
  void forceProfile(ThermalProfile profile) {
    _currentProfile = profile;
    _refreshStatusMessage();
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_platformSub?.cancel());
    _platformSub = null;
    super.dispose();
  }
}
