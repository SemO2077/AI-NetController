import 'dart:async';

import 'package:flutter_riverpod/legacy.dart';
import 'package:hive_flutter/hive_flutter.dart';

import '../security/network_validators.dart';
import '../security/secure_secret_store.dart';
import '../services/app_preferences.dart';
import '../services/host_connection_client.dart';

const String kGhostDevicesBox = 'ghost_devices';
const String kSavedHostsKey = 'saved_hosts_v1';
const String _kGlobalSecretKey = '__global_pairing_secret__';
const String _kHostSecretPrefix = '__secret_';
const String _kHostCertPrefix = '__cert_';

Box? _resolveSecretBox() {
  if (Hive.isBoxOpen(kVaultSecretsBoxName)) {
    return Hive.box(kVaultSecretsBoxName);
  }
  if (Hive.isBoxOpen(kGhostDevicesBox)) {
    return Hive.box(kGhostDevicesBox);
  }
  return null;
}

void migrateLegacySecretsIfNeeded() {
  if (!Hive.isBoxOpen(kVaultSecretsBoxName) ||
      !Hive.isBoxOpen(kGhostDevicesBox)) {
    return;
  }
  final legacyBox = Hive.box(kGhostDevicesBox);
  if (legacyBox.isEmpty) return;

  List<dynamic>? keysToMigrate;
  for (final k in legacyBox.keys) {
    final keyStr = k.toString();
    if (keyStr == _kGlobalSecretKey || keyStr.startsWith(_kHostSecretPrefix)) {
      (keysToMigrate ??= <dynamic>[]).add(k);
    }
  }
  if (keysToMigrate == null) return;

  final vaultBox = Hive.box(kVaultSecretsBoxName);
  for (final key in keysToMigrate) {
    final val = legacyBox.get(key);
    if (val is String) {
      final trimmed = val.trim();
      if (trimmed.isNotEmpty &&
          trimmed != SecureSecretStore.legacySentinel &&
          !vaultBox.containsKey(key)) {
        if (appSecretStore.hasOpenVault) {
          if (key == _kGlobalSecretKey) {
            unawaited(
              appSecretStore.saveToken(SecureSecretStore.globalHostKey, trimmed),
            );
          } else {
            unawaited(
              appSecretStore.saveToken(
                key.toString().substring(_kHostSecretPrefix.length),
                trimmed,
              ),
            );
          }
        } else {
          vaultBox.put(key, trimmed);
        }
      }
    }
    legacyBox.delete(key);
  }
}

String loadGlobalPairingSecret() {
  migrateLegacySecretsIfNeeded();
  if (appSecretStore.hasOpenVault) {
    final ksVal = appSecretStore.getToken(SecureSecretStore.globalHostKey);
    if (ksVal != null && ksVal.isNotEmpty) return ksVal;
  }
  final box = _resolveSecretBox();
  if (box == null) return '';
  final val = box.get(_kGlobalSecretKey);
  if (val is String) {
    final trimmed = val.trim();
    if (trimmed.isNotEmpty && trimmed != SecureSecretStore.legacySentinel) {
      return trimmed;
    }
  }
  return '';
}

String loadHostPairingSecret(String ip) {
  migrateLegacySecretsIfNeeded();
  final cleanIp = ip.trim();
  if (cleanIp.isNotEmpty && appSecretStore.hasOpenVault) {
    final ksVal = appSecretStore.getToken(cleanIp);
    if (ksVal != null && ksVal.isNotEmpty) return ksVal;
  }
  final box = _resolveSecretBox();
  if (box == null) return loadGlobalPairingSecret();
  if (cleanIp.isNotEmpty) {
    final hostSecret = box.get('$_kHostSecretPrefix$cleanIp');
    if (hostSecret is String) {
      final trimmed = hostSecret.trim();
      if (trimmed.isNotEmpty && trimmed != SecureSecretStore.legacySentinel) {
        return trimmed;
      }
    }
  }
  return loadGlobalPairingSecret();
}

String loadHostCertFingerprint(String ip) {
  final cleanIp = ip.trim();
  if (cleanIp.isEmpty) return '';
  final ksFp = appSecretStore.getCertFingerprint(cleanIp);
  if (ksFp != null && ksFp.isNotEmpty) return ksFp;
  final box = _resolveSecretBox();
  final raw = box?.get('$_kHostCertPrefix$cleanIp');
  if (raw is String && raw.trim() != SecureSecretStore.legacySentinel) {
    return raw.trim();
  }
  return '';
}

void saveHostPairingSecret(
  String ip,
  String secret, {
  String? certFingerprint,
}) {
  migrateLegacySecretsIfNeeded();
  final trimmed = secret.trim();
  final cleanIp = ip.trim();
  final cleanFp = (certFingerprint ?? '').trim().toLowerCase();

  if (appSecretStore.hasOpenVault) {
    if (cleanIp.isNotEmpty) {
      unawaited(appSecretStore.saveToken(cleanIp, trimmed));
      if (trimmed.isEmpty && Hive.isBoxOpen(kVaultSecretsBoxName)) {
        unawaited(Hive.box(kVaultSecretsBoxName).delete('$_kHostSecretPrefix$cleanIp'));
      }
      if (cleanFp.isNotEmpty) {
        unawaited(appSecretStore.saveCertFingerprint(cleanIp, cleanFp));
      }
    }
    if (trimmed.isNotEmpty) {
      unawaited(
        appSecretStore.saveToken(SecureSecretStore.globalHostKey, trimmed),
      );
    }
    return;
  }

  final box = _resolveSecretBox();
  if (box == null) return;
  if (cleanIp.isNotEmpty) {
    if (trimmed.isEmpty) {
      box.delete('$_kHostSecretPrefix$cleanIp');
    } else {
      box.put('$_kHostSecretPrefix$cleanIp', trimmed);
    }
    if (cleanFp.isNotEmpty) {
      box.put('$_kHostCertPrefix$cleanIp', cleanFp);
    }
  }
  if (trimmed.isNotEmpty) {
    box.put(_kGlobalSecretKey, trimmed);
  }
}

void deleteHostPairingSecret(String ip) {
  final cleanIp = ip.trim();
  if (cleanIp.isEmpty) return;
  unawaited(appSecretStore.deleteHostSecrets(cleanIp));
  for (final boxName in [kVaultSecretsBoxName, kGhostDevicesBox]) {
    if (!Hive.isBoxOpen(boxName)) continue;
    final box = Hive.box(boxName);
    box.delete('$_kHostSecretPrefix$cleanIp');
    box.delete('$_kHostCertPrefix$cleanIp');
  }
}

Future<void> purgeAllPairingSecrets() async {
  await appSecretStore.clearAll();
  for (final boxName in [kVaultSecretsBoxName, kGhostDevicesBox]) {
    if (!Hive.isBoxOpen(boxName)) continue;
    final box = Hive.box(boxName);
    final keys = box.keys
        .where((k) {
          final keyStr = k.toString();
          return keyStr == _kGlobalSecretKey ||
              keyStr.startsWith(_kHostSecretPrefix) ||
              keyStr.startsWith(_kHostCertPrefix);
        })
        .toList(growable: false);
    if (keys.isNotEmpty) {
      await box.deleteAll(keys);
    }
  }
}

final globalPairingSecretProvider =
    StateProvider<String>((ref) => loadGlobalPairingSecret());

class HostState {
  final String id;
  final String name;
  final String ip;
  final int wsPort;
  final String mac;
  final bool isOnline;
  final int cpuUsage;
  final int ramUsage;
  final int diskUsage;
  final int cpuCores;
  final double ramUsedGb;
  final double ramTotalGb;
  final int uptimeSec;
  final bool viewOnlyMode;
  final String osName;
  final String sharedSecret;
  final bool useTls;
  final String certFingerprint;
  final int? latencyMs;
  final bool isPinned;

  HostState({
    required this.id,
    required this.name,
    required this.ip,
    this.wsPort = 8765,
    required this.mac,
    required this.isOnline,
    this.cpuUsage = 0,
    this.ramUsage = 0,
    this.diskUsage = 0,
    this.cpuCores = 0,
    this.ramUsedGb = 0.0,
    this.ramTotalGb = 0.0,
    this.uptimeSec = 0,
    this.viewOnlyMode = false,
    this.osName = '',
    this.sharedSecret = '',
    this.useTls = false,
    this.certFingerprint = '',
    this.latencyMs,
    this.isPinned = false,
  });

  HostState copyWith({
    String? id,
    String? name,
    String? ip,
    int? wsPort,
    String? mac,
    bool? isOnline,
    int? cpuUsage,
    int? ramUsage,
    int? diskUsage,
    int? cpuCores,
    double? ramUsedGb,
    double? ramTotalGb,
    int? uptimeSec,
    bool? viewOnlyMode,
    String? osName,
    String? sharedSecret,
    bool? useTls,
    String? certFingerprint,
    int? latencyMs,
    bool clearLatency = false,
    bool? isPinned,
  }) {
    return HostState(
      id: id ?? this.id,
      name: name ?? this.name,
      ip: ip ?? this.ip,
      wsPort: wsPort ?? this.wsPort,
      mac: mac ?? this.mac,
      isOnline: isOnline ?? this.isOnline,
      cpuUsage: cpuUsage ?? this.cpuUsage,
      ramUsage: ramUsage ?? this.ramUsage,
      diskUsage: diskUsage ?? this.diskUsage,
      cpuCores: cpuCores ?? this.cpuCores,
      ramUsedGb: ramUsedGb ?? this.ramUsedGb,
      ramTotalGb: ramTotalGb ?? this.ramTotalGb,
      uptimeSec: uptimeSec ?? this.uptimeSec,
      viewOnlyMode: viewOnlyMode ?? this.viewOnlyMode,
      osName: osName ?? this.osName,
      sharedSecret: sharedSecret ?? this.sharedSecret,
      useTls: useTls ?? this.useTls,
      certFingerprint: certFingerprint ?? this.certFingerprint,
      latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
      isPinned: isPinned ?? this.isPinned,
    );
  }

  Map<String, dynamic> toSavedMap() => <String, dynamic>{
        'id': id,
        'name': name,
        'ip': ip,
        'wsPort': wsPort,
        'mac': mac,
        'osName': osName,
        'useTls': useTls,
        if (isPinned) 'isPinned': true,
      };

  static HostState? fromSavedMap(Map<dynamic, dynamic> raw) {
    final ip = (raw['ip'] ?? '').toString().trim();
    if (!NetworkValidators.isValidIpOrHost(ip)) return null;
    final id = (raw['id'] ?? 'PC-${ip.replaceAll('.', '-')}').toString().trim();
    if (id.isEmpty) return null;
    final nameRaw = (raw['name'] ?? '').toString().trim();
    final name = nameRaw.isNotEmpty
        ? NetworkValidators.sanitizeLabel(nameRaw)
        : 'PC-$ip';
    final portRaw = raw['wsPort'];
    final wsPort =
        portRaw is int && NetworkValidators.isValidPort(portRaw) ? portRaw : 8765;
    final macRaw = (raw['mac'] ?? '').toString().trim();
    final mac = NetworkValidators.normalizeMac(macRaw) ?? '00:00:00:00:00:00';
    final osName = NetworkValidators.sanitizeLabel(
      (raw['osName'] ?? '').toString(),
    );
    final useTls = raw['useTls'] == true;
    final isPinned = raw['isPinned'] == true;

    return HostState(
      id: id,
      name: name,
      ip: ip,
      wsPort: wsPort,
      mac: mac,
      isOnline: false,
      osName: osName,
      sharedSecret: loadHostPairingSecret(ip),
      useTls: useTls,
      certFingerprint: loadHostCertFingerprint(ip),
      isPinned: isPinned,
    );
  }
}

final fleetProvider =
    StateNotifierProvider<FleetNotifier, List<HostState>>((ref) {
  return FleetNotifier();
});

class FleetNotifier extends StateNotifier<List<HostState>> {
  FleetNotifier({Box? hostBoxOverride})
      : _hostBoxOverride = hostBoxOverride,
        super(const []) {
    _hydrateSavedHosts();
  }

  final Box? _hostBoxOverride;

  Box? get _hostBox {
    if (_hostBoxOverride != null && _hostBoxOverride.isOpen) {
      return _hostBoxOverride;
    }
    if (Hive.isBoxOpen(kGhostDevicesBox)) {
      return Hive.box(kGhostDevicesBox);
    }
    return null;
  }

  /// Hydrates hosts after deferred post-frame Hive box initialization.
  void reloadFromStorage() {
    if (state.isEmpty) {
      _hydrateSavedHosts();
    } else {
      // Refresh secrets & cert fingerprints once SecureSecretStore finishes booting.
      state = [
        for (final h in state)
          h.copyWith(
            sharedSecret: h.sharedSecret.isNotEmpty
                ? h.sharedSecret
                : loadHostPairingSecret(h.ip),
            certFingerprint: h.certFingerprint.isNotEmpty
                ? h.certFingerprint
                : loadHostCertFingerprint(h.ip),
          ),
      ];
    }
  }

  void _hydrateSavedHosts() {
    final box = _hostBox;
    if (box == null) return;

    final List<HostState> restored = [];
    final Set<String> seenIps = {};
    final rawSaved = box.get(kSavedHostsKey);

    if (rawSaved is List) {
      for (final item in rawSaved) {
        if (item is Map) {
          final parsed = HostState.fromSavedMap(item);
          if (parsed != null && seenIps.add(parsed.ip)) {
            restored.add(parsed);
          }
        }
      }
    } else {
      for (final key in box.keys) {
        if (key.toString().startsWith('__')) continue;
        final val = box.get(key);
        if (val is Map) {
          final parsed = HostState.fromSavedMap(val);
          if (parsed != null && seenIps.add(parsed.ip)) {
            restored.add(parsed);
          }
        }
      }
    }

    if (restored.isNotEmpty) {
      state = restored;
      if (rawSaved is! List) {
        _persistHosts();
      }
    }
  }

  void _persistHosts() {
    final box = _hostBox;
    if (box == null) return;
    final serialized = state.map((h) => h.toSavedMap()).toList(growable: false);
    unawaited(box.put(kSavedHostsKey, serialized));
  }

  void addHost(HostState host) {
    final cleanIp = host.ip.trim();
    final safeName = NetworkValidators.sanitizeLabel(
      host.name.trim().isNotEmpty ? host.name : 'PC-$cleanIp',
    );
    final safeMac =
        NetworkValidators.normalizeMac(host.mac) ?? '00:00:00:00:00:00';
    final effectiveSecret = host.sharedSecret.trim().isNotEmpty
        ? host.sharedSecret.trim()
        : loadHostPairingSecret(cleanIp);
    final effectiveFp = host.certFingerprint.trim().isNotEmpty
        ? host.certFingerprint.trim().toLowerCase()
        : loadHostCertFingerprint(cleanIp);

    final hydrated = host.copyWith(
      name: safeName,
      ip: cleanIp,
      mac: safeMac,
      sharedSecret: effectiveSecret,
      certFingerprint: effectiveFp,
    );
    if (effectiveSecret.isNotEmpty || effectiveFp.isNotEmpty) {
      saveHostPairingSecret(
        cleanIp,
        effectiveSecret,
        certFingerprint: effectiveFp,
      );
    }

    state = [
      ...state.where((h) => h.id != hydrated.id && h.ip != hydrated.ip),
      hydrated,
    ];
    _persistHosts();
  }

  void editHost(
    String id, {
    required String name,
    required String ip,
    required int wsPort,
    required String mac,
    String? sharedSecret,
    bool? useTls,
    String? certFingerprint,
  }) {
    final index = state.indexWhere((h) => h.id == id);
    if (index < 0) return;
    final existing = state[index];
    final nextIp = ip.trim();
    final nextName = NetworkValidators.sanitizeLabel(
      name.trim().isNotEmpty ? name : 'PC-$nextIp',
    );
    final nextMac =
        NetworkValidators.normalizeMac(mac) ?? '00:00:00:00:00:00';
    final nextTls = useTls ?? existing.useTls;
    String nextFp = (certFingerprint != null && certFingerprint.trim().isNotEmpty)
        ? certFingerprint.trim().toLowerCase()
        : existing.certFingerprint;

    final String? providedSecret =
        (sharedSecret != null && sharedSecret.trim().isNotEmpty)
            ? sharedSecret.trim()
            : null;
    String nextSecret = existing.sharedSecret;
    if (existing.ip != nextIp) {
      HostConnectionPool.instance.invalidate(existing.ip);
      deleteHostPairingSecret(existing.ip);
      final String migratedSecret = providedSecret ?? existing.sharedSecret;
      if (migratedSecret.isNotEmpty || nextFp.isNotEmpty) {
        saveHostPairingSecret(
          nextIp,
          migratedSecret,
          certFingerprint: nextFp,
        );
      }
      nextSecret = migratedSecret.isNotEmpty
          ? migratedSecret
          : loadHostPairingSecret(nextIp);
      if (nextFp.isEmpty) {
        nextFp = loadHostCertFingerprint(nextIp);
      }
    } else if (providedSecret != null) {
      nextSecret = providedSecret;
      saveHostPairingSecret(nextIp, nextSecret, certFingerprint: nextFp);
    } else {
      nextSecret = existing.sharedSecret.isNotEmpty
          ? existing.sharedSecret
          : loadHostPairingSecret(nextIp);
      if (nextFp.isEmpty) {
        nextFp = loadHostCertFingerprint(nextIp);
      }
    }
    HostConnectionPool.instance.invalidate(nextIp);

    final updated = existing.copyWith(
      name: nextName,
      ip: nextIp,
      wsPort: wsPort,
      mac: nextMac,
      sharedSecret: nextSecret,
      useTls: nextTls,
      certFingerprint: nextFp,
    );

    final nextList = [...state];
    nextList[index] = updated;
    state = nextList;
    _persistHosts();
  }

  void removeHost(String id, {bool purgeSecret = true}) {
    final target = state.where((h) => h.id == id).toList(growable: false);
    if (target.isEmpty) return;
    HostConnectionPool.instance.invalidate(target.first.ip);
    if (purgeSecret) {
      deleteHostPairingSecret(target.first.ip);
    }
    final box = _hostBox;
    if (box != null && box.containsKey(id)) {
      unawaited(box.delete(id));
    }
    state = state.where((h) => h.id != id).toList(growable: false);
    _persistHosts();
  }

  void togglePinHost(String id) {
    bool changed = false;
    final nextList = <HostState>[
      for (final h in state)
        if (h.id == id)
          (() {
            changed = true;
            return h.copyWith(isPinned: !h.isPinned);
          })()
        else
          h,
    ];
    if (changed) {
      state = nextList;
      _persistHosts();
    }
  }

  void setHostPinned(String id, bool pinned) {
    bool changed = false;
    final nextList = <HostState>[
      for (final h in state)
        if (h.id == id && h.isPinned != pinned)
          (() {
            changed = true;
            return h.copyWith(isPinned: pinned);
          })()
        else
          h,
    ];
    if (changed) {
      state = nextList;
      _persistHosts();
    }
  }

  void mergeDiscoveredMetadata(
    String ip, {
    String? mac,
    String? osName,
    int? latencyMs,
    bool? isOnline,
  }) {
    final String cleanMac =
        mac != null ? (NetworkValidators.normalizeMac(mac) ?? '') : '';
    final String cleanOs = osName != null
        ? NetworkValidators.sanitizeLabel(osName)
        : '';
    bool stateChanged = false;
    bool persistNeeded = false;
    final nextList = <HostState>[
      for (final h in state)
        if (h.ip == ip)
          (() {
            final nextOnline = isOnline ?? h.isOnline;
            final nextLat = latencyMs ?? h.latencyMs;
            final nextMac =
                (cleanMac.isNotEmpty && h.mac == '00:00:00:00:00:00')
                    ? cleanMac
                    : h.mac;
            final nextOs =
                (cleanOs.isNotEmpty &&
                        cleanOs != 'Unknown' &&
                        h.osName.trim().isEmpty)
                    ? cleanOs
                    : h.osName;
            if (nextMac != h.mac || nextOs != h.osName) {
              persistNeeded = true;
            }
            if (nextOnline == h.isOnline &&
                nextLat == h.latencyMs &&
                nextMac == h.mac &&
                nextOs == h.osName) {
              return h;
            }
            stateChanged = true;
            return h.copyWith(
              isOnline: nextOnline,
              latencyMs: nextLat,
              mac: nextMac,
              osName: nextOs,
            );
          })()
        else
          h,
    ];
    if (stateChanged) {
      state = nextList;
    }
    if (persistNeeded) {
      _persistHosts();
    }
  }

  void clearAllHostSecrets() {
    HostConnectionPool.instance.disposeAll();
    state = [
      for (final h in state)
        h.copyWith(sharedSecret: '', certFingerprint: ''),
    ];
  }

  void updateHost(
    String id, {
    bool? isOnline,
    int? cpu,
    int? ram,
    int? latencyMs,
    bool clearLatency = false,
  }) {
    bool changed = false;
    final nextList = <HostState>[
      for (final h in state)
        if (h.id == id)
          (() {
            final nextOnline = isOnline ?? h.isOnline;
            final nextCpu = cpu ?? h.cpuUsage;
            final nextRam = ram ?? h.ramUsage;
            final nextLat = clearLatency ? null : (latencyMs ?? h.latencyMs);
            if (nextOnline == h.isOnline &&
                nextCpu == h.cpuUsage &&
                nextRam == h.ramUsage &&
                nextLat == h.latencyMs) {
              return h;
            }
            changed = true;
            return h.copyWith(
              isOnline: nextOnline,
              cpuUsage: nextCpu,
              ramUsage: nextRam,
              latencyMs: nextLat,
              clearLatency: clearLatency,
            );
          })()
        else
          h,
    ];
    if (changed) {
      state = nextList;
    }
  }

  void updateLatencyByIp(String ip, int? latencyMs, {bool? isOnline}) {
    bool changed = false;
    final nextList = <HostState>[
      for (final h in state)
        if (h.ip == ip)
          (() {
            final nextOnline = isOnline ?? (latencyMs != null);
            if (h.latencyMs == latencyMs && h.isOnline == nextOnline) {
              return h;
            }
            changed = true;
            return h.copyWith(
              latencyMs: latencyMs,
              clearLatency: latencyMs == null,
              isOnline: nextOnline,
            );
          })()
        else
          h,
    ];
    if (changed) {
      state = nextList;
    }
  }

  void setHostSecret(String ip, String secret, {String? certFingerprint}) {
    saveHostPairingSecret(ip, secret, certFingerprint: certFingerprint);
    HostConnectionPool.instance.invalidate(ip);
    state = [
      for (final h in state)
        if (h.ip == ip)
          h.copyWith(
            sharedSecret: secret.trim(),
            certFingerprint: (certFingerprint != null &&
                    certFingerprint.trim().isNotEmpty)
                ? certFingerprint.trim().toLowerCase()
                : h.certFingerprint,
          )
        else
          h,
    ];
  }

  void updateTelemetryByIp(String ip, Map<String, dynamic> data) {
    final cpuRaw = data['cpu_percent'];
    final ramRaw = data['ram_percent'];
    final diskRaw = data['disk_percent'];
    final coresRaw = data['cpu_cores'];
    final ramUsedRaw = data['ram_used_gb'];
    final ramTotalRaw = data['ram_total_gb'];
    final uptimeRaw = data['uptime_sec'];
    final viewOnlyRaw = data['view_only_mode'];
    final osRaw = data['os'];

    final cpuVal = (cpuRaw is num && cpuRaw.isFinite)
        ? cpuRaw.round().clamp(0, 100)
        : null;
    final ramVal = (ramRaw is num && ramRaw.isFinite)
        ? ramRaw.round().clamp(0, 100)
        : null;
    final diskVal = (diskRaw is num && diskRaw.isFinite)
        ? diskRaw.round().clamp(0, 100)
        : null;
    final coresVal =
        (coresRaw is num && coresRaw.isFinite) ? coresRaw.toInt() : null;
    final ramUsedVal =
        (ramUsedRaw is num && ramUsedRaw.isFinite) ? ramUsedRaw.toDouble() : null;
    final ramTotalVal = (ramTotalRaw is num && ramTotalRaw.isFinite)
        ? ramTotalRaw.toDouble()
        : null;
    final uptimeVal =
        (uptimeRaw is num && uptimeRaw.isFinite) ? uptimeRaw.toInt() : null;
    final viewOnlyVal = viewOnlyRaw is bool ? viewOnlyRaw : null;
    final osVal =
        osRaw is String && osRaw.trim().isNotEmpty ? osRaw.trim() : null;

    final hostnameRaw = data['hostname'];
    final hostname = hostnameRaw is String
        ? NetworkValidators.sanitizeLabel(hostnameRaw)
        : '';
    final macRaw = data['mac'];
    final reportedMac = macRaw is String
        ? (NetworkValidators.normalizeMac(macRaw) ?? '')
        : '';

    bool persistentMetadataChanged = false;
    bool stateChanged = false;
    final nextList = <HostState>[
      for (final h in state)
        if (h.ip == ip)
          (() {
            final placeholderName = h.name.startsWith('Host PC') ||
                h.name.startsWith('PC-') ||
                h.name == h.id;
            final nextName =
                (placeholderName && hostname.isNotEmpty) ? hostname : h.name;
            final nextMac =
                (reportedMac.isNotEmpty && h.mac == '00:00:00:00:00:00')
                    ? reportedMac
                    : h.mac;
            if (nextName != h.name ||
                nextMac != h.mac ||
                (osVal != null && osVal != h.osName)) {
              persistentMetadataChanged = true;
            }
            final nextCpu = cpuVal ?? h.cpuUsage;
            final nextRam = ramVal ?? h.ramUsage;
            final nextDisk = diskVal ?? h.diskUsage;
            final nextCores = coresVal ?? h.cpuCores;
            final nextRamUsed = ramUsedVal ?? h.ramUsedGb;
            final nextRamTotal = ramTotalVal ?? h.ramTotalGb;
            final nextUptime = uptimeVal ?? h.uptimeSec;
            final nextViewOnly = viewOnlyVal ?? h.viewOnlyMode;
            final nextOs = osVal ?? h.osName;
            if (nextName == h.name &&
                nextMac == h.mac &&
                h.isOnline &&
                nextCpu == h.cpuUsage &&
                nextRam == h.ramUsage &&
                nextDisk == h.diskUsage &&
                nextCores == h.cpuCores &&
                nextRamUsed == h.ramUsedGb &&
                nextRamTotal == h.ramTotalGb &&
                nextUptime == h.uptimeSec &&
                nextViewOnly == h.viewOnlyMode &&
                nextOs == h.osName) {
              return h;
            }
            stateChanged = true;
            return h.copyWith(
              name: nextName,
              mac: nextMac,
              isOnline: true,
              cpuUsage: nextCpu,
              ramUsage: nextRam,
              diskUsage: nextDisk,
              cpuCores: nextCores,
              ramUsedGb: nextRamUsed,
              ramTotalGb: nextRamTotal,
              uptimeSec: nextUptime,
              viewOnlyMode: nextViewOnly,
              osName: nextOs,
            );
          })()
        else
          h,
    ];
    if (stateChanged) {
      state = nextList;
    }

    if (persistentMetadataChanged) {
      _persistHosts();
    }
  }
}

final selectedHostIdProvider = StateProvider<String>((ref) => '');

class CommandLogItem {
  static int _nextId = 1;
  final int id;
  final String timestamp;
  final String hostName;
  final String command;
  final String status;
  final bool isError;

  CommandLogItem({
    int? id,
    required this.timestamp,
    required this.hostName,
    required this.command,
    required this.status,
    this.isError = false,
  }) : id = id ?? (_nextId++);
}
