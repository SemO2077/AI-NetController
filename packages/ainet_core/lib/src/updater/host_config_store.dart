import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../protocol/constants.dart';

/// Schema-v2 Host configuration store & migration helper matching `agent/daemon_config.py`.
///
/// Preserves unknown/future keys across upgrades and rollbacks under `_extra`,
/// creates `config.json.pre-<ver>.bak` backups on schema/version migration, and
/// enforces hardened security defaults (`require_hmac_auth: true`,
/// `require_aead: true`, `require_tls: false`).
class HostConfigStore {
  static const int currentSchemaVersion = 2;
  static const String defaultAppVersion = '0.130.0';
  static const int defaultPinTtlSeconds = 900;

  static const Set<String> _weakPins = <String>{
    '000000',
    '111111',
    '222222',
    '333333',
    '444444',
    '555555',
    '666666',
    '777777',
    '888888',
    '999999',
    '123456',
    '654321',
    '012345',
    '543210',
  };

  static const List<String> _boolKeys = <String>[
    'view_only_mode',
    'paused',
    'require_hitl_approval',
    'clipboard_sync_allowed',
    'auto_lock_on_disconnect',
    'auto_ban_intrusion',
    'subnet_geofence_only',
    'require_hmac_auth',
    'require_aead',
    'require_tls',
    'local_hitl_prompt',
    'setup_completed',
    'autostart_on_boot',
    'start_minimized',
    'close_to_tray',
    'enable_tray_icon',
    'mdns_enabled',
    'udp_discovery_enabled',
    'file_transfer_enabled',
    'audio_control_enabled',
    'ollama_bridge_enabled',
  ];

  static const Set<String> _validSecurityProfiles = <String>{
    'strict',
    'balanced',
    'relaxed',
    'zero_trust',
    'view_only',
  };

  final File configFile;
  final String appVersion;
  final int Function() _nowSec;
  final Random _random;

  HostConfigStore(
    this.configFile, {
    this.appVersion = defaultAppVersion,
    int Function()? nowSec,
    Random? random,
  })  : _nowSec = nowSec ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000),
        _random = random ?? Random.secure();

  String generateStrongPin() {
    while (true) {
      final int num = 100000 + _random.nextInt(900000);
      final String pin = num.toString();
      if (_weakPins.contains(pin)) continue;
      if (pin.split('').toSet().length >= 2) return pin;
    }
  }

  String generatePairingToken() {
    final StringBuffer sb = StringBuffer('ainet_');
    for (int i = 0; i < 24; i++) {
      sb.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Generates a fresh Schema-v2 default configuration with hardened defaults.
  Map<String, dynamic> generateDefaults() {
    return <String, dynamic>{
      'config_schema_version': currentSchemaVersion,
      'version': appVersion,
      'protocol': 'AI-NET/3.0-SECURE',
      'bind_host': '0.0.0.0',
      'port': kDefaultWsPort,
      'pairing_pin': generateStrongPin(),
      'pairing_token': generatePairingToken(),
      'pin_issued_at': _nowSec(),
      'view_only_mode': false,
      'paused': false,
      'target_fps': 60,
      'require_hitl_approval': true,
      'clipboard_sync_allowed': true,
      'auto_lock_on_disconnect': false,
      'auto_ban_intrusion': true,
      'subnet_geofence_only': true,
      'require_hmac_auth': true,
      'require_aead': true,
      'require_tls': false,
      'local_hitl_prompt': true,
      'pin_ttl_seconds': defaultPinTtlSeconds,
      'allowed_origins': <String>[],
      'security_profile': 'balanced',
      'blacklisted_devices': <dynamic>[],
      'paired_clients': <dynamic>[],
      'setup_completed': false,
      'autostart_on_boot': false,
      'start_minimized': false,
      'close_to_tray': true,
      'enable_tray_icon': true,
      'mdns_enabled': true,
      'udp_discovery_enabled': true,
      'discovery_port': kDefaultDiscoveryUdpPort,
      'file_transfer_enabled': true,
      'audio_control_enabled': true,
      'ollama_bridge_enabled': true,
      'ui_theme_mode': 'light',
      'ui_accent': 'violet',
      '_extra': <String, dynamic>{},
    };
  }

  /// Validates, sanitizes, and migrates [raw] to Schema v2, preserving all
  /// unknown/future keys inside `_extra`.
  Map<String, dynamic> migrateAndSanitize(
    Map<String, dynamic> raw, {
    Map<String, dynamic>? defaultsOverride,
  }) {
    final Map<String, dynamic> defaults = defaultsOverride ?? generateDefaults();
    final Map<String, dynamic> merged = Map<String, dynamic>.from(defaults);

    for (final String k in _boolKeys) {
      if (raw[k] is bool) {
        merged[k] = raw[k] as bool;
      }
    }

    if (raw['bind_host'] is String &&
        (raw['bind_host'] as String).trim().isNotEmpty) {
      merged['bind_host'] = (raw['bind_host'] as String).trim();
    }
    if (raw['security_profile'] is String &&
        _validSecurityProfiles.contains(raw['security_profile'])) {
      merged['security_profile'] = raw['security_profile'];
    }
    if (raw['protocol'] is String &&
        (raw['protocol'] as String).trim().isNotEmpty) {
      merged['protocol'] = (raw['protocol'] as String).trim();
    }
    if (raw['ui_theme_mode'] == 'light' || raw['ui_theme_mode'] == 'dark') {
      merged['ui_theme_mode'] = raw['ui_theme_mode'];
    }
    const Set<String> accents = <String>{
      'violet',
      'cobalt',
      'cyan',
      'emerald',
      'rose',
      'amber',
    };
    if (raw['ui_accent'] is String && accents.contains(raw['ui_accent'])) {
      merged['ui_accent'] = raw['ui_accent'];
    }

    final Object? rawPort = raw['port'];
    if (rawPort is int && rawPort >= 1 && rawPort <= 65535) {
      merged['port'] = rawPort;
    }
    final Object? rawDiscPort = raw['discovery_port'];
    if (rawDiscPort is int && rawDiscPort >= 0 && rawDiscPort <= 65535) {
      merged['discovery_port'] = rawDiscPort;
    }
    final Object? rawFps = raw['target_fps'];
    if (rawFps is int && rawFps >= 5 && rawFps <= 120) {
      merged['target_fps'] = rawFps;
    }
    final Object? rawTs = raw['pin_issued_at'];
    if (rawTs is int && rawTs > 0) {
      merged['pin_issued_at'] = rawTs;
    }
    final Object? rawTtl = raw['pin_ttl_seconds'];
    if (rawTtl is int && rawTtl >= 60 && rawTtl <= 86400) {
      merged['pin_ttl_seconds'] = rawTtl;
    }

    if (raw['allowed_origins'] is List) {
      final List<String> clean = <String>[];
      final Set<String> seen = <String>{};
      for (final Object? o in raw['allowed_origins'] as List) {
        if (o is String) {
          final String trimmed = o.trim();
          if (trimmed.isNotEmpty &&
              trimmed.length <= 256 &&
              seen.add(trimmed)) {
            clean.add(trimmed);
          }
        }
      }
      merged['allowed_origins'] = clean;
    }

    if (raw['blacklisted_devices'] is List) {
      merged['blacklisted_devices'] =
          List<dynamic>.from(raw['blacklisted_devices'] as List);
    }
    if (raw['paired_clients'] is List) {
      merged['paired_clients'] =
          List<dynamic>.from(raw['paired_clients'] as List);
    }

    final Object? rawTok = raw['pairing_token'];
    if (rawTok is String && rawTok.trim().length >= 16) {
      merged['pairing_token'] = rawTok.trim();
    }
    final Object? rawPin = raw['pairing_pin'];
    if (rawPin is String &&
        RegExp(r'^\d{6}$').hasMatch(rawPin.trim())) {
      merged['pairing_pin'] = rawPin.trim();
    }

    merged['config_schema_version'] = currentSchemaVersion;
    merged['version'] = appVersion;

    // Preserve unknown/future keys in _extra.
    final Set<String> knownKeys = defaults.keys.toSet()..add('_extra');
    final Map<String, dynamic> extra = <String, dynamic>{};
    if (raw['_extra'] is Map) {
      for (final MapEntry<dynamic, dynamic> e
          in (raw['_extra'] as Map).entries) {
        extra[e.key.toString()] = e.value;
      }
    }
    for (final MapEntry<String, dynamic> e in raw.entries) {
      if (!knownKeys.contains(e.key)) {
        extra[e.key] = e.value;
      }
    }
    merged['_extra'] = extra;
    return merged;
  }

  /// Loads `config.json`, migrating v1 -> v2 with a `config.json.pre-<ver>.bak`
  /// backup if needed, or initializes fresh defaults if absent/corrupt.
  Map<String, dynamic> loadOrInitialize() {
    if (configFile.existsSync()) {
      try {
        final Object? loaded = jsonDecode(configFile.readAsStringSync());
        if (loaded is Map) {
          final Map<String, dynamic> loadedMap =
              Map<String, dynamic>.from(loaded);
          final String prevVer = (loadedMap['version'] ?? '').toString().trim();
          final Object? prevSchema = loadedMap['config_schema_version'];
          final bool isMigration = prevSchema != currentSchemaVersion ||
              (prevVer.isNotEmpty && prevVer != appVersion);
          if (isMigration) {
            final String safePrev = (prevVer.isEmpty ? 'v1' : prevVer)
                .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
                .replaceAll(RegExp(r'^[._-]+|[._-]+$'), '');
            final String tag = safePrev.isEmpty ? 'v1' : safePrev;
            final File bak = File('${configFile.path}.pre-$tag.bak');
            if (!bak.existsSync()) {
              configFile.copySync(bak.path);
            }
          }
          final Map<String, dynamic> migrated = migrateAndSanitize(loadedMap);
          if (prevSchema != currentSchemaVersion || isMigration) {
            save(migrated);
          }
          return migrated;
        }
      } catch (_) {
        try {
          final File corruptBak = File('${configFile.path}.corrupt.${_nowSec()}');
          configFile.renameSync(corruptBak.path);
        } catch (_) {}
      }
    }

    final Map<String, dynamic> defaults = generateDefaults();
    save(defaults);
    return defaults;
  }

  /// Atomically persists [config] via temp file + rename.
  void save(Map<String, dynamic> config) {
    final Directory parent = configFile.parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    final Map<String, dynamic> sanitized = migrateAndSanitize(config);
    final File tmp =
        File('${configFile.path}.tmp.${_random.nextInt(0x7FFFFFFF)}');
    final String text =
        '${const JsonEncoder.withIndent('  ').convert(sanitized)}\n';
    try {
      tmp.writeAsStringSync(text, flush: true);
      tmp.renameSync(configFile.path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  /// Builds a transient QR pairing URI (`ainet://pair?...`) containing only
  /// host endpoint, ephemeral 6-digit PIN, and optional TLS cert fingerprint.
  static String buildPairingUri({
    required String hostIp,
    required int port,
    required String pin,
    bool tls = false,
    String tlsFingerprint = '',
  }) {
    final String scheme = tls ? 'wss' : 'ws';
    final String cleanHost = Uri.encodeComponent(hostIp.trim())
        .replaceAll('%3A', ':')
        .replaceAll('%5B', '[')
        .replaceAll('%5D', ']');
    final String digitsOnly = pin.replaceAll(RegExp(r'[^0-9]'), '');
    final String cleanPin =
        digitsOnly.length > 6 ? digitsOnly.substring(0, 6) : digitsOnly;
    final String cleanFp =
        tlsFingerprint.trim().toLowerCase().replaceAll(RegExp(r'[^0-9a-f]'), '');
    final String fpPart = (tls && cleanFp.isNotEmpty) ? '&fp=$cleanFp' : '';
    return 'ainet://pair?proto=$scheme&host=$cleanHost&port=$port&pin=$cleanPin$fpPart';
  }
}
