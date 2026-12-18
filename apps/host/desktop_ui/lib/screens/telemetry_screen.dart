import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller/host_controller.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';
import '../widgets/telemetry_gauge.dart';

/// Live host telemetry dashboard: offline recovery hero, FPS/clients/CPU/RAM
/// gauges, daemon controls, interactive per-client session rows, and filterable
/// audit log console.
class TelemetryScreen extends StatelessWidget {
  const TelemetryScreen({super.key, required this.controller});

  final HostController controller;

  static const double kMaxConcurrentClients = 16.0;

  Future<void> _confirmPanicDisconnect(BuildContext context) async {
    final palette = CyberPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: palette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: palette.accent, width: 1.5),
        ),
        title: Row(
          children: <Widget>[
            Icon(Icons.power_settings_new, color: palette.accent),
            const SizedBox(width: 8),
            const Text('Confirm Panic Disconnect'),
          ],
        ),
        content: const Text(
          'This immediately terminates all active remote viewer sessions and clears control intake. Continue?',
        ),
        actions: <Widget>[
          OutlinedButton(
            key: const Key('panic_cancel_button'),
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('panic_confirm_button'),
            style: FilledButton.styleFrom(
              backgroundColor: palette.accent,
              foregroundColor: palette.onAccent,
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Disconnect All'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await controller.panicDisconnect();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller.telemetryRevision,
        controller.connectionRevision,
        controller.securityRevision,
      ]),
      builder: (context, _) {
        final palette = CyberPalette.of(context);
        final d = controller.daemon;
        final online = controller.connected && d.isRunning;
        final fpsTarget = d.targetFps > 0 ? d.targetFps.toDouble() : 60.0;
        final fpsFraction = (d.captureFps / fpsTarget).clamp(0.0, 1.0);
        final clientsFraction =
            (d.connectedClientsCount / kMaxConcurrentClients).clamp(0.0, 1.0);
        final histRev = controller.telemetryRevision.value;
        final fpsSubtitle = d.isPaused
            ? 'Intake paused'
            : (d.native != null
                ? d.native!.shortPillLabel
                : (online ? 'Capture active' : 'Offline'));

        return ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            if (!controller.connected && !controller.initialLoading) ...<Widget>[
              _OfflineRecoveryHero(
                controller: controller,
                errorMessage: controller.connectionError,
              ),
              const SizedBox(height: 16),
            ],
            RepaintBoundary(
              child: _HostSummaryHeader(
                controller: controller,
                daemon: d,
                onPanic: () => _confirmPanicDisconnect(context),
              ),
            ),
            const SizedBox(height: 16),
            LayoutBuilder(
              builder: (context, constraints) {
                final crossAxisCount = constraints.maxWidth >= 780 ? 4 : 2;
                const spacing = 14.0;
                final cardWidth =
                    (constraints.maxWidth - spacing * (crossAxisCount - 1)) /
                        crossAxisCount;
                return Wrap(
                  spacing: spacing,
                  runSpacing: spacing,
                  children: <Widget>[
                    SizedBox(
                      width: cardWidth,
                      child: TelemetryGaugeCard(
                        key: const Key('gauge_fps'),
                        label: 'Capture FPS',
                        valueText: d.captureFps.toStringAsFixed(0),
                        unit: '/ ${d.targetFps} fps',
                        fraction: fpsFraction,
                        accentColor: (d.native?.isHeadless ?? false)
                            ? palette.accent
                            : palette.primary,
                        subtitle: fpsSubtitle,
                        history: controller.fpsHistory,
                        historyRevision: histRev,
                        maxHistoryValue: fpsTarget,
                      ),
                    ),
                    SizedBox(
                      width: cardWidth,
                      child: TelemetryGaugeCard(
                        key: const Key('gauge_clients'),
                        label: 'Clients',
                        valueText: '${d.connectedClientsCount}',
                        unit: '/ ${kMaxConcurrentClients.round()} max',
                        fraction: clientsFraction,
                        accentColor: palette.success,
                        subtitle:
                            '${d.connectedClients.length} paired device(s)',
                        reserveSparklineSpace: true,
                      ),
                    ),
                    SizedBox(
                      width: cardWidth,
                      child: TelemetryGaugeCard(
                        key: const Key('gauge_cpu'),
                        label: 'Host CPU',
                        valueText: d.cpuPercent.toStringAsFixed(0),
                        unit: '%',
                        fraction: (d.cpuPercent / 100.0).clamp(0.0, 1.0),
                        accentColor: d.cpuPercent >= 85
                            ? palette.accent
                            : (d.cpuPercent >= 65
                                ? palette.warning
                                : palette.secondary),
                        subtitle: '${d.cpuCores} logical cores',
                        history: controller.cpuHistory,
                        historyRevision: histRev,
                        maxHistoryValue: 100,
                      ),
                    ),
                    SizedBox(
                      width: cardWidth,
                      child: TelemetryGaugeCard(
                        key: const Key('gauge_ram'),
                        label: 'Host RAM',
                        valueText: d.ramPercent.toStringAsFixed(0),
                        unit: '%',
                        fraction: (d.ramPercent / 100.0).clamp(0.0, 1.0),
                        accentColor: d.ramPercent >= 85
                            ? palette.accent
                            : palette.sky,
                        subtitle:
                            '${d.ramUsedGb.toStringAsFixed(1)} / ${d.ramTotalGb.toStringAsFixed(1)} GB',
                        history: controller.ramHistory,
                        historyRevision: histRev,
                        maxHistoryValue: 100,
                      ),
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 16),
            LayoutBuilder(
              builder: (context, constraints) {
                final sideBySide = constraints.maxWidth >= 780;
                final clientsCard = RepaintBoundary(
                  child: _PairedClientsCard(
                    daemon: d,
                    actionsEnabled: online && !controller.busyAction,
                    onToggleTrust: controller.toggleClientTrust,
                    onToggleInput: controller.toggleClientInput,
                    onDisconnect: controller.disconnectClient,
                    onBlacklist: controller.blacklistClient,
                  ),
                );
                final logsCard = RepaintBoundary(
                  child: _AuditLogCard(
                    logs: d.logs,
                    onClear: (online && !controller.busyAction)
                        ? controller.clearLogs
                        : null,
                  ),
                );
                if (sideBySide) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(flex: 2, child: clientsCard),
                      const SizedBox(width: 14),
                      Expanded(flex: 3, child: logsCard),
                    ],
                  );
                }
                return Column(
                  children: <Widget>[
                    clientsCard,
                    const SizedBox(height: 14),
                    logsCard,
                  ],
                );
              },
            ),
          ],
        );
      },
    );
  }
}

class _OfflineRecoveryHero extends StatelessWidget {
  const _OfflineRecoveryHero({
    required this.controller,
    this.errorMessage,
  });

  final HostController controller;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return GlassCard(
      key: const Key('offline_recovery_hero'),
      borderColor: palette.accent,
      child: Wrap(
        spacing: 16,
        runSpacing: 12,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.cloud_off, color: palette.accent, size: 28),
              const SizedBox(width: 12),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Host Daemon Offline',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            color: palette.accent,
                          ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      errorMessage ??
                          'Could not reach ${controller.controlBaseUri}. Start the local daemon or check the API URL in Settings.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.icon(
                key: const Key('start_local_daemon_button'),
                onPressed: controller.startingDaemon
                    ? null
                    : controller.startLocalDaemon,
                icon: const Icon(Icons.play_arrow, size: 18),
                label: Text(
                  controller.startingDaemon
                      ? 'Starting...'
                      : 'Start Local Daemon',
                ),
              ),
              OutlinedButton.icon(
                key: const Key('offline_retry_button'),
                onPressed: controller.refreshAll,
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('Retry'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _HostSummaryHeader extends StatelessWidget {
  const _HostSummaryHeader({
    required this.controller,
    required this.daemon,
    required this.onPanic,
  });

  final HostController controller;
  final DaemonState daemon;
  final VoidCallback onPanic;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final online = controller.connected && daemon.isRunning;
    final rtt = daemon.averageClientRttMs;

    return GlassCard(
      highlighted: online,
      child: Wrap(
        spacing: 16,
        runSpacing: 12,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    daemon.hostname.isNotEmpty
                        ? daemon.hostname
                        : 'Host Workstation',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  StatusPill(
                    label: online
                        ? (daemon.isPaused ? 'PAUSED' : 'ONLINE')
                        : 'OFFLINE',
                    color: online
                        ? (daemon.isPaused ? palette.warning : palette.success)
                        : palette.accent,
                    icon: online ? Icons.bolt : Icons.cloud_off,
                  ),
                  if (daemon.native != null)
                    StatusPill(
                      label: daemon.native!.shortPillLabel,
                      color: daemon.native!.available
                          ? palette.primary
                          : palette.accent,
                      icon: daemon.native!.available
                          ? Icons.memory
                          : Icons.warning_amber_rounded,
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '${daemon.wsUri.isNotEmpty ? daemon.wsUri : 'ws://127.0.0.1:${daemon.port}'}'
                '  •  Uptime ${daemon.uptime}'
                '${rtt != null ? '  •  ${rtt.toStringAsFixed(0)} ms RTT' : ''}'
                '${daemon.protocol.isNotEmpty ? '  •  Proto v${daemon.protocol}' : ''}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('telemetry_pause_button'),
                onPressed: (!online || controller.busyAction)
                    ? null
                    : controller.togglePause,
                icon: Icon(
                  daemon.isPaused ? Icons.play_arrow : Icons.pause,
                  size: 16,
                ),
                label: Text(daemon.isPaused ? 'Resume' : 'Pause'),
              ),
              FilledButton.icon(
                key: const Key('telemetry_panic_button'),
                onPressed: (!online || controller.busyAction) ? null : onPanic,
                style: FilledButton.styleFrom(
                  backgroundColor: palette.accent,
                  foregroundColor: palette.onAccent,
                ),
                icon: const Icon(Icons.power_settings_new, size: 16),
                label: const Text('Panic Disconnect'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PairedClientsCard extends StatelessWidget {
  const _PairedClientsCard({
    required this.daemon,
    required this.actionsEnabled,
    required this.onToggleTrust,
    required this.onToggleInput,
    required this.onDisconnect,
    required this.onBlacklist,
  });

  final DaemonState daemon;
  final bool actionsEnabled;
  final ValueChanged<ConnectedClient> onToggleTrust;
  final ValueChanged<ConnectedClient> onToggleInput;
  final ValueChanged<ConnectedClient> onDisconnect;
  final ValueChanged<ConnectedClient> onBlacklist;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.devices, size: 17, color: palette.primary),
              const SizedBox(width: 8),
              Text(
                'Paired Devices',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              Text(
                '${daemon.blacklistedCount} banned',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (daemon.connectedClients.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Text(
                'No paired devices recorded yet. Scan the QR code on the Pairing tab.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            )
          else
            for (final client in daemon.connectedClients)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: palette.terminalBackground,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: client.trusted
                          ? palette.success.withValues(alpha: 0.45)
                          : palette.dividerColor,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            client.isLiveSession
                                ? Icons.smartphone
                                : Icons.devices_other,
                            size: 16,
                            color: client.isLiveSession
                                ? palette.success
                                : palette.textSecondary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  client.name.isNotEmpty
                                      ? client.name
                                      : client.id,
                                  style: Theme.of(context).textTheme.titleSmall,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  <String>[
                                    if (client.ip != null) client.ip!,
                                    if (client.rttMs != null)
                                      '${client.rttMs!.toStringAsFixed(0)} ms RTT',
                                    if (client.codec != null &&
                                        client.codec!.isNotEmpty)
                                      client.codec!.toUpperCase(),
                                  ].join('  •  '),
                                  style: Theme.of(context).textTheme.bodySmall,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          if (client.aead)
                            StatusPill(
                              label: 'AEAD',
                              color: palette.primary,
                              icon: Icons.lock_outline,
                            ),
                          StatusPill(
                            label: client.trusted ? 'TRUSTED' : 'UNTRUSTED',
                            color: client.trusted
                                ? palette.success
                                : palette.textTertiary,
                          ),
                          StatusPill(
                            label:
                                client.inputEnabled ? 'INPUT ON' : 'VIEW ONLY',
                            color: client.inputEnabled
                                ? palette.sky
                                : palette.warning,
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: <Widget>[
                          _ClientActionButton(
                            key: Key('client_trust_${client.id}'),
                            icon: client.trusted
                                ? Icons.verified_user
                                : Icons.shield_outlined,
                            label: client.trusted ? 'Untrust' : 'Trust',
                            color: palette.success,
                            onPressed: actionsEnabled
                                ? () => onToggleTrust(client)
                                : null,
                          ),
                          _ClientActionButton(
                            key: Key('client_input_${client.id}'),
                            icon: client.inputEnabled
                                ? Icons.keyboard
                                : Icons.block,
                            label: client.inputEnabled ? 'Lock Input' : 'Allow',
                            color: palette.sky,
                            onPressed: actionsEnabled
                                ? () => onToggleInput(client)
                                : null,
                          ),
                          _ClientActionButton(
                            key: Key('client_disconnect_${client.id}'),
                            icon: Icons.link_off,
                            label: 'Disconnect',
                            color: palette.warning,
                            onPressed: actionsEnabled
                                ? () => onDisconnect(client)
                                : null,
                          ),
                          _ClientActionButton(
                            key: Key('client_ban_${client.id}'),
                            icon: Icons.gpp_bad_outlined,
                            label: 'Ban',
                            color: palette.accent,
                            onPressed: (actionsEnabled &&
                                    client.ip != null &&
                                    client.ip!.isNotEmpty)
                                ? () => onBlacklist(client)
                                : null,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _ClientActionButton extends StatelessWidget {
  const _ClientActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.color,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton.icon(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: color,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
      ),
      icon: Icon(icon, size: 13),
      label: Text(label),
    );
  }
}

class _AuditLogCard extends StatefulWidget {
  const _AuditLogCard({required this.logs, required this.onClear});

  final List<DaemonLogEntry> logs;
  final VoidCallback? onClear;

  @override
  State<_AuditLogCard> createState() => _AuditLogCardState();
}

class _AuditLogCardState extends State<_AuditLogCard> {
  static const List<String> _filters = <String>[
    'ALL',
    'ERROR',
    'SECURITY',
    'DIAG',
    'INFO',
  ];

  String _selectedFilter = 'ALL';
  String _query = '';
  late final TextEditingController _searchCtrl;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<DaemonLogEntry> _filteredLogs() {
    final q = _query.trim().toLowerCase();
    return widget.logs.where((entry) {
      final lvl = entry.level.toUpperCase();
      final matchesFilter = _selectedFilter == 'ALL' ||
          lvl == _selectedFilter ||
          (_selectedFilter == 'ERROR' && (lvl == 'ALERT' || lvl == 'WARN'));
      if (!matchesFilter) return false;
      if (q.isEmpty) return true;
      return entry.message.toLowerCase().contains(q) ||
          lvl.toLowerCase().contains(q) ||
          entry.displayTime.toLowerCase().contains(q);
    }).toList(growable: false);
  }

  Future<void> _copyAll(List<DaemonLogEntry> entries) async {
    final text = entries
        .map((e) => '[${e.displayTime}] ${e.level.padRight(8)} ${e.message}')
        .join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied ${entries.length} log line(s).')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final filtered = _filteredLogs();
    final visible = filtered.reversed.toList(growable: false);

    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.terminal, size: 17, color: palette.primary),
                  const SizedBox(width: 8),
                  Text(
                    'Daemon Activity Log (${filtered.length})',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  TextButton.icon(
                    key: const Key('log_copy_all_button'),
                    onPressed:
                        filtered.isEmpty ? null : () => _copyAll(filtered),
                    icon: const Icon(Icons.copy, size: 14),
                    label: const Text('Copy All'),
                  ),
                  TextButton(
                    key: const Key('log_clear_button'),
                    onPressed: widget.onClear,
                    child: const Text('Clear'),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final f in _filters)
                ChoiceChip(
                  key: Key('log_filter_$f'),
                  label: Text(f, style: const TextStyle(fontSize: 11)),
                  visualDensity: VisualDensity.compact,
                  selected: _selectedFilter == f,
                  onSelected: (_) => setState(() => _selectedFilter = f),
                ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('log_search_field'),
            controller: _searchCtrl,
            decoration: const InputDecoration(
              hintText: 'Search activity logs...',
              prefixIcon: Icon(Icons.search, size: 16),
            ),
            onChanged: (val) => setState(() => _query = val),
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            height: 220,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: palette.terminalBackground,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: palette.dividerColor),
            ),
            child: visible.isEmpty
                ? Text(
                    widget.logs.isEmpty
                        ? 'Waiting for daemon telemetry events...'
                        : 'No log lines match the current filter.',
                    style: TextStyle(
                      fontFamily: 'Consolas',
                      fontSize: 12,
                      color: palette.textTertiary,
                    ),
                  )
                : ListView.builder(
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final entry = visible[index];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: SelectableText(
                          '[${entry.displayTime}] ${entry.level.padRight(8)} ${entry.message}',
                          style: TextStyle(
                            fontFamily: 'Consolas',
                            fontSize: 12,
                            color: _levelColor(entry.level, palette),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Color _levelColor(String level, CyberPalette palette) {
    switch (level.toUpperCase()) {
      case 'ALERT':
      case 'ERROR':
        return palette.accent;
      case 'WARN':
        return palette.warning;
      case 'SECURITY':
        return palette.primary;
      case 'DIAG':
        return palette.sky;
      default:
        return palette.terminalText;
    }
  }
}
