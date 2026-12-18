import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller/host_controller.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';

/// Dedicated **Stream & Displays** command center (`Ctrl+2`):
/// - Native DLL / DXGI vs HEADLESS health banner with one-click recovery
/// - Live stream telemetry strip (codec, encoder, FPS, resolution, ABR, drops)
/// - Visual clickable multi-monitor selector
/// - Working host stream controls (FPS cap, codec policy, cursor, pause, IDR)
/// - Built-in Stream Troubleshooter + Copy Diagnostics JSON
class StreamCenterScreen extends StatelessWidget {
  const StreamCenterScreen({super.key, required this.controller});

  final HostController controller;

  Future<void> _copyDiagnostics(BuildContext context, DaemonState d) async {
    await Clipboard.setData(ClipboardData(text: d.toDiagnosticsJson()));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Diagnostics JSON copied to clipboard.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller.streamRevision,
        controller.connectionRevision,
      ]),
      builder: (context, _) {
        final d = controller.daemon;
        final online = controller.connected && d.isRunning;
        final native = d.native;
        final stream = d.stream ??
            StreamStatus(
              active: online && !d.isPaused,
              paused: d.isPaused,
              captureFps: d.captureFps,
              targetFps: d.targetFps,
            );
        final controlsEnabled = online && !controller.busyAction;

        return ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            _NativeHealthBanner(
              native: native,
              stream: stream,
              online: online,
              busy: controller.busyAction,
              onProbeEncoders:
                  controlsEnabled ? controller.probeEncoders : null,
              onRestartCapture:
                  controlsEnabled ? controller.restartCapture : null,
              onRunDiagnostics:
                  controlsEnabled ? controller.runDiagnostics : null,
              onCopyDiagnostics: () => _copyDiagnostics(context, d),
            ),
            const SizedBox(height: 16),
            _LiveTelemetryStrip(
              daemon: d,
              stream: stream,
            ),
            const SizedBox(height: 16),
            _MonitorSelectorCard(
              monitors: stream.monitors,
              activeIndex: stream.activeMonitorIndex,
              enabled: controlsEnabled,
              onSelect: controller.selectMonitor,
            ),
            const SizedBox(height: 16),
            _HostControlsCard(
              daemon: d,
              stream: stream,
              enabled: controlsEnabled,
              onSetTargetFps: controller.setTargetFps,
              onSetCodecPolicy: controller.setCodecPolicy,
              onToggleCursor: controller.toggleCursorCapture,
              onTogglePause: controller.togglePause,
              onForceKeyframe: controller.forceKeyframe,
            ),
          ],
        );
      },
    );
  }
}

class _NativeHealthBanner extends StatelessWidget {
  const _NativeHealthBanner({
    required this.native,
    required this.stream,
    required this.online,
    required this.busy,
    required this.onProbeEncoders,
    required this.onRestartCapture,
    required this.onRunDiagnostics,
    required this.onCopyDiagnostics,
  });

  final NativeStatus? native;
  final StreamStatus stream;
  final bool online;
  final bool busy;
  final VoidCallback? onProbeEncoders;
  final VoidCallback? onRestartCapture;
  final VoidCallback? onRunDiagnostics;
  final VoidCallback onCopyDiagnostics;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final isDegraded = native != null && !native!.available;
    final statusColor = !online
        ? palette.textTertiary
        : (isDegraded ? palette.accent : palette.success);
    final statusLabel = !online
        ? 'DAEMON OFFLINE'
        : (native == null
            ? 'LEGACY DAEMON'
            : (native!.available ? native!.shortPillLabel : 'HEADLESS / DEGRADED'));

    return GlassCard(
      key: const Key('stream_native_banner'),
      highlighted: online && !isDegraded,
      borderColor: isDegraded ? palette.accent : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 12,
            runSpacing: 10,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    isDegraded
                        ? Icons.warning_amber_rounded
                        : (online ? Icons.memory : Icons.cloud_off),
                    color: statusColor,
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            Text(
                              'Capture & Encoder Pipeline',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            StatusPill(
                              key: const Key('stream_native_pill'),
                              label: statusLabel,
                              color: statusColor,
                              icon: isDegraded
                                  ? Icons.error_outline
                                  : Icons.verified_outlined,
                            ),
                            if (native != null && native!.abiVersion > 0)
                              StatusPill(
                                label: 'ABI v${native!.abiVersion}',
                                color: palette.sky,
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          isDegraded
                              ? (native!.lastError.isNotEmpty
                                  ? native!.lastError
                                  : 'Native DXGI library unavailable — host is running in headless fallback.')
                              : (native == null
                                  ? 'Waiting for daemon native backend status.'
                                  : 'Hardware capture backend ready. Real-time frame duplication & encoding active.'),
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: isDegraded
                                    ? palette.accent
                                    : palette.textSecondary,
                              ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  StatusPill(
                    label: stream.h264Available ? 'H.264 OK' : 'H.264 N/A',
                    color: stream.h264Available
                        ? palette.success
                        : palette.textTertiary,
                  ),
                  StatusPill(
                    label: stream.hevcAvailable ? 'HEVC OK' : 'HEVC N/A',
                    color: stream.hevcAvailable
                        ? palette.success
                        : palette.textTertiary,
                  ),
                  StatusPill(
                    label: stream.hwAccel ? 'HW ACCEL' : 'SW MODE',
                    color: stream.hwAccel ? palette.primary : palette.warning,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('stream_probe_encoders_btn'),
                onPressed: onProbeEncoders,
                icon: const Icon(Icons.radar, size: 16),
                label: const Text('Probe Encoders'),
              ),
              OutlinedButton.icon(
                key: const Key('stream_restart_capture_btn'),
                onPressed: onRestartCapture,
                icon: const Icon(Icons.restart_alt, size: 16),
                label: const Text('Restart Capture'),
              ),
              FilledButton.icon(
                key: const Key('stream_troubleshooter_btn'),
                onPressed: onRunDiagnostics,
                icon: const Icon(Icons.troubleshoot, size: 16),
                label: Text(busy ? 'Running...' : 'Run Stream Troubleshooter'),
              ),
              OutlinedButton.icon(
                key: const Key('stream_copy_diag_btn'),
                onPressed: onCopyDiagnostics,
                icon: const Icon(Icons.content_copy, size: 15),
                label: const Text('Copy Diagnostics JSON'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _LiveTelemetryStrip extends StatelessWidget {
  const _LiveTelemetryStrip({
    required this.daemon,
    required this.stream,
  });

  final DaemonState daemon;
  final StreamStatus stream;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final avgRtt = daemon.averageClientRttMs;
    final decodeSamples = daemon.connectedClients
        .map((c) => c.decodeMs)
        .whereType<double>()
        .where((v) => v >= 0)
        .toList(growable: false);
    final avgDecode = decodeSamples.isEmpty
        ? null
        : decodeSamples.reduce((a, b) => a + b) / decodeSamples.length;

    final metrics = <Widget>[
      _MetricCell(
        key: const Key('stream_metric_codec'),
        label: 'ACTIVE CODEC',
        value: stream.codec.toUpperCase(),
        detail: stream.encoderName.isNotEmpty
            ? stream.encoderName
            : (stream.hwAccel ? 'Hardware' : 'Software'),
        accent: palette.primary,
      ),
      _MetricCell(
        key: const Key('stream_metric_fps'),
        label: 'CAPTURE FPS',
        value:
            '${stream.captureFps.toStringAsFixed(0)} / ${stream.targetFps > 0 ? stream.targetFps : daemon.targetFps}',
        detail: stream.paused ? 'Privacy Curtain ON' : 'Target cap enforced',
        accent: stream.paused ? palette.warning : palette.success,
      ),
      _MetricCell(
        key: const Key('stream_metric_res'),
        label: 'RESOLUTION',
        value: stream.resolutionLabel,
        detail: 'Monitor #${stream.activeMonitorIndex}',
        accent: palette.sky,
      ),
      _MetricCell(
        key: const Key('stream_metric_bitrate'),
        label: 'ABR BITRATE',
        value: stream.bitrateMbpsLabel,
        detail: '${stream.bitrateKbps} kbps',
        accent: palette.secondary,
      ),
      _MetricCell(
        key: const Key('stream_metric_drops'),
        label: 'DROPPED FRAMES',
        value: '${stream.droppedFrames}',
        detail: stream.droppedFrames > 0 ? 'Check network / GPU' : 'Clean feed',
        accent: stream.droppedFrames > 0 ? palette.accent : palette.success,
      ),
      _MetricCell(
        key: const Key('stream_metric_viewer'),
        label: 'VIEWER RTT / DECODE',
        value: avgRtt != null ? '${avgRtt.toStringAsFixed(0)} ms' : '—',
        detail: avgDecode != null
            ? 'Decode ${avgDecode.toStringAsFixed(1)} ms'
            : '${daemon.connectedClientsCount} active',
        accent: palette.primary,
      ),
    ];

    return GlassCard(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final cols = constraints.maxWidth >= 900
              ? 6
              : (constraints.maxWidth >= 560 ? 3 : 2);
          const spacing = 12.0;
          final cellWidth =
              (constraints.maxWidth - spacing * (cols - 1)) / cols;
          return Wrap(
            spacing: spacing,
            runSpacing: spacing,
            children: <Widget>[
              for (final m in metrics) SizedBox(width: cellWidth, child: m),
            ],
          );
        },
      ),
    );
  }
}

class _MetricCell extends StatelessWidget {
  const _MetricCell({
    super.key,
    required this.label,
    required this.value,
    required this.detail,
    required this.accent,
  });

  final String label;
  final String value;
  final String detail;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.terminalBackground,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.dividerColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: accent,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Text(
            detail,
            style: Theme.of(context).textTheme.bodySmall,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

class _MonitorSelectorCard extends StatelessWidget {
  const _MonitorSelectorCard({
    required this.monitors,
    required this.activeIndex,
    required this.enabled,
    required this.onSelect,
  });

  final List<DisplayMonitor> monitors;
  final int activeIndex;
  final bool enabled;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.monitor, size: 18, color: palette.primary),
              const SizedBox(width: 8),
              Text(
                'Display Selector',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              Text(
                '${monitors.length} detected',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Click a display card to switch the live DXGI capture output.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 14),
          if (monitors.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: palette.terminalBackground,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: palette.dividerColor),
              ),
              child: Text(
                'No display metadata reported yet. Start capture or connect to a daemon with native display enumeration.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            )
          else
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: <Widget>[
                for (final mon in monitors)
                  _MonitorCard(
                    key: Key('monitor_card_${mon.index}'),
                    monitor: mon,
                    selected: mon.index == activeIndex,
                    enabled: enabled,
                    onTap: () => onSelect(mon.index),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _MonitorCard extends StatelessWidget {
  const _MonitorCard({
    super.key,
    required this.monitor,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final DisplayMonitor monitor;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final ringColor = selected ? palette.primary : palette.dividerColor;

    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: 230,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: selected
              ? palette.primary.withValues(alpha: 0.14)
              : palette.terminalBackground,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: ringColor,
            width: selected ? 2.0 : 1.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: selected
                        ? palette.primary
                        : palette.surfaceElevated,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '#${monitor.index}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color:
                          selected ? palette.onPrimary : palette.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (monitor.isPrimary)
                  StatusPill(
                    label: 'PRIMARY',
                    color: palette.success,
                  ),
                const Spacer(),
                if (selected)
                  Icon(Icons.radio_button_checked,
                      size: 18, color: palette.primary),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              monitor.name,
              style: Theme.of(context).textTheme.titleSmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 4),
            Text(
              '${monitor.resolutionLabel}  •  ${monitor.dpi} DPI',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontFamily: 'Consolas',
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HostControlsCard extends StatelessWidget {
  const _HostControlsCard({
    required this.daemon,
    required this.stream,
    required this.enabled,
    required this.onSetTargetFps,
    required this.onSetCodecPolicy,
    required this.onToggleCursor,
    required this.onTogglePause,
    required this.onForceKeyframe,
  });

  final DaemonState daemon;
  final StreamStatus stream;
  final bool enabled;
  final ValueChanged<int> onSetTargetFps;
  final ValueChanged<String> onSetCodecPolicy;
  final ValueChanged<bool> onToggleCursor;
  final VoidCallback onTogglePause;
  final VoidCallback onForceKeyframe;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final effectiveTargetFps =
        const <int>[15, 30, 60, 120].contains(stream.targetFps)
            ? stream.targetFps
            : (const <int>[15, 30, 60, 120].contains(daemon.targetFps)
                ? daemon.targetFps
                : 60);
    final effectivePolicy = const <String>['auto', 'hevc', 'h264', 'jpeg']
            .contains(stream.codecPolicy.toLowerCase())
        ? stream.codecPolicy.toLowerCase()
        : 'auto';

    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            'Stream Controls',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 24,
            runSpacing: 14,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    'TARGET FPS CAP',
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  const SizedBox(height: 6),
                  SegmentedButton<int>(
                    key: const Key('stream_target_fps'),
                    segments: const <ButtonSegment<int>>[
                      ButtonSegment<int>(value: 15, label: Text('15')),
                      ButtonSegment<int>(value: 30, label: Text('30')),
                      ButtonSegment<int>(value: 60, label: Text('60')),
                      ButtonSegment<int>(value: 120, label: Text('120')),
                    ],
                    selected: <int>{effectiveTargetFps},
                    onSelectionChanged:
                        enabled ? (sel) => onSetTargetFps(sel.first) : null,
                  ),
                ],
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    'CODEC POLICY',
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  const SizedBox(height: 6),
                  SegmentedButton<String>(
                    key: const Key('stream_codec_policy'),
                    segments: const <ButtonSegment<String>>[
                      ButtonSegment<String>(value: 'auto', label: Text('Auto')),
                      ButtonSegment<String>(value: 'hevc', label: Text('HEVC')),
                      ButtonSegment<String>(value: 'h264', label: Text('H.264')),
                      ButtonSegment<String>(value: 'jpeg', label: Text('JPEG')),
                    ],
                    selected: <String>{effectivePolicy},
                    onSelectionChanged:
                        enabled ? (sel) => onSetCodecPolicy(sel.first) : null,
                  ),
                ],
              ),
            ],
          ),
          const Divider(height: 24),
          SwitchListTile(
            key: const Key('stream_cursor_toggle'),
            contentPadding: EdgeInsets.zero,
            title: Text(
              'Cursor Compositing',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            subtitle: Text(
              'Include the host hardware mouse cursor inside captured frames',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            value: stream.cursorEnabled,
            onChanged: enabled ? onToggleCursor : null,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('stream_pause_curtain_btn'),
                onPressed: enabled ? onTogglePause : null,
                style: daemon.isPaused
                    ? OutlinedButton.styleFrom(
                        foregroundColor: palette.warning,
                        side: BorderSide(color: palette.warning),
                      )
                    : null,
                icon: Icon(
                  daemon.isPaused ? Icons.visibility : Icons.visibility_off,
                  size: 16,
                ),
                label: Text(
                  daemon.isPaused
                      ? 'Lift Privacy Curtain (Ctrl+P)'
                      : 'Pause / Privacy Curtain (Ctrl+P)',
                ),
              ),
              FilledButton.icon(
                key: const Key('stream_force_keyframe_btn'),
                onPressed: enabled ? onForceKeyframe : null,
                icon: const Icon(Icons.key, size: 16),
                label: const Text('Force IDR Keyframe'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
