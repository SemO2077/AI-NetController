import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:hive_flutter/hive_flutter.dart';

/// Encrypted local storage for host credentials (`pairingToken`) and pinned TLS
/// certificate fingerprints, backed by Android Keystore (`AES/GCM/NoPadding`)
/// wrapping a 256-bit `HiveAesCipher` box key.
class SecureSecretStore {
  static final SecureSecretStore instance = SecureSecretStore();

  static const MethodChannel _keystoreChannel =
      MethodChannel('com.cst.autonomouslan/keystore');
  static const String vaultBoxName = 'ghost_vault_v2';
  static const String legacySentinel = '__KS_VAULT__';
  static const String globalHostKey = '__global__';

  final Future<Uint8List?> Function()? _customKeyProvider;
  Box<dynamic>? _vaultBox;
  final Map<String, String> _memoryFallback = <String, String>{};
  bool _initialized = false;
  Future<void>? _initInFlight;

  bool get hasOpenVault => _vaultBox != null && _vaultBox!.isOpen;

  SecureSecretStore({
    Future<Uint8List?> Function()? keyProvider,
  }) : _customKeyProvider = keyProvider;

  Future<void> init() {
    if (_initialized && _vaultBox != null && _vaultBox!.isOpen) {
      return Future<void>.value();
    }
    final existing = _initInFlight;
    if (existing != null) {
      return existing;
    }
    final future = _initInternal().whenComplete(() {
      _initInFlight = null;
    });
    _initInFlight = future;
    return future;
  }

  Future<void> _initInternal() async {
    if (_initialized && _vaultBox != null && _vaultBox!.isOpen) return;

    Uint8List? rawMasterKey;
    try {
      final keyProvider = _customKeyProvider;
      if (keyProvider != null) {
        rawMasterKey = await keyProvider();
      } else if (Platform.isAndroid) {
        rawMasterKey =
            await _keystoreChannel.invokeMethod<Uint8List>('getOrCreateHiveKey');
      } else {
        // Off-Android desktop/test harness: generate an ephemeral CSPRNG key rather than unencrypted storage.
        final rnd = Random.secure();
        rawMasterKey = Uint8List.fromList(
          List<int>.generate(32, (_) => rnd.nextInt(256)),
        );
      }
    } on MissingPluginException {
      rawMasterKey = null;
    } catch (_) {
      rawMasterKey = null;
    }

    if (rawMasterKey != null && rawMasterKey.length == 32) {
      // Android MethodChannel decodes ByteArray as an UnmodifiableUint8ListView;
      // copy into a mutable buffer so in-place zeroization never throws UnsupportedError.
      final Uint8List masterKey = Uint8List.fromList(rawMasterKey);
      try {
        try {
          _vaultBox = await Hive.openBox<dynamic>(
            vaultBoxName,
            encryptionCipher: HiveAesCipher(masterKey),
          );
        } on HiveError {
          // Box key mismatch or corruption (e.g. keystore rotated after restore): recreate cleanly.
          try {
            await Hive.deleteBoxFromDisk(vaultBoxName);
          } catch (_) {}
          _vaultBox = await Hive.openBox<dynamic>(
            vaultBoxName,
            encryptionCipher: HiveAesCipher(masterKey),
          );
        }
        _initialized = _vaultBox != null && _vaultBox!.isOpen;
      } catch (_) {
        _vaultBox = null;
        _initialized = false;
      } finally {
        for (int i = 0; i < masterKey.length; i++) {
          masterKey[i] = 0;
        }
        try {
          for (int i = 0; i < rawMasterKey.length; i++) {
            rawMasterKey[i] = 0;
          }
        } catch (_) {
          // Ignore UnsupportedError when rawMasterKey is an UnmodifiableUint8ListView
        }
      }
    }
  }

  static String _tokenKey(String hostId) => 'tok:$hostId';
  static String _certKey(String hostId) => 'fp:$hostId';
  static String _aiKey(String providerId) => 'ai_key:${providerId.trim().toLowerCase()}';

  Future<void> saveAiApiKey(String providerId, String apiKey) async {
    final String clean = apiKey.trim();
    final String key = _aiKey(providerId);
    if (clean.isEmpty) {
      _memoryFallback.remove(key);
    } else {
      _memoryFallback[key] = clean;
    }
    await init();
    if (_vaultBox != null && _vaultBox!.isOpen) {
      if (clean.isEmpty) {
        await _vaultBox!.delete(key);
      } else {
        await _vaultBox!.put(key, clean);
      }
    }
  }

  String? getAiApiKey(String providerId) {
    final String key = _aiKey(providerId);
    final String? cached = _memoryFallback[key];
    if (cached != null && cached.isNotEmpty) return cached;
    final dynamic raw =
        (_vaultBox != null && _vaultBox!.isOpen) ? _vaultBox!.get(key) : null;
    if (raw is! String || raw.isEmpty) return null;
    _memoryFallback[key] = raw;
    return raw;
  }

  Future<void> deleteAiApiKey(String providerId) async {
    await saveAiApiKey(providerId, '');
  }

  bool hasAiApiKey(String providerId) {
    final v = getAiApiKey(providerId);
    return v != null && v.isNotEmpty;
  }

  String getAiApiKeyHint(String providerId) {
    final v = getAiApiKey(providerId) ?? '';
    if (v.isEmpty) return '';
    if (v.length <= 8) return '••••';
    if (v.length <= 12) {
      return '${v.substring(0, 2)}••••${v.substring(v.length - 2)}';
    }
    return '${v.substring(0, 4)}••••${v.substring(v.length - 4)}';
  }

  Future<void> saveToken(String hostId, String token) async {
    final String clean = token.trim();
    final String key = _tokenKey(hostId);
    if (clean.isEmpty) {
      _memoryFallback.remove(key);
    } else {
      _memoryFallback[key] = clean;
    }
    await init();
    if (_vaultBox != null && _vaultBox!.isOpen) {
      if (clean.isEmpty) {
        await _vaultBox!.delete(key);
      } else {
        await _vaultBox!.put(key, clean);
      }
    }
  }

  String? getToken(String hostId) {
    final String key = _tokenKey(hostId);
    final String? cached = _memoryFallback[key];
    if (cached != null && cached.isNotEmpty && cached != legacySentinel) {
      return cached;
    }
    final dynamic raw =
        (_vaultBox != null && _vaultBox!.isOpen) ? _vaultBox!.get(key) : null;
    if (raw is! String || raw.isEmpty || raw == legacySentinel) return null;
    _memoryFallback[key] = raw;
    return raw;
  }

  Future<void> saveCertFingerprint(String hostId, String? fingerprint) async {
    final String clean = (fingerprint ?? '').trim().toLowerCase();
    final String key = _certKey(hostId);
    if (clean.isEmpty) {
      _memoryFallback.remove(key);
    } else {
      _memoryFallback[key] = clean;
    }
    await init();
    if (_vaultBox != null && _vaultBox!.isOpen) {
      if (clean.isEmpty) {
        await _vaultBox!.delete(key);
      } else {
        await _vaultBox!.put(key, clean);
      }
    }
  }

  String? getCertFingerprint(String hostId) {
    final String key = _certKey(hostId);
    final String? cached = _memoryFallback[key];
    if (cached != null && cached.isNotEmpty) return cached;
    final dynamic raw =
        (_vaultBox != null && _vaultBox!.isOpen) ? _vaultBox!.get(key) : null;
    if (raw is! String || raw.isEmpty) return null;
    _memoryFallback[key] = raw;
    return raw;
  }

  Future<void> deleteHostSecrets(String hostId) async {
    await init();
    if (_vaultBox != null && _vaultBox!.isOpen) {
      await _vaultBox!.delete(_tokenKey(hostId));
      await _vaultBox!.delete(_certKey(hostId));
    }
    _memoryFallback.remove(_tokenKey(hostId));
    _memoryFallback.remove(_certKey(hostId));
  }

  Future<void> clearAll() async {
    _memoryFallback.clear();
    await init();
    if (_vaultBox != null && _vaultBox!.isOpen) {
      await _vaultBox!.clear();
    }
  }

  /// Migrates legacy plaintext `token` values out of unencrypted `ghost_devices`
  /// Hive box into the AES-encrypted keystore vault and scrubs plaintext copies.
  Future<List<Map<String, dynamic>>> migrateLegacyDeviceList(
    Box<dynamic> legacyDeviceBox,
  ) async {
    await init();
    final dynamic raw = legacyDeviceBox.get('devices');
    if (raw == null || raw is! String || raw.isEmpty) {
      return const <Map<String, dynamic>>[];
    }
    final List<dynamic> decoded;
    try {
      final dynamic parsed = jsonDecode(raw);
      if (parsed is! List<dynamic>) {
        return const <Map<String, dynamic>>[];
      }
      decoded = parsed;
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
    final List<Map<String, dynamic>> result = <Map<String, dynamic>>[];
    bool scrubbedLegacy = false;

    for (final dynamic item in decoded) {
      if (item is! Map) continue;
      final Map<String, dynamic> map = Map<String, dynamic>.from(item);
      final String id =
          (map['id']?.toString() ?? '${map['ip'] ?? ''}:${map['port'] ?? 8765}');
      final String rawTok = (map['token']?.toString() ?? '').trim();

      String resolvedToken = '';
      if (rawTok.isNotEmpty && rawTok != legacySentinel) {
        await saveToken(id, rawTok);
        resolvedToken = rawTok;
        map['token'] = legacySentinel;
        scrubbedLegacy = true;
      } else {
        resolvedToken = getToken(id) ?? '';
      }

      final String rawFp = (map['certFingerprint']?.toString() ?? '').trim();
      String resolvedFp = rawFp;
      if (rawFp.isNotEmpty && rawFp != legacySentinel) {
        await saveCertFingerprint(id, rawFp);
        map['certFingerprint'] = legacySentinel;
        scrubbedLegacy = true;
      } else {
        resolvedFp = getCertFingerprint(id) ?? '';
      }

      final Map<String, dynamic> hydrated = Map<String, dynamic>.from(map);
      hydrated['token'] = resolvedToken;
      hydrated['certFingerprint'] = resolvedFp;
      result.add(hydrated);
    }

    if (scrubbedLegacy && hasOpenVault) {
      final List<Map<String, dynamic>> redacted = result.map((m) {
        final copy = Map<String, dynamic>.from(m);
        if ((copy['token']?.toString() ?? '').isNotEmpty) {
          copy['token'] = legacySentinel;
        }
        if ((copy['certFingerprint']?.toString() ?? '').isNotEmpty) {
          copy['certFingerprint'] = legacySentinel;
        }
        return copy;
      }).toList();
      await legacyDeviceBox.put('devices', jsonEncode(redacted));
    }

    return result;
  }

  /// Migrates legacy pairing secret keys (`__global_pairing_secret__`, `__secret_<ip>`)
  /// plus the serialized `devices` list out of plaintext `ghost_devices` into
  /// the AES-encrypted Keystore vault and scrubs legacy copies.
  Future<void> migrateLegacyPairingKeys(Box<dynamic> legacyBox) async {
    await init();
    final dynamic globalRaw = legacyBox.get('__global_pairing_secret__');
    if (globalRaw is String) {
      final trimmed = globalRaw.trim();
      if (trimmed.isNotEmpty && trimmed != legacySentinel) {
        await saveToken(globalHostKey, trimmed);
        if (hasOpenVault) {
          await legacyBox.put('__global_pairing_secret__', legacySentinel);
        }
      }
    }

    for (final dynamic k in legacyBox.keys.toList()) {
      final String ks = k.toString();
      if (ks.startsWith('__secret_')) {
        final String ip = ks.substring('__secret_'.length);
        final dynamic v = legacyBox.get(k);
        if (v is String) {
          final String trimmed = v.trim();
          if (trimmed.isNotEmpty && trimmed != legacySentinel && ip.isNotEmpty) {
            await saveToken(ip, trimmed);
            if (hasOpenVault) {
              await legacyBox.put(k, legacySentinel);
            }
          }
        }
      }
    }

    await migrateLegacyDeviceList(legacyBox);
  }
}

final SecureSecretStore appSecretStore = SecureSecretStore.instance;
