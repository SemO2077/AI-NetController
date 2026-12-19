/// Schema v2 host daemon configuration manager with Windows DPAPI secret sealing,
/// unknown-key preservation, pre-migration backup, UI settings, and host-only HITL secret.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ainet_core/updater.dart' show HostConfigStore;
import 'package:path/path.dart' as p;

import '../native/native_api.dart';

const String kDefaultAppVersion = '0.145.0';
const String kAppVersionLabel = 'Unified Native Daemon';
const String kDpapiPrefix = 'dpapi_v1:';

/// Resolves `%LOCALAPPDATA%\AI NetController` on Windows or `~/.ai_netcontroller` elsewhere.
Directory resolveDefaultAppDataDir({Map<String, String>? environment}) {
  final Map<String, String> env = environment ?? Platform.environment;
  final String? override = env['AINET_CONFIG_DIR'] ?? env['AI_NETCONTROLLER_CONFIG_DIR'];
  if (override != null && override.trim().isNotEmpty) {
    return Directory(override.trim());
  }
  if (Platform.isWindows) {
    final String base = env['LOCALAPPDATA'] ??
        p.join(env['USERPROFILE'] ?? Directory.current.path, 'AppData', 'Local');
    return Directory(p.join(base, 'AI NetController'));
  }
  final String home = env['HOME'] ?? Directory.current.path;
  return Directory(p.join(home, '.ai_netcontroller'));
}

/// Persisted UI settings stored in `ui_settings.json` (matching `apps/web/server.ts`).
class PersistedUiSettings {
  const PersistedUiSettings({
    this.isAutoDiscovery = true,
    this.isHitlEnabled = true,
    this.isBiometricEnabled = false,
    this.isCommandConfirmations = true,
    this.isSystemStateAlerts = true,
  });

  final bool isAutoDiscovery;
  final bool isHitlEnabled;
  final bool isBiometricEnabled;
  final bool isCommandConfirmations;
  final bool isSystemStateAlerts;

  factory PersistedUiSettings.fromJson(Map<String, dynamic> json) {
    return PersistedUiSettings(
      isAutoDiscovery: json['isAutoDiscovery'] is bool
          ? json['isAutoDiscovery'] as bool
          : true,
      isHitlEnabled:
          json['isHitlEnabled'] is bool ? json['isHitlEnabled'] as bool : true,
      isBiometricEnabled: json['isBiometricEnabled'] is bool
          ? json['isBiometricEnabled'] as bool
          : false,
      isCommandConfirmations: json['isCommandConfirmations'] is bool
          ? json['isCommandConfirmations'] as bool
          : true,
      isSystemStateAlerts: json['isSystemStateAlerts'] is bool
          ? json['isSystemStateAlerts'] as bool
          : true,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'isAutoDiscovery': isAutoDiscovery,
        'isHitlEnabled': isHitlEnabled,
        'isBiometricEnabled': isBiometricEnabled,
        'isCommandConfirmations': isCommandConfirmations,
        'isSystemStateAlerts': isSystemStateAlerts,
      };
}

/// Manages `config.json` (Schema v2 + DPAPI sealing), `ui_settings.json`,
/// and the host-only HITL authority secret (never shared with pairing tokens).
class DaemonConfigManager {
  DaemonConfigManager({
    required this.appDataDir,
    required this.nativeApi,
    this.appVersion = kDefaultAppVersion,
    int Function()? nowSec,
    Random? random,
  })  : _nowSec =
            nowSec ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000),
        _random = random ?? Random.secure(),
        _store = HostConfigStore(
          File(p.join(appDataDir.path, 'config.json')),
          appVersion: appVersion,
          nowSec: nowSec,
          random: random,
        ),
        hitlSecret = _generateHexSecret(random ?? Random.secure(), 32);

  final Directory appDataDir;
  final NativeApi nativeApi;
  final String appVersion;
  final int Function() _nowSec;
  final Random _random;
  final HostConfigStore _store;

  /// Host-only HITL approval secret — strictly distinct from `pairing_token`.
  final String hitlSecret;

  Map<String, dynamic>? _cached;
  UnmodifiableMapView<String, dynamic>? _cachedView;
  bool _paused = false;
  bool _viewOnlyMode = false;
  bool _requireAead = true;
  bool _clipboardSyncAllowed = true;
  Set<String> _blacklistSet = const <String>{};
  Set<String> _inputBlockedSet = const <String>{};
  int _revision = 0;
  bool _dpapiDegraded = false;
  String _dpapiWarning = '';
  final Map<String, String> _preservedSealedSecrets = <String, String>{};
  Future<void> _writeQueue = Future<void>.value();

  /// True when persisted DPAPI-sealed secrets could not be unsealed because the
  /// native DLL is unavailable (they are preserved intact on disk).
  bool get dpapiDegraded => _dpapiDegraded;
  String get dpapiWarning => _dpapiWarning;
  final List<void Function(Map<String, dynamic> config)> _listeners =
      <void Function(Map<String, dynamic>)>[];

  static final RegExp _safeTagCharsRe = RegExp(r'[^A-Za-z0-9._-]+');
  static final RegExp _trimEdgePunctRe = RegExp(r'^[._-]+|[._-]+$');

  void _refreshHotCache(Map<String, dynamic> cfg) {
    _cached = cfg;
    _cachedView = UnmodifiableMapView<String, dynamic>(cfg);
    _paused = cfg['paused'] == true;
    _viewOnlyMode = cfg['view_only_mode'] == true;
    _requireAead = cfg['require_aead'] != false;
    _clipboardSyncAllowed = cfg['clipboard_sync_allowed'] != false;
    final Set<String> bl = <String>{};
    final Object? rawBl = cfg['blacklisted_devices'];
    if (rawBl is List) {
      for (final Object? item in rawBl) {
        if (item is String) {
          final String s = item.trim();
          if (s.isNotEmpty) bl.add(s);
        } else if (item is Map) {
          final String s = (item['ip'] ?? '').toString().trim();
          if (s.isNotEmpty) bl.add(s);
        }
      }
    }
    _blacklistSet = Set<String>.unmodifiable(bl);
    final Set<String> ib = <String>{};
    final Object? rawIb = cfg['input_blocked_ids'] ??
        (cfg['_extra'] is Map ? (cfg['_extra'] as Map)['input_blocked_ids'] : null);
    if (rawIb is List) {
      for (final Object? item in rawIb) {
        final String s = item.toString().trim();
        if (s.isNotEmpty) ib.add(s);
      }
    }
    _inputBlockedSet = Set<String>.unmodifiable(ib);
  }

  UnmodifiableMapView<String, dynamic> _ensureView() {
    if (_cachedView != null) return _cachedView!;
    final Map<String, dynamic> loaded = _cached ?? loadOrInitialize();
    if (_cachedView == null) {
      _refreshHotCache(loaded);
    }
    return _cachedView!;
  }

  /// Zero-copy unmodifiable view of the current configuration.
  UnmodifiableMapView<String, dynamic> get currentView => _ensureView();

  bool get paused {
    _ensureView();
    return _paused;
  }

  bool get viewOnlyMode {
    _ensureView();
    return _viewOnlyMode;
  }

  bool get requireAead {
    _ensureView();
    return _requireAead;
  }

  bool get clipboardSyncAllowed {
    _ensureView();
    return _clipboardSyncAllowed;
  }

  Set<String> get blacklistSet {
    _ensureView();
    return _blacklistSet;
  }

  Set<String> get inputBlockedSet {
    _ensureView();
    return _inputBlockedSet;
  }

  bool isIpBlacklisted(String ip) {
    _ensureView();
    return _blacklistSet.contains(ip);
  }

  File get configFile => File(p.join(appDataDir.path, 'config.json'));
  File get uiSettingsFile => File(p.join(appDataDir.path, 'ui_settings.json'));
  File get wolSchedulesFile =>
      File(p.join(appDataDir.path, 'wol_schedules.json'));
  int get revision => _revision;

  static String _generateHexSecret(Random rng, int bytes) {
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < bytes; i++) {
      sb.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  void addListener(void Function(Map<String, dynamic> config) listener) {
    _listeners.add(listener);
  }

  void removeListener(void Function(Map<String, dynamic> config) listener) {
    _listeners.remove(listener);
  }

  void _notifyListeners(Map<String, dynamic> cfg) {
    for (final void Function(Map<String, dynamic>) fn
        in List<void Function(Map<String, dynamic>)>.from(_listeners)) {
      fn(Map<String, dynamic>.from(cfg));
    }
  }

  /// Loads `config.json`, unsealing any `dpapi_v1:` secrets, creating a
  /// `config.json.pre-<ver>.bak` backup on schema/version migration, preserving
  /// unknown keys in `_extra`, and re-sealing secrets if needed.
  Map<String, dynamic> loadOrInitialize() {
    if (configFile.existsSync()) {
      try {
        final Object? decoded = jsonDecode(configFile.readAsStringSync());
        if (decoded is Map) {
          final Map<String, dynamic> rawDisk =
              Map<String, dynamic>.from(decoded);
          final String prevVer = (rawDisk['version'] ?? '').toString().trim();
          final Object? prevSchema = rawDisk['config_schema_version'];
          final bool isMigration =
              prevSchema != HostConfigStore.currentSchemaVersion ||
                  (prevVer.isNotEmpty && prevVer != appVersion);

          if (isMigration) {
            final String safePrev = (prevVer.isEmpty ? 'v1' : prevVer)
                .replaceAll(_safeTagCharsRe, '_')
                .replaceAll(_trimEdgePunctRe, '');
            final String tag = safePrev.isEmpty ? 'v1' : safePrev;
            final File bak = File('${configFile.path}.pre-$tag.bak');
            if (!bak.existsSync()) {
              configFile.copySync(bak.path);
            }
          }

          // Unseal DPAPI-protected fields before schema validation.
          final Map<String, dynamic> unsealed =
              Map<String, dynamic>.from(rawDisk);
          bool hadPlainSecretsOnDisk = false;
          bool preservedAnySealed = false;
          _preservedSealedSecrets.clear();
          _dpapiDegraded = false;
          _dpapiWarning = '';
          for (final String secretKey in const <String>[
            'pairing_token',
            'pairing_pin',
          ]) {
            final Object? val = rawDisk[secretKey];
            if (val is String && val.isNotEmpty) {
              if (val.startsWith(kDpapiPrefix)) {
                final String? plain = nativeApi.dpapiUnseal(val);
                if (plain != null && plain.isNotEmpty) {
                  unsealed[secretKey] = plain;
                } else if (!nativeApi.isAvailable) {
                  // Native DLL unavailable: preserve persisted DPAPI ciphertext on disk
                  // and NEVER overwrite/wipe the user's sealed pairing secrets!
                  _dpapiDegraded = true;
                  preservedAnySealed = true;
                  _preservedSealedSecrets[secretKey] = val;
                  unsealed.remove(secretKey);
                  _dpapiWarning =
                      'Native DLL unavailable (${nativeApi.backendLabel}): persisted DPAPI-sealed secrets preserved on disk without overwriting.';
                  stderr.writeln('[WARN] $_dpapiWarning ($secretKey)');
                } else {
                  // Native DPAPI IS available but cannot unseal (different user/machine): regenerate safely
                  unsealed.remove(secretKey);
                }
              } else {
                hadPlainSecretsOnDisk = true;
              }
            }
          }

          final Map<String, dynamic> sanitized =
              _store.migrateAndSanitize(unsealed);
          _refreshHotCache(sanitized);

          // Persist back if migrated or if DPAPI sealing is available for plaintext secrets.
          // Never overwrite disk during degraded headless fallback with sealed secrets present.
          final bool canSeal = nativeApi.dpapiSeal('probe') != null;
          if (!preservedAnySealed &&
              (isMigration || (canSeal && hadPlainSecretsOnDisk))) {
            saveSync(sanitized);
          }
          return Map<String, dynamic>.from(sanitized);
        }
      } catch (_) {
        try {
          final File corruptBak =
              File('${configFile.path}.corrupt.${_nowSec()}');
          configFile.renameSync(corruptBak.path);
        } catch (_) {}
      }
    }

    final Map<String, dynamic> defaults = _store.generateDefaults();
    saveSync(defaults);
    return Map<String, dynamic>.from(defaults);
  }

  /// Returns current in-memory config (loading from disk once if not yet loaded).
  Map<String, dynamic> get current {
    return Map<String, dynamic>.from(_cached ?? loadOrInitialize());
  }

  /// Atomically writes [config] to disk with DPAPI-sealed `pairing_token` and `pairing_pin`
  /// when native DPAPI is available, keeping plaintext in the in-memory cache.
  void saveSync(Map<String, dynamic> config) {
    if (!appDataDir.existsSync()) {
      appDataDir.createSync(recursive: true);
    }
    final Map<String, dynamic> sanitized = _store.migrateAndSanitize(config);
    // Preserve explicit setup_completed if caller set it
    if (config['setup_completed'] is bool) {
      sanitized['setup_completed'] = config['setup_completed'] as bool;
    }

    final Map<String, dynamic> diskCopy = Map<String, dynamic>.from(sanitized);
    for (final String secretKey in const <String>[
      'pairing_token',
      'pairing_pin',
    ]) {
      final String? preserved = _preservedSealedSecrets[secretKey];
      if (!nativeApi.isAvailable && preserved != null && preserved.isNotEmpty) {
        // Keep the original DPAPI-sealed ciphertext intact on disk while degraded.
        diskCopy[secretKey] = preserved;
        continue;
      }
      final Object? val = diskCopy[secretKey];
      if (val is String && val.isNotEmpty && !val.startsWith(kDpapiPrefix)) {
        final String? sealed = nativeApi.dpapiSeal(val);
        if (sealed != null && sealed.isNotEmpty) {
          diskCopy[secretKey] = sealed;
        }
      }
    }

    final File tmp =
        File('${configFile.path}.tmp.$pid.${_random.nextInt(0x7FFFFFFF)}');
    final String serialized =
        '${const JsonEncoder.withIndent('  ').convert(diskCopy)}\n';
    try {
      tmp.writeAsStringSync(serialized, flush: true);
      tmp.renameSync(configFile.path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
    _refreshHotCache(sanitized);
    _revision++;
    _notifyListeners(sanitized);
  }

  /// Serialized async read-modify-write update preventing concurrent write races.
  Future<Map<String, dynamic>> update(
    Map<String, dynamic>? Function(Map<String, dynamic> current) mutator,
  ) {
    final Completer<Map<String, dynamic>> completer =
        Completer<Map<String, dynamic>>();
    _writeQueue = _writeQueue.then((_) {
      try {
        final Map<String, dynamic> cur = current;
        final Map<String, dynamic>? patch = mutator(cur);
        if (patch == null || patch.isEmpty) {
          completer.complete(cur);
          return;
        }
        final Map<String, dynamic> merged = <String, dynamic>{...cur, ...patch};
        saveSync(merged);
        completer.complete(current);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<Map<String, dynamic>> patch(Map<String, dynamic> fields) =>
      update((_) => fields);

  /// Applies a named security profile — NEVER disables HMAC or AEAD!
  Future<Map<String, dynamic>> applySecurityProfile(String profile) {
    final String norm = profile.trim().toLowerCase();
    if (norm == 'zero_trust' || norm == 'strict') {
      return patch(<String, dynamic>{
        'security_profile': norm,
        'require_hitl_approval': true,
        'auto_ban_intrusion': true,
        'subnet_geofence_only': true,
        'clipboard_sync_allowed': false,
        'view_only_mode': false,
        'require_hmac_auth': true,
        'require_aead': true,
      });
    }
    if (norm == 'view_only') {
      return patch(<String, dynamic>{
        'security_profile': 'view_only',
        'view_only_mode': true,
        'require_hitl_approval': true,
        'clipboard_sync_allowed': false,
        'require_hmac_auth': true,
        'require_aead': true,
      });
    }
    return patch(<String, dynamic>{
      'security_profile': 'balanced',
      'view_only_mode': false,
      'require_hitl_approval': true,
      'clipboard_sync_allowed': true,
      'auto_ban_intrusion': true,
      'require_hmac_auth': true,
      'require_aead': true,
    });
  }

  Future<String> rotateToken() async {
    final String next = _store.generatePairingToken();
    await patch(<String, dynamic>{'pairing_token': next});
    return next;
  }

  Future<String> rotatePin() async {
    final String next = _store.generateStrongPin();
    await patch(<String, dynamic>{
      'pairing_pin': next,
      'pin_issued_at': _nowSec(),
    });
    return next;
  }

  PersistedUiSettings readUiSettings() {
    if (!uiSettingsFile.existsSync()) return const PersistedUiSettings();
    try {
      final Object? raw = jsonDecode(uiSettingsFile.readAsStringSync());
      if (raw is Map) {
        return PersistedUiSettings.fromJson(Map<String, dynamic>.from(raw));
      }
    } catch (_) {}
    return const PersistedUiSettings();
  }

  void writeUiSettings(PersistedUiSettings settings) {
    if (!appDataDir.existsSync()) {
      appDataDir.createSync(recursive: true);
    }
    final File tmp = File(
        '${uiSettingsFile.path}.tmp.$pid.${_random.nextInt(0x7FFFFFFF)}');
    final String text =
        '${const JsonEncoder.withIndent('  ').convert(settings.toJson())}\n';
    try {
      tmp.writeAsStringSync(text, flush: true);
      tmp.renameSync(uiSettingsFile.path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }
}
