// Plain-Dart models mirroring the JSON shapes of the daemon control API
// (GET /api/daemon/state, GET /api/setup/info, /api/hitl/*, /api/update/*).
// Parsing is deliberately tolerant: unknown keys are ignored and missing keys
// fall back to safe defaults so a newer/older daemon never crashes the UI.

import 'dart:convert';

Map<String, Object?> _map(Object? v) =>
    v is Map ? v.map((k, val) => MapEntry(k.toString(), val)) : const {};

String _str(Object? v, [String fallback = '']) {
  if (v == null) return fallback;
  return v.toString();
}

String? _strOrNull(Object? v) {
  if (v == null) return null;
  final s = v.toString();
  return s.isEmpty ? null : s;
}

double _num(Object? v, [double fallback = 0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

double? _numOrNull(Object? v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v);
  return null;
}

int _int(Object? v, [int fallback = 0]) => _num(v, fallback.toDouble()).round();

bool _bool(Object? v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return fallback;
}

/// Security profile ids understood by `apply_security_profile`.
enum SecurityProfile {
  zeroTrust('zero_trust', 'Zero Trust'),
  balanced('balanced', 'Balanced'),
  viewOnly('view_only', 'View Only');

  const SecurityProfile(this.wireId, this.label);
  final String wireId;
  final String label;

  static SecurityProfile fromWire(String? id) => SecurityProfile.values
      .firstWhere((p) => p.wireId == id, orElse: () => SecurityProfile.balanced);
}

class DaemonLogEntry {
  const DaemonLogEntry({
    required this.time,
    required this.level,
    required this.message,
  });

  factory DaemonLogEntry.fromJson(Object? json) {
    final m = _map(json);
    final rawTime = _str(m['timestamp'] ?? m['time']);
    return DaemonLogEntry(
      time: rawTime,
      level: _str(m['level'], 'INFO'),
      message: _str(m['message']),
    );
  }

  final String time;
  final String level;
  final String message;

  /// Compact `HH:MM:SS` rendering when the daemon supplies an ISO timestamp.
  String get displayTime {
    if (time.isEmpty) return '--:--:--';
    final parsed = DateTime.tryParse(time);
    if (parsed != null) {
      final local = parsed.toLocal();
      final h = local.hour.toString().padLeft(2, '0');
      final m = local.minute.toString().padLeft(2, '0');
      final s = local.second.toString().padLeft(2, '0');
      return '$h:$m:$s';
    }
    return time;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'timestamp': time,
        'level': level,
        'message': message,
      };
}

/// Native DLL / DXGI capture backend status reported under `daemon.native`.
class NativeStatus {
  const NativeStatus({
    this.available = false,
    this.backendLabel = 'HEADLESS',
    this.abiVersion = 0,
    this.lastError = '',
  });

  factory NativeStatus.fromJson(Object? json) {
    final m = _map(json);
    final available = _bool(m['available']);
    return NativeStatus(
      available: available,
      backendLabel: _str(
        m['backendLabel'] ?? m['backend_label'],
        available ? 'DXGI HW' : 'HEADLESS',
      ),
      abiVersion: _int(m['abiVersion'] ?? m['abi_version']),
      lastError: _str(m['lastError'] ?? m['last_error']),
    );
  }

  final bool available;
  final String backendLabel;
  final int abiVersion;
  final String lastError;

  bool get isHeadless => !available;

  String get shortPillLabel => available
      ? (backendLabel.isNotEmpty ? backendLabel : 'DXGI HW')
      : 'HEADLESS';

  Map<String, Object?> toJson() => <String, Object?>{
        'available': available,
        'backendLabel': backendLabel,
        'abiVersion': abiVersion,
        'lastError': lastError,
      };
}

/// Physical or virtual display enumerated by the host daemon.
class DisplayMonitor {
  const DisplayMonitor({
    required this.index,
    required this.name,
    required this.width,
    required this.height,
    this.left = 0,
    this.top = 0,
    this.isPrimary = false,
    this.dpi = 96,
  });

  factory DisplayMonitor.fromJson(Object? json) {
    final m = _map(json);
    final index = _int(m['index']);
    return DisplayMonitor(
      index: index,
      name: _str(m['name'], 'Display ${index + 1}'),
      width: _int(m['width']),
      height: _int(m['height']),
      left: _int(m['left']),
      top: _int(m['top']),
      isPrimary: _bool(m['isPrimary'] ?? m['is_primary']),
      dpi: _int(m['dpi'], 96),
    );
  }

  final int index;
  final String name;
  final int width;
  final int height;
  final int left;
  final int top;
  final bool isPrimary;
  final int dpi;

  String get resolutionLabel =>
      (width > 0 && height > 0) ? '${width}x$height' : 'Unknown';

  Map<String, Object?> toJson() => <String, Object?>{
        'index': index,
        'name': name,
        'width': width,
        'height': height,
        'left': left,
        'top': top,
        'isPrimary': isPrimary,
        'dpi': dpi,
      };
}

/// Live streaming & encoder pipeline telemetry reported under `daemon.stream`.
class StreamStatus {
  const StreamStatus({
    this.active = false,
    this.paused = false,
    this.codec = 'jpeg',
    this.codecPolicy = 'auto',
    this.encoderName = '',
    this.h264Available = false,
    this.hevcAvailable = false,
    this.hwAccel = false,
    this.captureFps = 0,
    this.targetFps = 60,
    this.width = 0,
    this.height = 0,
    this.bitrateKbps = 0,
    this.droppedFrames = 0,
    this.activeMonitorIndex = 0,
    this.cursorEnabled = true,
    this.monitors = const <DisplayMonitor>[],
  });

  factory StreamStatus.fromJson(Object? json) {
    final m = _map(json);
    final rawMonitors = m['monitors'];
    return StreamStatus(
      active: _bool(m['active']),
      paused: _bool(m['paused']),
      codec: _str(m['codec'], 'jpeg'),
      codecPolicy: _str(m['codecPolicy'] ?? m['codec_policy'], 'auto'),
      encoderName: _str(m['encoderName'] ?? m['encoder_name']),
      h264Available: _bool(m['h264Available'] ?? m['h264_available']),
      hevcAvailable: _bool(m['hevcAvailable'] ?? m['hevc_available']),
      hwAccel: _bool(m['hwAccel'] ?? m['hw_accel']),
      captureFps: _num(m['captureFps'] ?? m['capture_fps']),
      targetFps: _int(m['targetFps'] ?? m['target_fps'], 60),
      width: _int(m['width']),
      height: _int(m['height']),
      bitrateKbps: _int(m['bitrateKbps'] ?? m['bitrate_kbps']),
      droppedFrames: _int(m['droppedFrames'] ?? m['dropped_frames']),
      activeMonitorIndex:
          _int(m['activeMonitorIndex'] ?? m['active_monitor_index']),
      cursorEnabled: _bool(m['cursorEnabled'] ?? m['cursor_enabled'], true),
      monitors: rawMonitors is List
          ? rawMonitors.map(DisplayMonitor.fromJson).toList(growable: false)
          : const <DisplayMonitor>[],
    );
  }

  final bool active;
  final bool paused;
  final String codec;
  final String codecPolicy;
  final String encoderName;
  final bool h264Available;
  final bool hevcAvailable;
  final bool hwAccel;
  final double captureFps;
  final int targetFps;
  final int width;
  final int height;
  final int bitrateKbps;
  final int droppedFrames;
  final int activeMonitorIndex;
  final bool cursorEnabled;
  final List<DisplayMonitor> monitors;

  String get resolutionLabel =>
      (width > 0 && height > 0) ? '${width}x$height' : '—';

  String get bitrateMbpsLabel =>
      '${(bitrateKbps / 1000.0).toStringAsFixed(bitrateKbps >= 10000 ? 1 : 2)} Mbps';

  Map<String, Object?> toJson() => <String, Object?>{
        'active': active,
        'paused': paused,
        'codec': codec,
        'codecPolicy': codecPolicy,
        'encoderName': encoderName,
        'h264Available': h264Available,
        'hevcAvailable': hevcAvailable,
        'hwAccel': hwAccel,
        'captureFps': captureFps,
        'targetFps': targetFps,
        'width': width,
        'height': height,
        'bitrateKbps': bitrateKbps,
        'droppedFrames': droppedFrames,
        'activeMonitorIndex': activeMonitorIndex,
        'cursorEnabled': cursorEnabled,
        'monitors': monitors.map((m) => m.toJson()).toList(growable: false),
      };
}

/// Agent self-update state machine as reported by the daemon (`updateState`).
class AgentUpdateState {
  const AgentUpdateState({
    this.state = 'IDLE',
    this.currentVersion,
    this.pendingVersion,
    this.previousVersion,
    this.bootAttempts,
    this.progress,
    this.rolledBack = false,
    this.message,
  });

  factory AgentUpdateState.fromJson(Object? json) {
    final m = _map(json);
    final state = _str(m['state'], 'IDLE').toUpperCase();
    return AgentUpdateState(
      state: state,
      currentVersion: _strOrNull(m['currentVersion'] ?? m['current_version']),
      pendingVersion: _strOrNull(m['pendingVersion'] ?? m['pending_version']),
      previousVersion:
          _strOrNull(m['previousVersion'] ?? m['previous_version']),
      bootAttempts: m['bootAttempts'] == null && m['boot_attempts'] == null
          ? null
          : _int(m['bootAttempts'] ?? m['boot_attempts']),
      progress: _numOrNull(m['progress'])?.clamp(0.0, 1.0).toDouble(),
      rolledBack: _bool(m['rolledBack'] ?? m['rolled_back']) ||
          state.contains('ROLLBACK') ||
          state.contains('ROLLED_BACK'),
      message: _strOrNull(m['message']),
    );
  }

  final String state;
  final String? currentVersion;
  final String? pendingVersion;
  final String? previousVersion;
  final int? bootAttempts;

  /// 0..1 when the daemon reports download/stage progress, else null
  /// (indeterminate).
  final double? progress;
  final bool rolledBack;
  final String? message;

  /// True while an update is being downloaded, staged, or verified.
  bool get inFlight {
    switch (state) {
      case 'DOWNLOADING':
      case 'STAGING':
      case 'STAGED':
      case 'VERIFYING':
      case 'APPLYING':
      case 'PENDING_VERIFY':
      case 'RESTARTING':
        return true;
      default:
        return false;
    }
  }
}

class ConnectedClient {
  const ConnectedClient({
    required this.id,
    required this.name,
    this.ip,
    this.sessionId,
    this.rttMs,
    this.decodeMs,
    this.renderFps,
    this.codec,
    this.aead = false,
    this.trusted = false,
    this.inputEnabled = true,
    this.connectedAt,
  });

  factory ConnectedClient.fromJson(Object? json) {
    final m = _map(json);
    final id = _str(
      m['id'] ??
          m['clientId'] ??
          m['sessionId'] ??
          m['device_id'] ??
          m['deviceId'] ??
          m['ip'],
    );
    final rawName =
        m['device'] ?? m['name'] ?? m['device_name'] ?? m['deviceName'];
    final rawAead = m['aead'];
    final aeadActive = switch (rawAead) {
      bool b => b,
      num n => n != 0,
      String s => s.trim().isNotEmpty &&
          !const <String>{'none', 'false', '0', 'off', 'disabled'}
              .contains(s.trim().toLowerCase()),
      _ => _bool(m['encrypted']),
    } ||
        _bool(m['encrypted']);
    return ConnectedClient(
      id: id,
      name: _str(rawName, id),
      ip: _strOrNull(m['ip'] ?? m['last_ip']),
      sessionId: _strOrNull(m['sessionId'] ?? m['session_id']),
      rttMs: _numOrNull(m['rttMs'] ?? m['rtt_ms']),
      decodeMs: _numOrNull(m['decodeMs'] ?? m['decode_ms']),
      renderFps: _numOrNull(m['renderFps'] ?? m['render_fps']),
      codec: _strOrNull(m['codec']),
      aead: aeadActive,
      trusted: _bool(m['trusted'] ?? m['isTrusted']),
      inputEnabled: _bool(m['inputEnabled'] ?? m['inputAllowed'], true),
      connectedAt: _strOrNull(m['connectedAt'] ?? m['connected_at']),
    );
  }

  final String id;
  final String name;
  final String? ip;
  final String? sessionId;
  final double? rttMs;
  final double? decodeMs;
  final double? renderFps;
  final String? codec;
  final bool aead;
  final bool trusted;
  final bool inputEnabled;
  final String? connectedAt;

  bool get isLiveSession => sessionId != null && sessionId!.isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'device': name,
        'ip': ip,
        'sessionId': sessionId,
        'rttMs': rttMs,
        'decodeMs': decodeMs,
        'renderFps': renderFps,
        'codec': codec,
        'aead': aead,
        'trusted': trusted,
        'inputEnabled': inputEnabled,
        'connectedAt': connectedAt,
      };
}

class BlacklistedDevice {
  const BlacklistedDevice({
    required this.id,
    required this.ip,
    this.mac = '',
    this.device = '',
    this.reason = '',
    this.bannedAt = '',
  });

  factory BlacklistedDevice.fromJson(Object? json) {
    if (json is String) {
      return BlacklistedDevice(id: json, ip: json, device: json);
    }
    final m = _map(json);
    final ip = _str(m['ip']);
    final id = _str(m['id'] ?? m['banId'], ip);
    return BlacklistedDevice(
      id: id,
      ip: ip,
      mac: _str(m['mac']),
      device: _str(m['device'] ?? m['name'], ip.isNotEmpty ? ip : id),
      reason: _str(m['reason']),
      bannedAt: _str(m['bannedAt'] ?? m['banned_at']),
    );
  }

  final String id;
  final String ip;
  final String mac;
  final String device;
  final String reason;
  final String bannedAt;
}

/// Snapshot returned by `GET /api/daemon/state` (`daemon` object).
class DaemonState {
  const DaemonState({
    this.hostname = '',
    this.osName = '',
    this.localIp = '',
    this.port = 8765,
    this.agentVersion,
    this.controlServerVersion = '',
    this.protocol = '',
    this.isRunning = false,
    this.isPaused = false,
    this.agentRttMs,
    this.mdnsEnabled = true,
    this.viewOnlyMode = false,
    this.requireHitlApproval = true,
    this.clipboardSyncAllowed = true,
    this.autoLockOnDisconnect = false,
    this.autoBanIntrusion = true,
    this.subnetGeofenceOnly = true,
    this.autoStartOnBoot = false,
    this.startMinimized = false,
    this.closeToTray = true,
    this.fileTransferEnabled = true,
    this.audioControlEnabled = true,
    this.targetFps = 60,
    this.securityProfile = SecurityProfile.balanced,
    this.pairingPin = '',
    this.pinIssuedAt,
    this.pinTtlSeconds,
    this.requireTls = false,
    this.tlsFingerprint,
    this.wsUri = '',
    this.uptime = '00:00:00',
    this.cpuPercent = 0,
    this.cpuCores = 1,
    this.ramPercent = 0,
    this.ramUsedGb = 0,
    this.ramTotalGb = 0,
    this.diskPercent = 0,
    this.captureFps = 0,
    this.connectedClientsCount = 0,
    this.connectedClients = const [],
    this.blacklistedDevices = const [],
    this.blacklistedCount = 0,
    this.native,
    this.stream,
    this.pendingApprovals,
    this.updateState,
    this.logs = const [],
  });

  factory DaemonState.fromJson(Object? json) {
    final m = _map(json);
    final clients = m['connectedClients'] ?? m['clients'];
    final blacklisted = m['blacklistedDevices'];
    final logs = m['logs'];
    final us = m['updateState'];
    final rawNative = m['native'];
    final rawStream = m['stream'];
    final rawApprovals = m['pendingApprovals'];

    final rawPinIssued = _numOrNull(m['pinIssuedAt'])?.round();
    final normalizedPinIssued =
        (rawPinIssued != null && rawPinIssued > 0) ? rawPinIssued : null;

    final parsedBlacklisted = blacklisted is List
        ? blacklisted.map(BlacklistedDevice.fromJson).toList(growable: false)
        : const <BlacklistedDevice>[];

    return DaemonState(
      hostname: _str(m['hostname']),
      osName: _str(m['osName']),
      localIp: _str(m['localIp']),
      port: _int(m['port'], 8765),
      agentVersion: _strOrNull(m['agentVersion']),
      controlServerVersion: _str(m['controlServerVersion']),
      protocol: _str(m['protocol']),
      isRunning: _bool(m['isRunning']),
      isPaused: _bool(m['isPaused']),
      agentRttMs: _numOrNull(m['agentRttMs']),
      mdnsEnabled: _bool(m['mdnsEnabled'], true),
      viewOnlyMode: _bool(m['viewOnlyMode']),
      requireHitlApproval: _bool(m['requireHitlApproval'], true),
      clipboardSyncAllowed: _bool(m['clipboardSyncAllowed'], true),
      autoLockOnDisconnect: _bool(m['autoLockOnDisconnect']),
      autoBanIntrusion: _bool(m['autoBanIntrusion'], true),
      subnetGeofenceOnly: _bool(m['subnetGeofenceOnly'], true),
      autoStartOnBoot: _bool(m['autoStartOnBoot']),
      startMinimized: _bool(m['startMinimized']),
      closeToTray: _bool(m['closeToTray'], true),
      fileTransferEnabled: _bool(m['fileTransferEnabled'], true),
      audioControlEnabled: _bool(m['audioControlEnabled'], true),
      targetFps: _int(m['targetFps'], 60),
      securityProfile:
          SecurityProfile.fromWire(_strOrNull(m['securityProfile'])),
      pairingPin: _str(m['pairingPin']),
      pinIssuedAt: normalizedPinIssued,
      pinTtlSeconds: _numOrNull(m['pinTtlSeconds'])?.round(),
      requireTls: _bool(m['requireTls']),
      tlsFingerprint: _strOrNull(m['tlsFingerprint']),
      wsUri: _str(m['wsUri']),
      uptime: _str(m['uptime'], '00:00:00'),
      cpuPercent: _num(m['cpuPercent']),
      cpuCores: _int(m['cpuCores'], 1),
      ramPercent: _num(m['ramPercent']),
      ramUsedGb: _num(m['ramUsedGb']),
      ramTotalGb: _num(m['ramTotalGb']),
      diskPercent: _num(m['diskPercent']),
      captureFps: _num(m['captureFps']),
      connectedClientsCount: _int(m['connectedClientsCount']),
      connectedClients: clients is List
          ? clients.map(ConnectedClient.fromJson).toList(growable: false)
          : const [],
      blacklistedDevices: parsedBlacklisted,
      blacklistedCount: parsedBlacklisted.length,
      native: rawNative is Map ? NativeStatus.fromJson(rawNative) : null,
      stream: rawStream is Map ? StreamStatus.fromJson(rawStream) : null,
      pendingApprovals: rawApprovals is List
          ? rawApprovals
              .map(PendingApproval.fromJson)
              .where((p) => p.approvalId.isNotEmpty)
              .toList(growable: false)
          : null,
      updateState: us is Map ? AgentUpdateState.fromJson(us) : null,
      logs: logs is List
          ? logs.map(DaemonLogEntry.fromJson).toList(growable: false)
          : const [],
    );
  }

  final String hostname;
  final String osName;
  final String localIp;
  final int port;
  final String? agentVersion;
  final String controlServerVersion;
  final String protocol;
  final bool isRunning;
  final bool isPaused;
  final double? agentRttMs;
  final bool mdnsEnabled;
  final bool viewOnlyMode;
  final bool requireHitlApproval;
  final bool clipboardSyncAllowed;
  final bool autoLockOnDisconnect;
  final bool autoBanIntrusion;
  final bool subnetGeofenceOnly;
  final bool autoStartOnBoot;
  final bool startMinimized;
  final bool closeToTray;
  final bool fileTransferEnabled;
  final bool audioControlEnabled;
  final int targetFps;
  final SecurityProfile securityProfile;
  final String pairingPin;

  /// Epoch seconds when the current PIN was issued (null when unset or 0).
  final int? pinIssuedAt;

  /// PIN lifetime in seconds (optional extension; UI assumes 900 s).
  final int? pinTtlSeconds;
  final bool requireTls;
  final String? tlsFingerprint;
  final String wsUri;
  final String uptime;
  final double cpuPercent;
  final int cpuCores;
  final double ramPercent;
  final double ramUsedGb;
  final double ramTotalGb;
  final double diskPercent;
  final double captureFps;
  final int connectedClientsCount;
  final List<ConnectedClient> connectedClients;
  final List<BlacklistedDevice> blacklistedDevices;
  final int blacklistedCount;
  final NativeStatus? native;
  final StreamStatus? stream;

  /// Non-null when folded directly into `GET /api/daemon/state` (1 req/tick).
  /// Null on older daemons so the controller falls back to `/api/hitl/pending`.
  final List<PendingApproval>? pendingApprovals;
  final AgentUpdateState? updateState;
  final List<DaemonLogEntry> logs;

  /// Average RTT across live connected viewers (falls back to [agentRttMs]).
  double? get averageClientRttMs {
    final samples = connectedClients
        .map((c) => c.rttMs)
        .whereType<double>()
        .where((r) => r >= 0)
        .toList(growable: false);
    if (samples.isEmpty) return agentRttMs;
    return samples.reduce((a, b) => a + b) / samples.length;
  }

  String toDiagnosticsJson() => const JsonEncoder.withIndent('  ').convert(
        <String, Object?>{
          'hostname': hostname,
          'osName': osName,
          'agentVersion': agentVersion,
          'protocol': protocol,
          'wsUri': wsUri,
          'isRunning': isRunning,
          'isPaused': isPaused,
          'requireTls': requireTls,
          'targetFps': targetFps,
          'captureFps': captureFps,
          'native': native?.toJson(),
          'stream': stream?.toJson(),
          'clients':
              connectedClients.map((c) => c.toJson()).toList(growable: false),
          'diagLogs': logs
              .where((l) {
                final lvl = l.level.toUpperCase();
                return lvl == 'DIAG' || lvl == 'ERROR' || lvl == 'WARN';
              })
              .map((l) => l.toJson())
              .toList(growable: false),
        },
      );
}

/// Subset of `GET /api/setup/info` (`setup` object) used by the pairing card.
class SetupInfo {
  const SetupInfo({
    this.hostname = '',
    this.localIp = '',
    this.daemonPort = 8765,
    this.wsUri = '',
    this.pairingPin = '',
    this.daemonOnline = false,
    this.agentVersion,
    this.controlServerVersion = '',
    this.ainetPairUri = '',
    this.mobilePairUrl = '',
    this.apkDownloadUrl,
  });

  factory SetupInfo.fromJson(Object? json) {
    final m = _map(json);
    return SetupInfo(
      hostname: _str(m['hostname']),
      localIp: _str(m['localIp']),
      daemonPort: _int(m['daemonPort'], 8765),
      wsUri: _str(m['wsUri']),
      pairingPin: _str(m['pairingPin']),
      daemonOnline: _bool(m['daemonOnline']),
      agentVersion: _strOrNull(m['agentVersion']),
      controlServerVersion: _str(m['controlServerVersion']),
      ainetPairUri: _str(m['ainetPairUri']),
      mobilePairUrl: _str(m['mobilePairUrl']),
      apkDownloadUrl: _strOrNull(m['apkDownloadUrl']),
    );
  }

  final String hostname;
  final String localIp;
  final int daemonPort;
  final String wsUri;
  final String pairingPin;
  final bool daemonOnline;
  final String? agentVersion;
  final String controlServerVersion;

  /// `ainet://pair?proto=..&host=..&port=..&pin=..` — the URI encoded in the QR.
  final String ainetPairUri;
  final String mobilePairUrl;
  final String? apkDownloadUrl;
}

/// A high-risk remote command waiting for local (host-side) approval.
class PendingApproval {
  const PendingApproval({
    required this.approvalId,
    required this.command,
    required this.reason,
    required this.createdAt,
    this.expiresAt,
  });

  factory PendingApproval.fromJson(Object? json) {
    final m = _map(json);
    final created = _numOrNull(m['createdAt'] ?? m['created_at']) ?? 0;
    final expires = _numOrNull(m['expiresAt'] ?? m['expires_at']);
    return PendingApproval(
      approvalId: _str(m['approvalId'] ?? m['approval_id'] ?? m['id']),
      command: _str(m['command']),
      reason: _str(m['reason'], 'Requires host confirmation.'),
      createdAt: created.round(),
      expiresAt: expires?.round(),
    );
  }

  /// Daemon-side deadline in the legacy GUI was 29 s.
  static const int defaultTtlSeconds = 29;

  final String approvalId;
  final String command;
  final String reason;

  /// Epoch seconds.
  final int createdAt;

  /// Epoch seconds, or null -> [createdAt] + [defaultTtlSeconds].
  final int? expiresAt;

  int get deadline => expiresAt ?? (createdAt + defaultTtlSeconds);
}

/// Manifest/signature verification status for the latest release.
class UpdateVerification {
  const UpdateVerification({this.ed25519Status = 'unknown', this.reason});

  factory UpdateVerification.fromJson(Object? json) {
    final m = _map(json);
    return UpdateVerification(
      ed25519Status: _str(m['ed25519Status'], 'unknown'),
      reason: _strOrNull(m['ed25519Reason']),
    );
  }

  final String ed25519Status;
  final String? reason;

  bool get isValid => ed25519Status == 'valid' || ed25519Status == 'verified';
  bool get isInvalid => ed25519Status == 'invalid';
  bool get isMissing => ed25519Status == 'missing';
}

/// Condensed `GET /api/update/status` / `POST /api/update/check` for Host Agent.
class UpdateStatus {
  const UpdateStatus({
    this.agentVersion,
    this.agentReachable = false,
    this.latestTag = '',
    this.componentStatus = 'unknown',
    this.channel,
    this.source,
    this.changelog = '',
    this.sha256,
    this.verification = const UpdateVerification(),
    this.state,
    this.remoteCheckError,
  });

  factory UpdateStatus.fromJson(Object? json) {
    final m = _map(json);
    final latest = _map(m['latestRelease']);
    final comps = m['components'] ?? m['checkedComponents'];
    Map<String, Object?> agent = const {};
    if (comps is List) {
      for (final c in comps) {
        final cm = _map(c);
        if (cm['id'] == 'cst-host-agent') {
          agent = cm;
          break;
        }
      }
    }
    final us = m['agentUpdateState'] ?? agent['updateState'];
    final rawStatus = _str(agent['status']);
    final resolvedStatus = rawStatus.isNotEmpty
        ? rawStatus
        : (m.containsKey('updateAvailable')
            ? (_bool(m['updateAvailable']) ? 'available' : 'up_to_date')
            : 'unknown');

    final UpdateVerification verification;
    if (m.containsKey('ed25519Status') &&
        latest['verification'] == null &&
        _str(agent['ed25519Status']).isEmpty) {
      verification = UpdateVerification(
        ed25519Status: _str(m['ed25519Status'], 'unknown'),
        reason: _strOrNull(m['ed25519Reason']),
      );
    } else if (latest['verification'] != null) {
      verification = UpdateVerification.fromJson(latest['verification']);
    } else {
      verification = UpdateVerification(
        ed25519Status: _str(m['ed25519Status'] ?? agent['ed25519Status'], 'unknown'),
        reason: _strOrNull(m['ed25519Reason'] ?? agent['ed25519Reason']),
      );
    }

    return UpdateStatus(
      agentVersion: _strOrNull(m['agentVersion'] ?? agent['currentVersion']),
      agentReachable: _bool(m['agentReachable'] ?? agent['agentReachable']),
      latestTag: _str(
        m['latestVersion'] ?? latest['tag'] ?? agent['latestVersion'],
      ),
      componentStatus: resolvedStatus,
      channel: _strOrNull(m['channel'] ?? latest['channel']),
      source: _strOrNull(m['source'] ?? latest['source']),
      changelog: _str(
        m['changelog'] ??
            m['releaseNotes'] ??
            agent['changelog'] ??
            latest['releaseNotes'],
      ),
      sha256: _strOrNull(m['sha256'] ?? agent['sha256']),
      verification: verification,
      state: us is Map ? AgentUpdateState.fromJson(us) : null,
      remoteCheckError:
          _strOrNull(m['remoteCheckError'] ?? latest['remoteCheckError']),
    );
  }

  final String? agentVersion;
  final bool agentReachable;
  final String latestTag;

  /// 'available' | 'up_to_date' | 'offline' | 'unknown'.
  final String componentStatus;
  final String? channel;
  final String? source;
  final String changelog;
  final String? sha256;
  final UpdateVerification verification;
  final AgentUpdateState? state;
  final String? remoteCheckError;

  bool get updateAvailable => componentStatus == 'available';

  UpdateStatus copyWith({String? remoteCheckError}) => UpdateStatus(
        agentVersion: agentVersion,
        agentReachable: agentReachable,
        latestTag: latestTag,
        componentStatus: componentStatus,
        channel: channel,
        source: source,
        changelog: changelog,
        sha256: sha256,
        verification: verification,
        state: state,
        remoteCheckError: remoteCheckError ?? this.remoteCheckError,
      );
}

/// Result of `POST /api/update/execute` (returned for both 2xx and error
/// bodies; the daemon uses 409/501/502/503 with a JSON body).
class UpdateExecuteResult {
  const UpdateExecuteResult({
    required this.success,
    this.updateStatus = '',
    this.error,
    this.requiresManualUpdate = false,
    this.logs = const [],
    this.state,
  });

  factory UpdateExecuteResult.fromJson(Object? json) {
    final m = _map(json);
    final logs = m['logs'];
    final us = m['updateState'];
    return UpdateExecuteResult(
      success: _bool(m['success']),
      updateStatus: _str(m['updateStatus']),
      error: _strOrNull(m['error']),
      requiresManualUpdate: _bool(m['requiresManualUpdate']),
      logs: logs is List
          ? logs.map((e) => e.toString()).toList(growable: false)
          : const [],
      state: us is Map ? AgentUpdateState.fromJson(us) : null,
    );
  }

  final bool success;
  final String updateStatus;
  final String? error;
  final bool requiresManualUpdate;
  final List<String> logs;
  final AgentUpdateState? state;
}
