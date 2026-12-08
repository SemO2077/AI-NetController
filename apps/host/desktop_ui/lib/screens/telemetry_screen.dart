import 'package:flutter/material.dart';

import '../controller/host_controller.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';
import '../widgets/telemetry_gauge.dart';

/// Live host telemetry dashboard: FPS, active clients, CPU %, RAM %,
/// daemon controls, connected clients, and audit log tail.
class TelemetryScreen extends StatelessWidget {
  const TelemetryScreen({super.key, required this.controller});

  final HostController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final palette = CyberPalette.of(context);
        final d = controller.daemon;
        final fpsTarget = d.targetFps > 0 ? d.targetFps.toDouble() : 60.0;
        final fpsFraction = (d.captureFps / fpsTarget).clamp(0.0, 1.0);
        final clientsFraction = (d.connectedClientsCount / 8.0).clamp(0.0, 1.0);

        return ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            RepaintBoundary(
              child: _HostSummaryHeader(controller: controller, daemon: d),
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
                        accentColor: palette.primary,
                        subtitle:
                            d.isPaused ? 'Intake paused' : 'DXGI pipeline',
                        history: controller.fpsHistory,
                        maxHistoryValue: fpsTarget,
                      ),
                    ),
                    SizedBox(
                      width: cardWidth,
                      child: TelemetryGaugeCard(
                        key: const Key('gauge_clients'),
                        label: 'Clients',
                        valueText: '${d.connectedClientsCount}',
                        unit: d.connectedClientsCount == 1
                            ? 'session'
                            : 'sessions',
                        fraction: clientsFraction,
                        accentColor: palette.success,
                        subtitle:
                            '${d.connectedClients.length} paired device(s)',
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
                final sideBySide = constraints.maxWidth >= 760;
                final clientsCard = RepaintBoundary(
                  child: _PairedClientsCard(daemon: d),
                );
                final logsCard = RepaintBoundary(
                  child: _AuditLogCard(
                    logs: d.logs,
                    onClear:
                        controller.busyAction ? null : controller.clearLogs,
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

class _HostSummaryHeader extends StatelessWidget {
  const _HostSummaryHeader({
    required this.controller,
    required this.daemon,
  });

  final HostController controller;
  final DaemonState daemon;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final online = controller.connected && daemon.isRunning;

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
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    daemon.hostname.isNotEmpty
                        ? daemon.hostname
                        : 'Host Workstation',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(width: 10),
                  StatusPill(
                    label: online
                        ? (daemon.isPaused ? 'PAUSED' : 'ONLINE')
                        : 'OFFLINE',
                    color: online
                        ? (daemon.isPaused ? palette.warning : palette.success)
                        : palette.accent,
                    icon: online ? Icons.bolt : Icons.cloud_off,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '${daemon.wsUri.isNotEmpty ? daemon.wsUri : 'ws://127.0.0.1:${daemon.port}'}'
                '  •  Uptime ${daemon.uptime}'
                '${daemon.agentRttMs != null ? '  •  ${daemon.agentRttMs!.toStringAsFixed(0)} ms RTT' : ''}'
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
                onPressed:
                    controller.busyAction ? null : controller.togglePause,
                icon: Icon(
                  daemon.isPaused ? Icons.play_arrow : Icons.pause,
                  size: 16,
                ),
                label: Text(daemon.isPaused ? 'Resume' : 'Pause'),
              ),
              FilledButton.icon(
                key: const Key('telemetry_panic_button'),
                onPressed:
                    controller.busyAction ? null : controller.panicDisconnect,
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
  const _PairedClientsCard({required this.daemon});

  final DaemonState daemon;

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
                padding: const EdgeInsets.only(bottom: 8),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: palette.terminalBackground,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: palette.dividerColor),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.smartphone, size: 16, color: palette.success),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              client.name.isNotEmpty ? client.name : client.id,
                              style: Theme.of(context).textTheme.titleSmall,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (client.ip != null)
                              Text(
                                client.ip!,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                          ],
                        ),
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

class _AuditLogCard extends StatelessWidget {
  const _AuditLogCard({required this.logs, required this.onClear});

  final List<DaemonLogEntry> logs;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final recent = logs.length > 12 ? logs.sublist(logs.length - 12) : logs;

    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.terminal, size: 17, color: palette.primary),
              const SizedBox(width: 8),
              Text(
                'Daemon Activity Log',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              TextButton(
                onPressed: onClear,
                child: const Text('Clear'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(minHeight: 140),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: palette.terminalBackground,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: palette.dividerColor),
            ),
            child: recent.isEmpty
                ? Text(
                    'Waiting for daemon telemetry events...',
                    style: TextStyle(
                      fontFamily: 'Consolas',
                      fontSize: 12,
                      color: palette.textTertiary,
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      for (final entry in recent.reversed)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '[${entry.time}] ${entry.level.padRight(8)} ${entry.message}',
                            style: TextStyle(
                              fontFamily: 'Consolas',
                              fontSize: 12,
                              color: _levelColor(entry.level, palette),
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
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
      default:
        return palette.terminalText;
    }
  }
}
