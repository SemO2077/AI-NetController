import 'package:flutter/material.dart';

import '../../theme/fluid_theme.dart';

/// Card shown when search/status filters exclude all configured workstations.
class FleetNoMatchState extends StatelessWidget {
  final VoidCallback onResetFilters;

  const FleetNoMatchState({super.key, required this.onResetFilters});

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 16),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      decoration: BoxDecoration(
        gradient: palette.cardBevelGradient(isSelected: false),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: palette.glassBorderIdle),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.filter_list_off_rounded,
            size: 28,
            color: palette.textTertiary,
          ),
          const SizedBox(height: 8),
          Text(
            'No workstations match the current filter.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textPrimary,
              fontWeight: FontWeight.w700,
              fontSize: context.fluidFont(13),
            ),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            key: const ValueKey('fleet-reset-filters-btn'),
            onPressed: onResetFilters,
            icon: const Icon(Icons.clear_all_rounded, size: 16),
            label: const Text('Reset Filters'),
          ),
        ],
      ),
    );
  }
}

/// Onboarding empty-fleet card prompting LAN scan, guided setup, or manual add.
class FleetEmptyState extends StatelessWidget {
  final bool isScanning;
  final VoidCallback onScanWifi;
  final VoidCallback onGuidedSetup;
  final VoidCallback onAddManually;

  const FleetEmptyState({
    super.key,
    required this.isScanning,
    required this.onScanWifi,
    required this.onGuidedSetup,
    required this.onAddManually,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final primary = palette.primary;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 16),
      padding: const EdgeInsets.fromLTRB(24, 14, 24, 24),
      decoration: BoxDecoration(
        gradient: palette.cardBevelGradient(isSelected: false),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: palette.glassBorderIdle),
        boxShadow: palette.elevationShadows(isSelected: false),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const FluidSpecularBar(
            isSelected: true,
            height: 1.0,
            margin: EdgeInsets.only(left: 12, right: 12, bottom: 14),
          ),
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  primary.withValues(alpha: 0.24),
                  primary.withValues(alpha: 0.06),
                ],
              ),
              border: Border.all(color: primary.withValues(alpha: 0.38)),
              boxShadow: [
                BoxShadow(
                  color: primary.withValues(alpha: 0.22),
                  blurRadius: 16,
                ),
              ],
            ),
            child: Icon(Icons.devices_rounded, color: primary, size: 24),
          ),
          const SizedBox(height: 14),
          Text(
            'Add Your First PC in 3 Easy Steps',
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '1. Run the Host Agent .EXE on your Windows PC\n'
            '2. Tap Scan Wi-Fi or Paste Pairing Link\n'
            '3. Stream the screen, type, or ask AI to control it.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textSecondary,
              fontSize: 12,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 18),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 10,
            runSpacing: 10,
            children: [
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primary,
                  foregroundColor: palette.onPrimary,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                ),
                icon: isScanning
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: palette.onPrimary,
                        ),
                      )
                    : const Icon(Icons.radar_rounded, size: 18),
                label: Text(
                  isScanning ? 'Scanning...' : 'Scan Wi-Fi',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                  ),
                ),
                onPressed: isScanning ? null : onScanWifi,
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: primary,
                  side: BorderSide(color: primary.withValues(alpha: 0.45)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                ),
                icon: const Icon(Icons.explore_outlined, size: 18),
                label:
                    const Text('Guided Setup', style: TextStyle(fontSize: 12)),
                onPressed: onGuidedSetup,
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: palette.textPrimary,
                  side: BorderSide(color: palette.dividerColor, width: 1.2),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                ),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('Add Manually', style: TextStyle(fontSize: 12)),
                onPressed: onAddManually,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
