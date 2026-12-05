import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/app_preferences.dart';
import '../services/app_update_service.dart';
import '../theme/fluid_theme.dart';

/// Interactive 5-step Cyber Glass onboarding sheet designed for first-time
/// users across mobile phones, tablets, and desktop form factors.
class AdaptiveOnboardingSheet extends ConsumerStatefulWidget {
  final VoidCallback? onCompleted;
  final VoidCallback? onScanWifi;
  final VoidCallback? onAddHost;
  final VoidCallback? onOpenAiTab;
  final VoidCallback? onOpenAiProviders;
  final int hostCount;
  final bool hasAiConfigured;

  const AdaptiveOnboardingSheet({
    super.key,
    this.onCompleted,
    this.onScanWifi,
    this.onAddHost,
    this.onOpenAiTab,
    this.onOpenAiProviders,
    this.hostCount = 0,
    this.hasAiConfigured = false,
  });

  static Future<void> show(
    BuildContext context, {
    VoidCallback? onCompleted,
    VoidCallback? onScanWifi,
    VoidCallback? onAddHost,
    VoidCallback? onOpenAiTab,
    VoidCallback? onOpenAiProviders,
    int hostCount = 0,
    bool hasAiConfigured = false,
  }) {
    final screen = MediaQuery.of(context).size;
    final bool isWide = screen.width >= 600;
    final sheetPalette = context.palette;
    final sheetChild = AdaptiveOnboardingSheet(
      onCompleted: onCompleted,
      onScanWifi: onScanWifi,
      onAddHost: onAddHost,
      onOpenAiTab: onOpenAiTab,
      onOpenAiProviders: onOpenAiProviders,
      hostCount: hostCount,
      hasAiConfigured: hasAiConfigured,
    );

    if (isWide) {
      return showDialog<void>(
        context: context,
        barrierDismissible: true,
        builder: (_) => Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560, maxHeight: 680),
            child: sheetChild,
          ),
        ),
      );
    }

    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => FractionallySizedBox(
        heightFactor: 0.88,
        child: Container(
          decoration: BoxDecoration(
            color: sheetPalette.surfaceElevated,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
            border: Border.all(color: sheetPalette.glassBorderActive),
          ),
          child: sheetChild,
        ),
      ),
    );
  }

  @override
  ConsumerState<AdaptiveOnboardingSheet> createState() =>
      _AdaptiveOnboardingSheetState();
}

class _AdaptiveOnboardingSheetState
    extends ConsumerState<AdaptiveOnboardingSheet> {
  final PageController _pageCtrl = PageController();
  int _pageIndex = 0;
  static const int _totalPages = 5;

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  void _finish({VoidCallback? followUp}) {
    widget.onCompleted?.call();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
    followUp?.call();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final primary = palette.primary;
    final prefs = ref.watch(appPreferencesProvider);
    final prefsNotifier = ref.read(appPreferencesProvider.notifier);

    return Container(
      decoration: BoxDecoration(
        color: palette.surfaceElevated,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: palette.glassBorderActive),
        boxShadow: palette.elevationShadows(isSelected: true),
      ),
      child: Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 42,
            height: 4,
            decoration: BoxDecoration(
              color: palette.glassBorderActive,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 10, 4),
            child: Row(
              children: [
                Icon(Icons.auto_awesome_rounded, color: primary, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Quick Setup Tour (${_pageIndex + 1}/$_totalPages)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: primary,
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => _finish(),
                  child: Text(
                    'Skip',
                    style: TextStyle(color: palette.textSecondary, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: PageView(
              controller: _pageCtrl,
              onPageChanged: (i) => setState(() => _pageIndex = i),
              children: [
                _buildWelcomeStyleStep(palette, prefs, prefsNotifier),
                _buildConnectPcStep(palette),
                _buildTouchStreamStep(palette),
                _buildAiMemoryStep(palette),
                _buildReadinessStep(palette),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 6, 18, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(_totalPages, (idx) {
                    final bool active = idx == _pageIndex;
                    return AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      width: active ? 22 : 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: active
                            ? primary
                            : palette.textTertiary.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    );
                  }),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    if (_pageIndex > 0)
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: palette.textSecondary,
                          side: BorderSide(color: palette.dividerColor),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        onPressed: () {
                          _pageCtrl.previousPage(
                            duration: const Duration(milliseconds: 260),
                            curve: Curves.easeOutCubic,
                          );
                        },
                        child: const Text('Back',
                            style: TextStyle(fontSize: 12.5)),
                      )
                    else
                      const SizedBox.shrink(),
                    if (_pageIndex > 0) const SizedBox(width: 10),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: primary,
                          foregroundColor: palette.onPrimary,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        icon: Icon(
                          _pageIndex == _totalPages - 1
                              ? Icons.check_circle_rounded
                              : Icons.arrow_forward_rounded,
                          size: 18,
                        ),
                        label: Text(
                          _pageIndex == _totalPages - 1 ? 'Finish' : 'Next',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                        onPressed: () {
                          if (_pageIndex < _totalPages - 1) {
                            _pageCtrl.nextPage(
                              duration: const Duration(milliseconds: 280),
                              curve: Curves.easeOutCubic,
                            );
                          } else {
                            _finish();
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWelcomeStyleStep(
    CyberPalette palette,
    AppPreferencesState prefs,
    AppPreferencesNotifier prefsNotifier,
  ) {
    final isDaylight = prefs.themeMode == AppThemeMode.daylight;
    final appVersion = ref.watch(
      appUpdateProvider.select((u) => u.identity.versionName),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        children: [
          _buildHeroIcon(Icons.devices_other_rounded, palette.primary),
          const SizedBox(height: 10),
          _buildBadge('v$appVersion', palette.primary),
          const SizedBox(height: 10),
          Text(
            'Your Phone, Now Your PC Command Deck',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '1) Run the small Host Agent on your PC\n'
            '2) Connect over home Wi-Fi with a 6-digit PIN or QR\n'
            '3) Control mouse, screen, Wake-on-LAN & AI from here.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textSecondary,
              fontSize: 12.5,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: palette.surface.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: palette.glassBorderIdle),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Pick Your Look & Accent Glow',
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ChoiceChip(
                      label: const Text('Obsidian Dark'),
                      selected: !isDaylight,
                      onSelected: (_) =>
                          prefsNotifier.setThemeMode(AppThemeMode.dark),
                    ),
                    ChoiceChip(
                      label: const Text('Daylight Light'),
                      selected: isDaylight,
                      onSelected: (_) =>
                          prefsNotifier.setThemeMode(AppThemeMode.daylight),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final preset in CyberAccentPreset.values)
                      GestureDetector(
                        onTap: () => prefsNotifier.setAccent(preset),
                        child: Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isDaylight
                                ? preset.daylightPrimary
                                : preset.primary,
                            border: Border.all(
                              color: prefs.accent == preset
                                  ? Colors.white
                                  : Colors.transparent,
                              width: 2.2,
                            ),
                          ),
                          child: prefs.accent == preset
                              ? const Icon(Icons.check_rounded,
                                  size: 16, color: Colors.white)
                              : null,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectPcStep(CyberPalette palette) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        children: [
          _buildHeroIcon(Icons.qr_code_scanner_rounded, palette.success),
          const SizedBox(height: 10),
          _buildBadge('Step 1 of Pairing', palette.success),
          const SizedBox(height: 10),
          Text(
            'Pair Your First Computer in 30s',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 10),
          _tipTile(
            palette,
            Icons.laptop_windows_rounded,
            'On Windows PC: Double-click the Host Agent .EXE',
            'It displays a large 6-digit PIN and scannable QR code.',
          ),
          _tipTile(
            palette,
            Icons.wifi_find_rounded,
            'On This Phone: Scan Wi-Fi or Paste Pair Link',
            'Tap Scan Wi-Fi below to discover PCs automatically, or paste an ainet:// link.',
          ),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              if (widget.onScanWifi != null)
                FilledButton.icon(
                  onPressed: () => _finish(followUp: widget.onScanWifi),
                  icon: const Icon(Icons.radar_rounded, size: 17),
                  label: const Text('Scan Wi-Fi Now'),
                ),
              if (widget.onAddHost != null)
                OutlinedButton.icon(
                  onPressed: () => _finish(followUp: widget.onAddHost),
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: const Text('Add PC / Paste Link'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTouchStreamStep(CyberPalette palette) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        children: [
          _buildHeroIcon(Icons.touch_app_rounded, palette.primary),
          const SizedBox(height: 10),
          _buildBadge('Touch & 60 FPS Screen', palette.primary),
          const SizedBox(height: 10),
          Text(
            'Control Mouse & Keyboard Effortlessly',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 10),
          _tipTile(palette, Icons.ads_click_rounded, '1-Finger Tap',
              'Left-click right where you tap (or trackpad click).'),
          _tipTile(palette, Icons.pan_tool_alt_rounded, '2-Finger Tap & Drag',
              '2-finger tap = right-click • 2-finger drag = smooth scroll.'),
          _tipTile(palette, Icons.pinch_rounded, 'Pinch to Zoom + Keyboard Bar',
              'Zoom into tiny UI text cleanly and use sticky Ctrl/Alt/Win keys.'),
        ],
      ),
    );
  }

  Widget _buildAiMemoryStep(CyberPalette palette) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        children: [
          _buildHeroIcon(Icons.psychology_rounded, palette.secondary),
          const SizedBox(height: 10),
          _buildBadge('AI Companion + Memory', palette.secondary),
          const SizedBox(height: 10),
          Text(
            'One AI for 1 PC, Several PCs, or All PCs',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 10),
          _tipTile(
            palette,
            Icons.key_rounded,
            'Your Choice of AI Brain',
            'Add Gemini, OpenAI, or Claude API keys (Android Keystore), or run free local Ollama / LM Studio.',
          ),
          _tipTile(
            palette,
            Icons.hub_rounded,
            'Broadcast or Pick Exact PCs',
            'Switch between Single PC, Selected Subset, or All PCs at once before sending a task.',
          ),
          _tipTile(
            palette,
            Icons.memory_rounded,
            'Remembers Each PC Separately',
            'Say "Use Zen browser on Desktop and Chrome on Laptop" — AI opens the right browser per PC!',
          ),
          if (widget.onOpenAiProviders != null) ...[
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              onPressed: () => _finish(followUp: widget.onOpenAiProviders),
              icon: const Icon(Icons.tune_rounded, size: 17),
              label: const Text('Configure AI Provider'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildReadinessStep(CyberPalette palette) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        children: [
          _buildHeroIcon(Icons.rocket_launch_rounded, palette.success),
          const SizedBox(height: 10),
          _buildBadge('Live Readiness Check', palette.success),
          const SizedBox(height: 10),
          Text(
            "You're Ready to Roll!",
            textAlign: TextAlign.center,
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          _readinessRow(
            palette,
            done: widget.hostCount > 0,
            title: widget.hostCount > 0
                ? '${widget.hostCount} Workstation(s) Paired'
                : 'No PC Paired Yet (You can scan anytime)',
            subtitle: 'Use Fleet -> Scan Wi-Fi or Add Workstation.',
          ),
          _readinessRow(
            palette,
            done: widget.hasAiConfigured,
            title: widget.hasAiConfigured
                ? 'AI Provider Ready'
                : 'AI Companion Ready for Setup',
            subtitle: 'Add an API key or scan local Ollama in the AI tab.',
          ),
          if (widget.onOpenAiTab != null) ...[
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => _finish(followUp: widget.onOpenAiTab),
              icon: const Icon(Icons.auto_awesome_rounded, size: 17),
              label: const Text('Open AI Companion Tab'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHeroIcon(IconData icon, Color accent) {
    return Container(
      width: 68,
      height: 68,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [
            accent.withValues(alpha: 0.28),
            accent.withValues(alpha: 0.06),
          ],
        ),
        border: Border.all(color: accent.withValues(alpha: 0.55), width: 1.5),
      ),
      child: Icon(icon, color: accent, size: 32),
    );
  }

  Widget _buildBadge(String label, Color accent) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: accent.withValues(alpha: 0.42)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: accent,
          fontSize: 11,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _tipTile(
    CyberPalette palette,
    IconData icon,
    String title,
    String subtitle,
  ) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: palette.surface.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.glassBorderIdle),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: palette.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11.5,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _readinessRow(
    CyberPalette palette, {
    required bool done,
    required String title,
    required String subtitle,
  }) {
    final accent = done ? palette.success : palette.primary;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(
            done ? Icons.check_circle_rounded : Icons.radio_button_unchecked,
            size: 20,
            color: accent,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
