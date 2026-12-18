import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/app_preferences.dart';
import '../../theme/fluid_theme.dart';
import 'liquid_glass_surface.dart';

/// Quick floating Liquid Glass style studio accessible from any tab via the
/// top palette orb or long-pressing the bottom navigation dock.
class QuickStyleStudioSheet extends ConsumerWidget {
  final VoidCallback? onOpenFullStudio;

  const QuickStyleStudioSheet({super.key, this.onOpenFullStudio});

  static Future<void> show(
    BuildContext context, {
    VoidCallback? onOpenFullStudio,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => QuickStyleStudioSheet(
        onOpenFullStudio: onOpenFullStudio,
      ),
    );
  }

  void _haptic(AppPreferencesState prefs) {
    if (prefs.hapticsEnabled) {
      unawaited(HapticFeedback.selectionClick());
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = ref.watch(appPreferencesProvider);
    final notifier = ref.read(appPreferencesProvider.notifier);
    final palette = ref.watch(cyberPaletteProvider);

    final featured = kAtmosphereThemes.take(4).toList(growable: false);

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: LiquidGlassSurface(
          borderRadius: 28,
          isSelected: true,
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: palette.textSecondary.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Icon(Icons.auto_awesome_rounded, color: palette.primary, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Quick Style Studio',
                        style: TextStyle(
                          color: palette.textPrimary,
                          fontWeight: FontWeight.w800,
                          fontSize: 16,
                        ),
                      ),
                    ),
                    FilledButton.tonalIcon(
                      key: const ValueKey('quick-studio-surprise-btn'),
                      onPressed: () {
                        _haptic(prefs);
                        unawaited(notifier.randomizeAppearance());
                      },
                      icon: const Icon(Icons.casino_rounded, size: 16),
                      label: const Text('Surprise'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: AppThemeMode.values.map((mode) {
                    final active = prefs.themeMode == mode;
                    return Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: ChoiceChip(
                          key: ValueKey('quick-studio-polarity-${mode.name}'),
                          label: Center(
                            child: Text(
                              mode.shortLabel,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight:
                                    active ? FontWeight.w800 : FontWeight.w600,
                              ),
                            ),
                          ),
                          selected: active,
                          onSelected: (_) {
                            _haptic(prefs);
                            unawaited(notifier.setThemeMode(mode));
                          },
                        ),
                      ),
                    );
                  }).toList(growable: false),
                ),
                const SizedBox(height: 14),
                Text(
                  'CURATED ATMOSPHERES',
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.7,
                  ),
                ),
                const SizedBox(height: 8),
                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 2.35,
                  children: featured.map((theme) {
                    final active = prefs.activeAtmosphereId == theme.id;
                    final primary = theme.accent.resolvedPrimary(theme.themeMode);
                    final secondary =
                        theme.accent.resolvedSecondary(theme.themeMode);
                    return InkWell(
                      key: ValueKey('quick-studio-atmo-${theme.id}'),
                      borderRadius: BorderRadius.circular(14),
                      onTap: () {
                        _haptic(prefs);
                        unawaited(notifier.applyAtmosphereTheme(theme.id));
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          gradient: LinearGradient(
                            colors: [
                              primary.withValues(alpha: active ? 0.34 : 0.16),
                              secondary.withValues(alpha: active ? 0.24 : 0.10),
                            ],
                          ),
                          border: Border.all(
                            color: active
                                ? primary
                                : palette.glassBorderIdle,
                            width: active ? 1.5 : 1.0,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              theme.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.textPrimary,
                                fontWeight: FontWeight.w800,
                                fontSize: 11.5,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${theme.themeMode.shortLabel} • ${theme.ambientMode.label}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.textSecondary,
                                fontSize: 10,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }).toList(growable: false),
                ),
                const SizedBox(height: 14),
                Text(
                  'ACCENT SPECTRUM',
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.7,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: CyberAccentPreset.values.map((preset) {
                    final color = preset.resolvedPrimary(prefs.themeMode);
                    final active = prefs.accent == preset &&
                        prefs.customPrimaryHex.isEmpty;
                    return InkWell(
                      key: ValueKey('quick-studio-accent-${preset.name}'),
                      borderRadius: BorderRadius.circular(999),
                      onTap: () {
                        _haptic(prefs);
                        unawaited(notifier.setAccent(preset));
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          color: active
                              ? color
                              : palette.surfaceElevated.withValues(alpha: 0.55),
                          border: Border.all(
                            color: active ? color : palette.glassBorderIdle,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 10,
                              height: 10,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: active
                                    ? CyberPalette.contrastInkFor(color)
                                    : color,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              preset.label.split(' ').first,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: active
                                    ? CyberPalette.contrastInkFor(color)
                                    : palette.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }).toList(growable: false),
                ),
                const SizedBox(height: 14),
                Text(
                  'LIVE BACKDROP',
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.7,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: AmbientBackdropMode.values.map((mode) {
                    final active = prefs.ambientMode == mode;
                    return ChoiceChip(
                      key: ValueKey('quick-studio-backdrop-${mode.name}'),
                      label: Text(
                        mode.label,
                        style: const TextStyle(fontSize: 11),
                      ),
                      selected: active,
                      onSelected: (_) {
                        _haptic(prefs);
                        unawaited(notifier.setAmbientMode(mode));
                      },
                    );
                  }).toList(growable: false),
                ),
                if (onOpenFullStudio != null) ...[
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const ValueKey('quick-studio-open-full-btn'),
                      onPressed: () {
                        Navigator.of(context).pop();
                        onOpenFullStudio?.call();
                      },
                      icon: const Icon(Icons.tune_rounded, size: 18),
                      label: const Text('Open Full Appearance Studio'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
