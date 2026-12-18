import 'package:flutter/material.dart';

import '../../services/app_preferences.dart';
import '../../theme/fluid_theme.dart';
import '../widgets/liquid_glass_surface.dart';

/// Non-blurred translucent Neon Cyber-Glass Stream Settings Popover shown over
/// live 60/120Hz video (`enableBlur: false` to prevent GPU readback jank).
class StreamSettingsPopover extends StatelessWidget {
  final String qualityPreset;
  final int targetFps;
  final String preferredCodec;
  final String activeCodecName;
  final bool hwHevcSupported;
  final bool hwH264Supported;
  final BoxFit videoFit;
  final bool miniStatsPinned;
  final bool hostViewOnly;
  final bool isRefreshingMonitors;
  final List<Map<String, dynamic>> monitors;
  final int activeMonitorIdx;
  final ValueChanged<String> onQualityChanged;
  final ValueChanged<int> onFpsChanged;
  final ValueChanged<String> onCodecChanged;
  final ValueChanged<BoxFit> onFitChanged;
  final ValueChanged<bool> onMiniStatsToggled;
  final ValueChanged<int> onSelectMonitor;
  final VoidCallback onRefreshMonitors;
  final VoidCallback onShowAudio;
  final VoidCallback onOpenDiagnostics;
  final VoidCallback? onAskAi;
  final bool keyboardPeekEnabled;
  final ValueChanged<bool>? onKeyboardPeekChanged;

  const StreamSettingsPopover({
    super.key,
    required this.qualityPreset,
    required this.targetFps,
    required this.preferredCodec,
    required this.activeCodecName,
    required this.hwHevcSupported,
    required this.hwH264Supported,
    required this.videoFit,
    required this.miniStatsPinned,
    required this.hostViewOnly,
    required this.isRefreshingMonitors,
    required this.monitors,
    required this.activeMonitorIdx,
    required this.onQualityChanged,
    required this.onFpsChanged,
    required this.onCodecChanged,
    required this.onFitChanged,
    required this.onMiniStatsToggled,
    required this.onSelectMonitor,
    required this.onRefreshMonitors,
    required this.onShowAudio,
    required this.onOpenDiagnostics,
    this.onAskAi,
    this.keyboardPeekEnabled = true,
    this.onKeyboardPeekChanged,
  });

  static Future<void> showGestureGuide(BuildContext context) {
    final palette = CyberPalette.of(context);
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          child: LiquidGlassSurface(
            key: const ValueKey('viewport-gesture-guide-sheet'),
            borderRadius: 24,
            enableBlur: false,
            isSelected: true,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.gesture_rounded, size: 18, color: palette.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Gesture Guide',
                          style: TextStyle(
                            color: palette.textPrimary,
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const _GestureGuideRow(
                    badge: '1F TAP',
                    title: 'Left-click (instant)',
                    detail: 'Double-tap & hold engages drag lock',
                  ),
                  const _GestureGuideRow(
                    badge: 'LONG',
                    title: 'Right-click',
                    detail: 'Hold briefly for context menu',
                  ),
                  const _GestureGuideRow(
                    badge: '2F TAP',
                    title: 'Quick right-click',
                    detail: 'Drag with 2 fingers to scroll, spread to zoom 1x–4x',
                  ),
                  const _GestureGuideRow(
                    badge: '3F TAP',
                    title: 'Show / Hide HUD',
                    detail: 'Unobstructed fullscreen desktop toggle',
                  ),
                  const _GestureGuideRow(
                    badge: '3F ↑ / ↓',
                    title: 'Task View / Show Desktop',
                    detail: 'Win+Tab (swipe up) · Win+D (swipe down)',
                  ),
                  const _GestureGuideRow(
                    badge: '3F ← / →',
                    title: 'Switch App (Alt+Tab)',
                    detail: 'Cycle foreground host windows',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: LiquidGlassSurface(
          key: const ValueKey('viewport-stream-settings-popover'),
          borderRadius: 24,
          enableBlur: false,
          isSelected: true,
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Row(
                  children: [
                    Icon(Icons.tune_rounded, size: 18, color: palette.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Stream Settings',
                            style: TextStyle(
                              color: palette.textPrimary,
                              fontWeight: FontWeight.w800,
                              fontSize: 15,
                            ),
                          ),
                          Text(
                            'Active: $activeCodecName · ${hostViewOnly ? 'VIEW-ONLY' : 'INTERACTIVE'}',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.5,
                              color: hostViewOnly ? palette.accent : palette.textSecondary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Quality segmented selector
                const _SectionHeader(label: 'QUALITY'),
                const SizedBox(height: 6),
                _SegmentedOptionRow<String>(
                  palette: palette,
                  selected: qualityPreset,
                  onSelected: onQualityChanged,
                  options: kValidStreamQualityPresets
                      .map((p) => (
                            key: ValueKey('stream-quality-$p'),
                            value: p,
                            label: switch (p) {
                              'low' => 'LOW',
                              'balanced' => 'BAL',
                              'crisp' => 'CRISP',
                              'ultra' => 'ULTRA',
                              _ => 'AUTO',
                            },
                            enabled: true,
                          ))
                      .toList(growable: false),
                ),
                const SizedBox(height: 12),

                // FPS segmented selector
                const _SectionHeader(label: 'TARGET FPS'),
                const SizedBox(height: 6),
                _SegmentedOptionRow<int>(
                  palette: palette,
                  selected: targetFps,
                  onSelected: onFpsChanged,
                  options: const [30, 60, 90, 120]
                      .map((fps) => (
                            key: ValueKey('stream-fps-$fps'),
                            value: fps,
                            label: '$fps',
                            enabled: true,
                          ))
                      .toList(growable: false),
                ),
                const SizedBox(height: 12),

                // Codec segmented selector
                const _SectionHeader(label: 'VIDEO CODEC'),
                const SizedBox(height: 6),
                _SegmentedOptionRow<String>(
                  palette: palette,
                  selected: preferredCodec,
                  onSelected: onCodecChanged,
                  options: [
                    (
                      key: const ValueKey('stream-codec-auto'),
                      value: 'auto',
                      label: 'AUTO',
                      enabled: true,
                    ),
                    (
                      key: const ValueKey('stream-codec-hevc'),
                      value: 'hevc',
                      label: 'HEVC',
                      enabled: hwHevcSupported,
                    ),
                    (
                      key: const ValueKey('stream-codec-h264'),
                      value: 'h264',
                      label: 'H.264',
                      enabled: hwH264Supported,
                    ),
                    (
                      key: const ValueKey('stream-codec-jpeg'),
                      value: 'jpeg',
                      label: 'JPEG',
                      enabled: true,
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Scale Fit selector
                const _SectionHeader(label: 'SCALE FIT'),
                const SizedBox(height: 6),
                _SegmentedOptionRow<BoxFit>(
                  palette: palette,
                  selected: videoFit,
                  onSelected: onFitChanged,
                  options: const [
                    (
                      key: ValueKey('stream-fit-contain'),
                      value: BoxFit.contain,
                      label: 'CONTAIN',
                      enabled: true,
                    ),
                    (
                      key: ValueKey('stream-fit-cover'),
                      value: BoxFit.cover,
                      label: 'COVER',
                      enabled: true,
                    ),
                    (
                      key: ValueKey('stream-fit-none'),
                      value: BoxFit.none,
                      label: '1:1',
                      enabled: true,
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Displays section with host label, resolution & PRIMARY badge
                Row(
                  children: [
                    const Expanded(child: _SectionHeader(label: 'DISPLAYS')),
                    InkWell(
                      key: const ValueKey('stream-refresh-monitors-btn'),
                      onTap: onRefreshMonitors,
                      borderRadius: BorderRadius.circular(999),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (isRefreshingMonitors)
                              SizedBox(
                                width: 11,
                                height: 11,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                  color: palette.primary,
                                ),
                              )
                            else
                              Icon(Icons.refresh_rounded, size: 13, color: palette.primary),
                            const SizedBox(width: 4),
                            Text(
                              isRefreshingMonitors ? 'SCANNING' : 'REFRESH',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                                color: palette.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                if (monitors.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    decoration: BoxDecoration(
                      color: palette.surface.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: palette.dividerColor),
                    ),
                    child: Text(
                      isRefreshingMonitors
                          ? 'Scanning host monitors...'
                          : 'Display 1 (Active) — tap REFRESH to detect secondary monitors',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.5,
                        color: palette.textSecondary,
                      ),
                    ),
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: monitors.map((mon) {
                      final int idx = (mon['index'] as num?)?.toInt() ?? 1;
                      final int w = (mon['width'] as num?)?.toInt() ?? 0;
                      final int h = (mon['height'] as num?)?.toInt() ?? 0;
                      final bool isPrimary = mon['primary'] == true || idx == 1;
                      final String rawLabel = (mon['label'] ?? mon['name'] ?? '').toString().trim();
                      final String label = rawLabel.isNotEmpty ? rawLabel : 'Display $idx';
                      final String res = (w > 0 && h > 0) ? '$w×$h' : 'Active';
                      final bool selected = idx == activeMonitorIdx;
                      return InkWell(
                        key: ValueKey('stream-monitor-card-$idx'),
                        onTap: () => onSelectMonitor(idx),
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          constraints: const BoxConstraints(minWidth: 132),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            color: selected
                                ? palette.primary.withValues(alpha: 0.18)
                                : palette.surface.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: selected ? palette.primary : palette.dividerColor,
                              width: selected ? 1.3 : 1.0,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.desktop_windows_rounded,
                                    size: 13,
                                    color: selected ? palette.primary : palette.textSecondary,
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    label,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w800,
                                      color: palette.textPrimary,
                                    ),
                                  ),
                                  if (isPrimary) ...[
                                    const SizedBox(width: 5),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: palette.success.withValues(alpha: 0.18),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        'PRIMARY',
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 8,
                                          fontWeight: FontWeight.w800,
                                          color: palette.success,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(
                                res,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10,
                                  color: palette.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }).toList(growable: false),
                  ),
                const SizedBox(height: 12),

                // Quick toggles & tools
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _QuickActionChip(
                      key: const ValueKey('stream-toggle-mini-stats'),
                      palette: palette,
                      icon: Icons.speed_rounded,
                      label: miniStatsPinned ? 'Mini-Stats: ON' : 'Mini-Stats',
                      highlighted: miniStatsPinned,
                      onTap: () => onMiniStatsToggled(!miniStatsPinned),
                    ),
                    if (onKeyboardPeekChanged != null)
                      _QuickActionChip(
                        key: const ValueKey('stream-toggle-kb-peek'),
                        palette: palette,
                        icon: Icons.vertical_align_top_rounded,
                        label: keyboardPeekEnabled ? 'KB Peek: ON' : 'KB Peek',
                        highlighted: keyboardPeekEnabled,
                        onTap: () => onKeyboardPeekChanged!(!keyboardPeekEnabled),
                      ),
                    _QuickActionChip(
                      palette: palette,
                      icon: Icons.volume_up_rounded,
                      label: 'Audio',
                      onTap: () {
                        Navigator.of(context).pop();
                        onShowAudio();
                      },
                    ),
                    if (onAskAi != null)
                      _QuickActionChip(
                        key: const ValueKey('viewport-ask-ai-btn'),
                        palette: palette,
                        icon: Icons.auto_awesome_rounded,
                        label: 'Ask AI',
                        highlighted: true,
                        onTap: () {
                          Navigator.of(context).pop();
                          onAskAi!();
                        },
                      ),
                    _QuickActionChip(
                      palette: palette,
                      icon: Icons.gesture_rounded,
                      label: 'Gestures',
                      onTap: () {
                        Navigator.of(context).pop();
                        showGestureGuide(context);
                      },
                    ),
                    _QuickActionChip(
                      palette: palette,
                      icon: Icons.analytics_outlined,
                      label: 'Diagnostics',
                      onTap: () {
                        Navigator.of(context).pop();
                        onOpenDiagnostics();
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String label;
  const _SectionHeader({required this.label});

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: TextStyle(
        color: CyberPalette.of(context).textSecondary,
        fontSize: 10,
        fontWeight: FontWeight.w800,
        letterSpacing: 0.75,
      ),
    );
  }
}

class _SegmentedOptionRow<T> extends StatelessWidget {
  final CyberPalette palette;
  final T selected;
  final ValueChanged<T> onSelected;
  final List<({Key key, T value, String label, bool enabled})> options;

  const _SegmentedOptionRow({
    required this.palette,
    required this.selected,
    required this.onSelected,
    required this.options,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: options.map((opt) {
        final bool isSel = opt.value == selected;
        return Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2.5),
            child: InkWell(
              key: opt.key,
              onTap: opt.enabled ? () => onSelected(opt.value) : null,
              borderRadius: BorderRadius.circular(10),
              child: Container(
                constraints: const BoxConstraints(minHeight: 34),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: isSel
                      ? palette.primary.withValues(alpha: palette.isDaylight ? 0.18 : 0.28)
                      : palette.surface.withValues(alpha: opt.enabled ? 0.45 : 0.18),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isSel
                        ? palette.primary
                        : palette.dividerColor.withValues(alpha: opt.enabled ? 1.0 : 0.4),
                    width: isSel ? 1.25 : 1.0,
                  ),
                ),
                child: Text(
                  opt.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    color: !opt.enabled
                        ? palette.textTertiary
                        : (isSel ? palette.primary : palette.textPrimary),
                  ),
                ),
              ),
            ),
          ),
        );
      }).toList(growable: false),
    );
  }
}

class _QuickActionChip extends StatelessWidget {
  final CyberPalette palette;
  final IconData icon;
  final String label;
  final bool highlighted;
  final VoidCallback onTap;

  const _QuickActionChip({
    super.key,
    required this.palette,
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlighted = false,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: highlighted
              ? palette.primary.withValues(alpha: 0.18)
              : palette.surface.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: highlighted ? palette.primary.withValues(alpha: 0.6) : palette.dividerColor,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: highlighted ? palette.primary : palette.textSecondary),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: highlighted ? palette.primary : palette.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GestureGuideRow extends StatelessWidget {
  final String badge;
  final String title;
  final String detail;

  const _GestureGuideRow({
    required this.badge,
    required this.title,
    required this.detail,
  });

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Container(
            width: 66,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: palette.primary.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: palette.primary.withValues(alpha: 0.45)),
            ),
            child: Text(
              badge,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 9.5,
                fontWeight: FontWeight.w800,
                color: palette.primary,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: palette.textPrimary,
                  ),
                ),
                Text(
                  detail,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: palette.textSecondary,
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
