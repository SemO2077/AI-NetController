import 'package:ainet_host_ui/api/daemon_api.dart';
import 'package:ainet_host_ui/models/models.dart';

class RecordedAction {
  const RecordedAction(this.action, this.payload);
  final String action;
  final Map<String, Object?> payload;
}

class RecordedHitlDecision {
  const RecordedHitlDecision(this.approvalId, this.approved);
  final String approvalId;
  final bool approved;
}

/// Deterministic in-memory [DaemonApi] fake for unit and widget tests.
class FakeDaemonApi implements DaemonApi {
  FakeDaemonApi({
    Uri? baseUri,
    DaemonState? initialDaemon,
    SetupInfo? initialSetup,
    UpdateStatus? initialUpdateStatus,
    List<PendingApproval>? initialPendingApprovals,
    this.nextRotatedPin = '918273',
    this.clock,
  })  : baseUri = baseUri ?? Uri.parse('http://127.0.0.1:3000'),
        daemon = initialDaemon ??
            const DaemonState(
              hostname: 'WORKSTATION-01',
              osName: 'Windows_NT 10.0.26300 (x64)',
              localIp: '192.168.1.23',
              port: 8765,
              agentVersion: '0.130.0',
              controlServerVersion: '0.130.0',
              protocol: '3',
              isRunning: true,
              isPaused: false,
              agentRttMs: 4,
              mdnsEnabled: true,
              viewOnlyMode: false,
              requireHitlApproval: true,
              clipboardSyncAllowed: true,
              autoLockOnDisconnect: false,
              autoBanIntrusion: true,
              subnetGeofenceOnly: true,
              autoStartOnBoot: false,
              fileTransferEnabled: true,
              audioControlEnabled: true,
              targetFps: 60,
              securityProfile: SecurityProfile.balanced,
              pairingPin: '482915',
              pinIssuedAt: 1700000000,
              pinTtlSeconds: 900,
              requireTls: true,
              tlsFingerprint: 'AB:CD:EF:01:23:45',
              wsUri: 'wss://192.168.1.23:8765',
              uptime: '02:14:09',
              cpuPercent: 34,
              cpuCores: 16,
              ramPercent: 52,
              ramUsedGb: 16.6,
              ramTotalGb: 32.0,
              diskPercent: 41,
              captureFps: 58,
              connectedClientsCount: 2,
              connectedClients: <ConnectedClient>[
                ConnectedClient(
                  id: 'pixel-9',
                  name: 'Pixel 9 Pro',
                  ip: '192.168.1.44',
                  sessionId: 'sess-1',
                  rttMs: 12,
                  decodeMs: 4.5,
                  codec: 'h264',
                  aead: true,
                  trusted: true,
                  inputEnabled: true,
                ),
              ],
              blacklistedDevices: <BlacklistedDevice>[
                BlacklistedDevice(
                  id: 'BAN-0001',
                  ip: '192.168.1.99',
                  device: 'Rogue Phone',
                  reason: 'Repeated auth failure',
                ),
              ],
              blacklistedCount: 1,
              native: NativeStatus(
                available: true,
                backendLabel: 'DXGI HW',
                abiVersion: 1,
              ),
              stream: StreamStatus(
                active: true,
                paused: false,
                codec: 'h264',
                codecPolicy: 'auto',
                encoderName: 'NVENC H.264',
                h264Available: true,
                hevcAvailable: true,
                hwAccel: true,
                captureFps: 58,
                targetFps: 60,
                width: 1920,
                height: 1080,
                bitrateKbps: 12400,
                droppedFrames: 0,
                activeMonitorIndex: 0,
                cursorEnabled: true,
                monitors: <DisplayMonitor>[
                  DisplayMonitor(
                    index: 0,
                    name: 'DISPLAY1 (Primary)',
                    width: 1920,
                    height: 1080,
                    isPrimary: true,
                    dpi: 96,
                  ),
                  DisplayMonitor(
                    index: 1,
                    name: 'DISPLAY2 (Side)',
                    width: 2560,
                    height: 1440,
                    left: 1920,
                    dpi: 120,
                  ),
                ],
              ),
              logs: <DaemonLogEntry>[
                DaemonLogEntry(
                  time: '12:00:01',
                  level: 'SECURITY',
                  message: 'Host Daemon initialized on WORKSTATION-01',
                ),
                DaemonLogEntry(
                  time: '12:00:02',
                  level: 'DIAG',
                  message: 'DXGI duplication active on monitor #0',
                ),
              ],
            ),
        setup = initialSetup ??
            const SetupInfo(
              hostname: 'WORKSTATION-01',
              localIp: '192.168.1.23',
              daemonPort: 8765,
              wsUri: 'wss://192.168.1.23:8765',
              pairingPin: '482915',
              daemonOnline: true,
              agentVersion: '0.130.0',
              controlServerVersion: '0.130.0',
              ainetPairUri:
                  'ainet://pair?proto=wss&host=192.168.1.23&port=8765&pin=482915',
            ),
        updateStatus = initialUpdateStatus ??
            const UpdateStatus(
              agentVersion: 'v0.130.0',
              agentReachable: true,
              latestTag: 'v0.131.0',
              componentStatus: 'available',
              channel: 'stable',
              source: 'github',
              changelog: 'Zero-copy DXGI capture improvements and bug fixes.',
              sha256:
                  'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
              verification: UpdateVerification(
                ed25519Status: 'valid',
                reason: 'Signature verified against pinned key.',
              ),
            ),
        pendingApprovals =
            List<PendingApproval>.of(initialPendingApprovals ?? const []);

  @override
  final Uri baseUri;

  final DateTime Function()? clock;
  DaemonState daemon;
  SetupInfo setup;
  UpdateStatus updateStatus;
  UpdateStatus? checkUpdatesResponse;
  UpdateExecuteResult? executeUpdateResponse;
  List<PendingApproval> pendingApprovals;
  String nextRotatedPin;

  final List<RecordedAction> actions = <RecordedAction>[];
  final List<RecordedHitlDecision> hitlDecisions = <RecordedHitlDecision>[];
  int updateCheckCount = 0;
  int updateExecuteCount = 0;
  bool disposed = false;

  int get _nowEpoch =>
      (clock ?? () => DateTime.fromMillisecondsSinceEpoch(1700000100 * 1000))()
          .millisecondsSinceEpoch ~/
      1000;

  @override
  Future<DaemonState> getDaemonState() async => daemon;

  @override
  Future<SetupInfo> getSetupInfo() async => setup;

  @override
  Future<List<PendingApproval>> getPendingApprovals() async =>
      List<PendingApproval>.unmodifiable(pendingApprovals);

  @override
  Future<bool> resolveApproval(
    String approvalId, {
    required bool approved,
  }) async {
    hitlDecisions.add(RecordedHitlDecision(approvalId, approved));
    final before = pendingApprovals.length;
    pendingApprovals.removeWhere((p) => p.approvalId == approvalId);
    return pendingApprovals.length < before;
  }

  @override
  Future<UpdateStatus> getUpdateStatus() async => updateStatus;

  @override
  Future<UpdateStatus> checkForUpdates() async {
    updateCheckCount++;
    if (checkUpdatesResponse != null) {
      updateStatus = checkUpdatesResponse!;
    }
    return updateStatus;
  }

  @override
  Future<UpdateExecuteResult> executeUpdate({
    String componentId = 'cst-host-agent',
    bool force = false,
  }) async {
    updateExecuteCount++;
    final res = executeUpdateResponse ??
        const UpdateExecuteResult(
          success: true,
          updateStatus: 'applying',
          logs: <String>[
            '[HOST AGENT] Verified Ed25519 signature for v0.131.0',
            '[HOST AGENT] Downloading staged package (45%)...',
          ],
          state: AgentUpdateState(
            state: 'DOWNLOADING',
            currentVersion: 'v0.130.0',
            pendingVersion: 'v0.131.0',
            progress: 0.45,
            message: 'Downloading release artifact...',
          ),
        );
    if (res.state != null) {
      updateStatus = UpdateStatus(
        agentVersion: updateStatus.agentVersion,
        agentReachable: updateStatus.agentReachable,
        latestTag: updateStatus.latestTag,
        componentStatus: updateStatus.componentStatus,
        channel: updateStatus.channel,
        source: updateStatus.source,
        changelog: updateStatus.changelog,
        sha256: updateStatus.sha256,
        verification: updateStatus.verification,
        state: res.state,
      );
      daemon = _copyDaemon(updateState: res.state);
    }
    return res;
  }

  @override
  Future<DaemonState> sendDaemonAction(
    String action, [
    Map<String, Object?> payload = const {},
  ]) async {
    actions.add(RecordedAction(action, payload));
    switch (action) {
      case 'toggle_pause':
        daemon = _copyDaemon(isPaused: !daemon.isPaused);
      case 'toggle_hitl':
        daemon =
            _copyDaemon(requireHitlApproval: !daemon.requireHitlApproval);
      case 'toggle_view_only':
        daemon = _copyDaemon(viewOnlyMode: !daemon.viewOnlyMode);
      case 'toggle_clipboard_sync':
        daemon =
            _copyDaemon(clipboardSyncAllowed: !daemon.clipboardSyncAllowed);
      case 'toggle_auto_ban':
        daemon = _copyDaemon(autoBanIntrusion: !daemon.autoBanIntrusion);
      case 'toggle_subnet_geofence':
        daemon = _copyDaemon(subnetGeofenceOnly: !daemon.subnetGeofenceOnly);
      case 'toggle_auto_lock':
        daemon =
            _copyDaemon(autoLockOnDisconnect: !daemon.autoLockOnDisconnect);
      case 'toggle_file_transfer':
        daemon =
            _copyDaemon(fileTransferEnabled: !daemon.fileTransferEnabled);
      case 'toggle_audio_control':
        daemon =
            _copyDaemon(audioControlEnabled: !daemon.audioControlEnabled);
      case 'toggle_mdns':
        daemon = _copyDaemon(mdnsEnabled: !daemon.mdnsEnabled);
      case 'toggle_autostart':
        daemon = _copyDaemon(autoStartOnBoot: !daemon.autoStartOnBoot);
      case 'set_target_fps':
        final fps = (payload['fps'] as num?)?.toInt();
        if (fps != null) {
          daemon = _copyDaemon(
            targetFps: fps,
            stream: _copyStream(targetFps: fps),
          );
        }
      case 'select_monitor':
        final mon = (payload['monitor'] as num?)?.toInt();
        if (mon != null) {
          daemon = _copyDaemon(stream: _copyStream(activeMonitorIndex: mon));
        }
      case 'set_codec_policy':
        final pol = payload['policy']?.toString();
        if (pol != null) {
          daemon = _copyDaemon(stream: _copyStream(codecPolicy: pol));
        }
      case 'toggle_cursor_capture':
        final enabled = payload['enabled'] as bool? ??
            !(daemon.stream?.cursorEnabled ?? true);
        daemon = _copyDaemon(stream: _copyStream(cursorEnabled: enabled));
      case 'force_keyframe':
      case 'restart_capture':
      case 'probe_encoders':
      case 'run_diagnostics':
        break;
      case 'toggle_client_trust':
        final id = payload['clientId']?.toString() ?? '';
        daemon = _copyDaemon(
          connectedClients: daemon.connectedClients
              .map((c) => c.id == id
                  ? ConnectedClient(
                      id: c.id,
                      name: c.name,
                      ip: c.ip,
                      sessionId: c.sessionId,
                      rttMs: c.rttMs,
                      decodeMs: c.decodeMs,
                      renderFps: c.renderFps,
                      codec: c.codec,
                      aead: c.aead,
                      trusted: !c.trusted,
                      inputEnabled: c.inputEnabled,
                      connectedAt: c.connectedAt,
                    )
                  : c)
              .toList(growable: false),
        );
      case 'toggle_client_input':
        final id = payload['clientId']?.toString() ?? '';
        daemon = _copyDaemon(
          connectedClients: daemon.connectedClients
              .map((c) => c.id == id
                  ? ConnectedClient(
                      id: c.id,
                      name: c.name,
                      ip: c.ip,
                      sessionId: c.sessionId,
                      rttMs: c.rttMs,
                      decodeMs: c.decodeMs,
                      renderFps: c.renderFps,
                      codec: c.codec,
                      aead: c.aead,
                      trusted: c.trusted,
                      inputEnabled: !c.inputEnabled,
                      connectedAt: c.connectedAt,
                    )
                  : c)
              .toList(growable: false),
        );
      case 'disconnect_client':
        final id = payload['clientId']?.toString() ?? '';
        daemon = _copyDaemon(
          connectedClients: daemon.connectedClients
              .where((c) => c.id != id)
              .toList(growable: false),
        );
      case 'blacklist_client':
        final ip = payload['ip']?.toString() ?? '';
        final nextBans = <BlacklistedDevice>[
          ...daemon.blacklistedDevices,
          BlacklistedDevice(
            id: 'BAN-${daemon.blacklistedDevices.length + 1}',
            ip: ip,
            device: payload['device']?.toString() ?? ip,
            reason: payload['reason']?.toString() ?? '',
          ),
        ];
        daemon = _copyDaemon(
          blacklistedDevices: nextBans,
          blacklistedCount: nextBans.length,
        );
      case 'unban_device':
        final banId = payload['banId']?.toString() ?? '';
        final nextBans = daemon.blacklistedDevices
            .where((b) => b.id != banId)
            .toList(growable: false);
        daemon = _copyDaemon(
          blacklistedDevices: nextBans,
          blacklistedCount: nextBans.length,
        );
      case 'clear_blacklist':
        daemon = _copyDaemon(
          blacklistedDevices: const <BlacklistedDevice>[],
          blacklistedCount: 0,
        );
      case 'update_port':
        final port = (payload['port'] as num?)?.toInt();
        if (port != null) daemon = _copyDaemon(port: port);
      case 'rotate_pin':
        daemon = _copyDaemon(
          pairingPin: nextRotatedPin,
          pinIssuedAt: _nowEpoch,
        );
        setup = SetupInfo(
          hostname: setup.hostname,
          localIp: setup.localIp,
          daemonPort: setup.daemonPort,
          wsUri: setup.wsUri,
          pairingPin: nextRotatedPin,
          daemonOnline: setup.daemonOnline,
          agentVersion: setup.agentVersion,
          controlServerVersion: setup.controlServerVersion,
          ainetPairUri:
              'ainet://pair?proto=wss&host=${daemon.localIp}&port=${daemon.port}&pin=$nextRotatedPin',
        );
      case 'apply_security_profile':
        final wire = payload['profile']?.toString();
        final profile = SecurityProfile.fromWire(wire);
        if (profile == SecurityProfile.zeroTrust) {
          daemon = _copyDaemon(
            securityProfile: profile,
            requireHitlApproval: true,
            autoBanIntrusion: true,
            subnetGeofenceOnly: true,
            clipboardSyncAllowed: false,
            viewOnlyMode: false,
          );
        } else if (profile == SecurityProfile.viewOnly) {
          daemon = _copyDaemon(
            securityProfile: profile,
            viewOnlyMode: true,
            requireHitlApproval: true,
            clipboardSyncAllowed: false,
          );
        } else {
          daemon = _copyDaemon(
            securityProfile: SecurityProfile.balanced,
            viewOnlyMode: false,
            requireHitlApproval: true,
            clipboardSyncAllowed: true,
            autoBanIntrusion: true,
          );
        }
      case 'panic_disconnect':
        daemon = _copyDaemon(connectedClientsCount: 0);
      case 'clear_logs':
        daemon = _copyDaemon(logs: const <DaemonLogEntry>[]);
    }
    return daemon;
  }

  StreamStatus? _copyStream({
    int? targetFps,
    int? activeMonitorIndex,
    String? codecPolicy,
    bool? cursorEnabled,
  }) {
    final s = daemon.stream;
    if (s == null) return null;
    return StreamStatus(
      active: s.active,
      paused: s.paused,
      codec: s.codec,
      codecPolicy: codecPolicy ?? s.codecPolicy,
      encoderName: s.encoderName,
      h264Available: s.h264Available,
      hevcAvailable: s.hevcAvailable,
      hwAccel: s.hwAccel,
      captureFps: s.captureFps,
      targetFps: targetFps ?? s.targetFps,
      width: s.width,
      height: s.height,
      bitrateKbps: s.bitrateKbps,
      droppedFrames: s.droppedFrames,
      activeMonitorIndex: activeMonitorIndex ?? s.activeMonitorIndex,
      cursorEnabled: cursorEnabled ?? s.cursorEnabled,
      monitors: s.monitors,
    );
  }

  DaemonState _copyDaemon({
    int? port,
    bool? isPaused,
    bool? mdnsEnabled,
    bool? viewOnlyMode,
    bool? requireHitlApproval,
    bool? clipboardSyncAllowed,
    bool? autoLockOnDisconnect,
    bool? autoBanIntrusion,
    bool? subnetGeofenceOnly,
    bool? autoStartOnBoot,
    bool? fileTransferEnabled,
    bool? audioControlEnabled,
    int? targetFps,
    SecurityProfile? securityProfile,
    String? pairingPin,
    int? pinIssuedAt,
    int? connectedClientsCount,
    List<ConnectedClient>? connectedClients,
    List<BlacklistedDevice>? blacklistedDevices,
    int? blacklistedCount,
    NativeStatus? native,
    StreamStatus? stream,
    AgentUpdateState? updateState,
    List<DaemonLogEntry>? logs,
  }) {
    return DaemonState(
      hostname: daemon.hostname,
      osName: daemon.osName,
      localIp: daemon.localIp,
      port: port ?? daemon.port,
      agentVersion: daemon.agentVersion,
      controlServerVersion: daemon.controlServerVersion,
      protocol: daemon.protocol,
      isRunning: daemon.isRunning,
      isPaused: isPaused ?? daemon.isPaused,
      agentRttMs: daemon.agentRttMs,
      mdnsEnabled: mdnsEnabled ?? daemon.mdnsEnabled,
      viewOnlyMode: viewOnlyMode ?? daemon.viewOnlyMode,
      requireHitlApproval: requireHitlApproval ?? daemon.requireHitlApproval,
      clipboardSyncAllowed: clipboardSyncAllowed ?? daemon.clipboardSyncAllowed,
      autoLockOnDisconnect: autoLockOnDisconnect ?? daemon.autoLockOnDisconnect,
      autoBanIntrusion: autoBanIntrusion ?? daemon.autoBanIntrusion,
      subnetGeofenceOnly: subnetGeofenceOnly ?? daemon.subnetGeofenceOnly,
      autoStartOnBoot: autoStartOnBoot ?? daemon.autoStartOnBoot,
      startMinimized: daemon.startMinimized,
      closeToTray: daemon.closeToTray,
      fileTransferEnabled: fileTransferEnabled ?? daemon.fileTransferEnabled,
      audioControlEnabled: audioControlEnabled ?? daemon.audioControlEnabled,
      targetFps: targetFps ?? daemon.targetFps,
      securityProfile: securityProfile ?? daemon.securityProfile,
      pairingPin: pairingPin ?? daemon.pairingPin,
      pinIssuedAt: pinIssuedAt ?? daemon.pinIssuedAt,
      pinTtlSeconds: daemon.pinTtlSeconds,
      requireTls: daemon.requireTls,
      tlsFingerprint: daemon.tlsFingerprint,
      wsUri: daemon.wsUri,
      uptime: daemon.uptime,
      cpuPercent: daemon.cpuPercent,
      cpuCores: daemon.cpuCores,
      ramPercent: daemon.ramPercent,
      ramUsedGb: daemon.ramUsedGb,
      ramTotalGb: daemon.ramTotalGb,
      diskPercent: daemon.diskPercent,
      captureFps: daemon.captureFps,
      connectedClientsCount:
          connectedClientsCount ?? daemon.connectedClientsCount,
      connectedClients: connectedClients ?? daemon.connectedClients,
      blacklistedDevices: blacklistedDevices ?? daemon.blacklistedDevices,
      blacklistedCount: blacklistedCount ?? daemon.blacklistedCount,
      native: native ?? daemon.native,
      stream: stream ?? daemon.stream,
      pendingApprovals: daemon.pendingApprovals,
      updateState: updateState ?? daemon.updateState,
      logs: logs ?? daemon.logs,
    );
  }

  @override
  void dispose() {
    disposed = true;
  }
}
