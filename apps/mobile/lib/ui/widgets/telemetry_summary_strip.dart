import 'package:flutter/material.dart';

import '../../state/fleet_state.dart';
import '../../theme/fluid_theme.dart';

/// Compact wrap strip showing live host telemetry pills (OS, CPU, RAM, Ping).
class TelemetrySummaryStrip extends StatelessWidget {
  final HostState host;

  const TelemetrySummaryStrip({super.key, required this.host});

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final palette = context.palette;
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    final metrics = <String>[
      if (host.osName.isNotEmpty) 'OS: ${host.osName}',
      'CPU: ${host.cpuUsage}%${host.cpuCores > 0 ? ' (${host.cpuCores}c)' : ''}',
      host.ramTotalGb > 0
          ? 'RAM: ${host.ramUsedGb.toStringAsFixed(1)}/${host.ramTotalGb.toStringAsFixed(1)} GB (${host.ramUsage}%)'
          : 'RAM: ${host.ramUsage}%',
      if (host.diskUsage > 0) 'Disk: ${host.diskUsage}%',
      if (host.latencyMs != null) 'Ping: ${host.latencyMs}ms',
      if (host.mac.isNotEmpty && host.mac != '00:00:00:00:00:00')
        'MAC: ${host.mac}',
      host.viewOnlyMode ? 'Mode: View-Only' : 'Mode: Interactive',
    ];
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: metrics.map((label) {
        return AnimatedContainer(
          duration:
              disableAnim ? Duration.zero : const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color.lerp(palette.surfaceElevated, primary, 0.12)!
                    .withValues(alpha: 0.90),
                palette.surface.withValues(alpha: 0.85),
              ],
            ),
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: primary.withValues(alpha: 0.30)),
            boxShadow: [
              BoxShadow(
                color: (palette.isDaylight
                        ? const Color(0xFF4C3E94)
                        : Colors.black)
                    .withValues(alpha: palette.isDaylight ? 0.10 : 0.32),
                blurRadius: 8,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Text(
            label,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: context.fluidFont(9.5),
              color: palette.textSecondary,
            ),
          ),
        );
      }).toList(),
    );
  }
}
