import 'package:flutter/material.dart';

import '../../theme/fluid_theme.dart';

/// Stateless bottom HUD pill bar for controlling the active remote stream.
class ViewportControllerDock extends StatelessWidget {
  final bool isTouchMode;
  final bool isDragMode;
  final bool isTrackpadMode;
  final bool showKeyboardBar;
  final BoxFit videoFit;
  final String qualityShortLabel;
  final int targetFps;
  final int monitorsCount;
  final int activeMonitorIdx;
  final VoidCallback onSelectTouch;
  final VoidCallback onToggleDrag;
  final VoidCallback onSelectTrackpad;
  final VoidCallback onToggleKeyboardBar;
  final VoidCallback onToggleFitMode;
  final VoidCallback onCycleQualityPreset;
  final VoidCallback onCycleTargetFps;
  final VoidCallback onShowMonitorSwitcher;
  final VoidCallback onLeftClick;
  final VoidCallback onRightClick;
  final VoidCallback onWinKey;
  final VoidCallback onAltTab;
  final VoidCallback onEscKey;
  final VoidCallback onShowClipboard;
  final VoidCallback onShowAudio;
  final VoidCallback onOpenDiagnostics;

  const ViewportControllerDock({
    super.key,
    required this.isTouchMode,
    required this.isDragMode,
    required this.isTrackpadMode,
    required this.showKeyboardBar,
    required this.videoFit,
    required this.qualityShortLabel,
    required this.targetFps,
    required this.monitorsCount,
    required this.activeMonitorIdx,
    required this.onSelectTouch,
    required this.onToggleDrag,
    required this.onSelectTrackpad,
    required this.onToggleKeyboardBar,
    required this.onToggleFitMode,
    required this.onCycleQualityPreset,
    required this.onCycleTargetFps,
    required this.onShowMonitorSwitcher,
    required this.onLeftClick,
    required this.onRightClick,
    required this.onWinKey,
    required this.onAltTab,
    required this.onEscKey,
    required this.onShowClipboard,
    required this.onShowAudio,
    required this.onOpenDiagnostics,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final sigma = palette.effectiveBlurSigma;
    final monLabel = monitorsCount > 1 ? 'MON $activeMonitorIdx' : 'MON';
    final dock = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: palette.surfaceElevated.withValues(
          alpha: sigma > 0 ? (palette.isDaylight ? 0.92 : 0.86) : 0.96,
        ),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: palette.isDaylight
              ? Colors.white.withValues(alpha: 0.90)
              : palette.primary.withValues(alpha: 0.36),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: palette.isDaylight ? 0.14 : 0.28,
            ),
            blurRadius: 14,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildDockButton(
            context,
            'TOUCH',
            onSelectTouch,
            icon: Icons.touch_app_rounded,
            isAccent: isTouchMode,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            'DRAG',
            onToggleDrag,
            icon: Icons.pan_tool_alt_rounded,
            isWarning: isDragMode,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            'PAD',
            onSelectTrackpad,
            icon: Icons.mouse_rounded,
            isAccent: isTrackpadMode,
          ),
          _buildDockDivider(palette),
          _buildDockButton(
            context,
            'KEY',
            onToggleKeyboardBar,
            icon: Icons.keyboard_rounded,
            isAccent: showKeyboardBar,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            videoFit == BoxFit.contain ? 'FIT' : 'FILL',
            onToggleFitMode,
            icon: videoFit == BoxFit.contain
                ? Icons.fit_screen_rounded
                : Icons.crop_free_rounded,
            isAccent: videoFit == BoxFit.cover,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            'Q:$qualityShortLabel',
            onCycleQualityPreset,
            key: const ValueKey('viewport-quality-btn'),
            icon: Icons.hd_rounded,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            'FPS:$targetFps',
            onCycleTargetFps,
            key: const ValueKey('viewport-fps-btn'),
            icon: Icons.speed_rounded,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            monLabel,
            onShowMonitorSwitcher,
            key: const ValueKey('viewport-monitor-btn'),
            icon: Icons.desktop_windows_rounded,
            isAccent: monitorsCount > 1,
          ),
          _buildDockDivider(palette),
          _buildDockButton(
            context,
            'L-CLICK',
            onLeftClick,
            isAccent: isTrackpadMode,
          ),
          const SizedBox(width: 4),
          _buildDockButton(context, 'R-CLICK', onRightClick),
          const SizedBox(width: 4),
          _buildDockButton(context, 'WIN', onWinKey),
          const SizedBox(width: 4),
          _buildDockButton(context, 'ALT+TAB', onAltTab),
          const SizedBox(width: 4),
          _buildDockButton(context, 'ESC', onEscKey),
          _buildDockDivider(palette),
          _buildDockButton(
            context,
            'CLIP',
            onShowClipboard,
            icon: Icons.content_paste_rounded,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            'AUDIO',
            onShowAudio,
            icon: Icons.volume_up_rounded,
          ),
          const SizedBox(width: 4),
          _buildDockButton(
            context,
            'INFO',
            onOpenDiagnostics,
            icon: Icons.analytics_outlined,
          ),
        ],
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: dock,
    );
  }

  Widget _buildDockDivider(CyberPalette palette) {
    return Container(
      width: 1,
      height: 18,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      color: palette.dividerColor,
    );
  }

  Widget _buildDockButton(
    BuildContext context,
    String label,
    VoidCallback onTap, {
    Key? key,
    IconData? icon,
    bool isAccent = false,
    bool isWarning = false,
  }) {
    final palette = context.palette;
    final Color activeColor = isWarning ? palette.warning : palette.primary;
    final bool highlighted = isAccent || isWarning;

    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: highlighted
              ? activeColor.withValues(
                  alpha: palette.isDaylight ? 0.16 : 0.26,
                )
              : palette.isDaylight
                  ? palette.primary.withValues(alpha: 0.06)
                  : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: highlighted ? activeColor : palette.dividerColor,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 13,
                color: highlighted ? activeColor : palette.textSecondary,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                color: highlighted ? activeColor : palette.textPrimary,
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
