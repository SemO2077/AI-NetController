// Plain-Dart models mirroring the JSON shapes of the daemon control API
// (see apps/web/server.ts: getRealDaemonSnapshot, /api/setup/info,
// /api/update/*). Parsing is deliberately tolerant: unknown keys are ignored
// and missing keys fall back to safe defaults so a newer/older daemon never
// crashes the UI.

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
    return DaemonLogEntry(
      time: _str(m['time']),
      level: _str(m['level'], 'INFO'),
      message: _str(m['message']),
    );
  }

  final String time;
  final String level;
  final String message;
}

/// Agent self-update state machine as reported by the daemon
/// (`updateState`, schema board #17).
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
  const ConnectedClient({required this.id, required this.name, this.ip});

  factory ConnectedClient.fromJson(Object? json) {
    final m = _map(json);
    final id = _str(m['id'] ?? m['clientId'] ?? m['device_id'] ?? m['deviceId']);
    return ConnectedClient(
      id: id,
      name: _str(m['name'] ?? m['device_name'] ?? m['deviceName'], id),
      ip: _strOrNull(m['ip'] ?? m['last_ip']),
    );
  }

  final String id;
  final String name;
  final String? ip;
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
    this.blacklistedCount = 0,
    this.updateState,
    this.logs = const [],
  });

  factory DaemonState.fromJson(Object? json) {
    final m = _map(json);
    final clients = m['connectedClients'];
    final blacklisted = m['blacklistedDevices'];
    final logs = m['logs'];
    final us = m['updateState'];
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
      securityProfile: SecurityProfile.fromWire(_strOrNull(m['securityProfile'])),
      pairingPin: _str(m['pairingPin']),
      pinIssuedAt: _numOrNull(m['pinIssuedAt'])?.round(),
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
      blacklistedCount: blacklisted is List ? blacklisted.length : 0,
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

  /// Epoch seconds when the current PIN was issued (optional extension).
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
  final int blacklistedCount;
  final AgentUpdateState? updateState;
  final List<DaemonLogEntry> logs;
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
}

/// Condensed `GET /api/update/status` for the Host Agent component.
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
    return UpdateStatus(
      agentVersion: _strOrNull(m['agentVersion'] ?? agent['currentVersion']),
      agentReachable: _bool(m['agentReachable'] ?? agent['agentReachable']),
      latestTag: _str(latest['tag'] ?? agent['latestVersion']),
      componentStatus: _str(agent['status'], 'unknown'),
      channel: _strOrNull(latest['channel']),
      source: _strOrNull(latest['source']),
      changelog: _str(agent['changelog'] ?? latest['releaseNotes']),
      sha256: _strOrNull(agent['sha256']),
      verification: latest['verification'] != null
          ? UpdateVerification.fromJson(latest['verification'])
          : UpdateVerification(
              ed25519Status: _str(agent['ed25519Status'], 'unknown'),
              reason: _strOrNull(agent['ed25519Reason']),
            ),
      state: us is Map ? AgentUpdateState.fromJson(us) : null,
      remoteCheckError: _strOrNull(m['remoteCheckError']),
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
