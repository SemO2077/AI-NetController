import 'package:flutter/material.dart';

import '../../theme/fluid_theme.dart';
import '../widgets/liquid_glass_surface.dart';
import 'stream_settings_popover.dart';

/// Compact bottom Liquid Glass Thumb Pill with expandable Controls Sheet
/// for controlling the active remote desktop stream without HUD clutter.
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
  final VoidCallback? onWinTab;
  final VoidCallback? onWinD;
  final VoidCallback onEscKey;
  final VoidCallback onShowClipboard;
  final VoidCallback onShowAudio;
  final VoidCallback onOpenDiagnostics;
  final bool isZoomed;
  final double zoomScale;
  final VoidCallback? onResetZoom;
  final UiHandedness handedness;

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
    this.onWinTab,
    this.onWinD,
    required this.onEscKey,
    required this.onShowClipboard,
    required this.onShowAudio,
    required this.onOpenDiagnostics,
    this.isZoomed = false,
    this.zoomScale = 1.0,
    this.onResetZoom,
    this.handedness = UiHandedness.right,
  });

  String get _activeModeLabel {
    if (isDragMode) return 'DRAG';
    if (isTrackpadMode) return 'PAD';
    return 'TOUCH';
  }

  IconData get _activeModeIcon {
    if (isDragMode) return Icons.pan_tool_alt_rounded;
    if (isTrackpadMode) return Icons.mouse_rounded;
    return Icons.touch_app_rounded;
  }

  void _cycleInputMode() {
    if (isTouchMode) {
      onSelectTrackpad();
    } else if (isTrackpadMode) {
      onToggleDrag();
    } else {
      onSelectTouch();
    }
  }

  void _openControlsSheet(BuildContext context) {
    final palette = CyberPalette.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetCtx) {
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: LiquidGlassSurface(
              key: const ValueKey('viewport-controls-popover-sheet'),
              borderRadius: 26,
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
                        Icon(
                          Icons.tune_rounded,
                          size: 18,
                          color: palette.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Stream Controls & Shortcuts',
                            style: TextStyle(
                              color: palette.textPrimary,
                              fontWeight: FontWeight.w800,
                              fontSize: 15,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: () => Navigator.of(sheetCtx).pop(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'POINTER MODE',
                      style: TextStyle(
                        color: palette.textSecondary,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.7,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _buildDockButton(
                          sheetCtx,
                          'TOUCH',
                          () {
                            onSelectTouch();
                            Navigator.of(sheetCtx).pop();
                          },
                          icon: Icons.touch_app_rounded,
                          isAccent: isTouchMode,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          'DRAG',
                          () {
                            onToggleDrag();
                            Navigator.of(sheetCtx).pop();
                          },
                          icon: Icons.pan_tool_alt_rounded,
                          isWarning: isDragMode,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          'PAD',
                          () {
                            onSelectTrackpad();
                            Navigator.of(sheetCtx).pop();
                          },
                          icon: Icons.mouse_rounded,
                          isAccent: isTrackpadMode,
                        ),
                        _buildDockButton(sheetCtx, 'L-CLICK', onLeftClick),
                        _buildDockButton(sheetCtx, 'R-CLICK', onRightClick),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'WINDOWS COMBOS & KEYS',
                      style: TextStyle(
                        color: palette.textSecondary,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.7,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _buildDockButton(sheetCtx, 'WIN', onWinKey),
                        _buildDockButton(sheetCtx, 'ALT+TAB', onAltTab),
                        if (onWinTab != null)
                          _buildDockButton(sheetCtx, 'WIN+TAB', onWinTab!),
                        if (onWinD != null)
                          _buildDockButton(sheetCtx, 'WIN+D', onWinD!),
                        _buildDockButton(sheetCtx, 'ESC', onEscKey),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'STREAM & DISPLAYS',
                      style: TextStyle(
                        color: palette.textSecondary,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.7,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _buildDockButton(
                          sheetCtx,
                          'Q:$qualityShortLabel',
                          onCycleQualityPreset,
                          icon: Icons.hd_rounded,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          'FPS:$targetFps',
                          onCycleTargetFps,
                          icon: Icons.speed_rounded,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          monitorsCount > 1 ? 'MON $activeMonitorIdx/$monitorsCount' : 'MON',
                          () {
                            Navigator.of(sheetCtx).pop();
                            onShowMonitorSwitcher();
                          },
                          icon: Icons.desktop_windows_rounded,
                          isAccent: monitorsCount > 1,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          switch (videoFit) {
                            BoxFit.cover => 'COVER',
                            BoxFit.none => '1:1',
                            _ => 'CONTAIN',
                          },
                          onToggleFitMode,
                          icon: Icons.fit_screen_rounded,
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'OPTICS & TOOLS',
                      style: TextStyle(
                        color: palette.textSecondary,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.7,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _buildDockButton(
                          sheetCtx,
                          'CLIP',
                          () {
                            Navigator.of(sheetCtx).pop();
                            onShowClipboard();
                          },
                          icon: Icons.content_paste_rounded,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          'AUDIO',
                          () {
                            Navigator.of(sheetCtx).pop();
                            onShowAudio();
                          },
                          icon: Icons.volume_up_rounded,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          'GESTURES',
                          () {
                            Navigator.of(sheetCtx).pop();
                            StreamSettingsPopover.showGestureGuide(context);
                          },
                          icon: Icons.gesture_rounded,
                        ),
                        _buildDockButton(
                          sheetCtx,
                          'INFO',
                          () {
                            Navigator.of(sheetCtx).pop();
                            onOpenDiagnostics();
                          },
                          icon: Icons.analytics_outlined,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final sigma = palette.effectiveBlurSigma;
    final dock = Container(
      key: const ValueKey('viewport-thumb-pill'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: palette.surfaceElevated.withValues(
          alpha: sigma > 0 ? (palette.isDaylight ? 0.92 : 0.86) : 0.96,
        ),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: palette.isDaylight
              ? Colors.white.withValues(alpha: 0.90)
              : palette.primary.withValues(alpha: 0.42),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: palette.isDaylight ? 0.14 : 0.30,
            ),
            blurRadius: 14,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildDockButton(
              context,
              _activeModeLabel,
              _cycleInputMode,
              key: const ValueKey('viewport-mode-cycle-btn'),
              icon: _activeModeIcon,
              isAccent: isTouchMode || isTrackpadMode,
              isWarning: isDragMode,
            ),
            const SizedBox(width: 4),
            if (isTrackpadMode) ...[
              _buildDockButton(
                context,
                'L-CLICK',
                onLeftClick,
                isAccent: true,
              ),
              const SizedBox(width: 4),
              _buildDockButton(
                context,
                'R-CLICK',
                onRightClick,
                key: const ValueKey('viewport-rclick-btn'),
              ),
            ] else ...[
              _buildDockButton(
                context,
                monitorsCount > 1 ? 'MON $activeMonitorIdx' : 'MON',
                onShowMonitorSwitcher,
                key: const ValueKey('viewport-dock-mon-btn'),
                icon: Icons.desktop_windows_rounded,
                isAccent: monitorsCount > 1,
              ),
              const SizedBox(width: 4),
              _buildDockButton(
                context,
                'WIN',
                onWinKey,
                key: const ValueKey('viewport-dock-win-btn'),
              ),
              const SizedBox(width: 4),
              _buildDockButton(
                context,
                'ALT+TAB',
                onAltTab,
                key: const ValueKey('viewport-dock-alttab-btn'),
              ),
              const SizedBox(width: 4),
              _buildDockButton(
                context,
                'CLIP',
                onShowClipboard,
                key: const ValueKey('viewport-dock-clip-btn'),
                icon: Icons.content_paste_rounded,
              ),
            ],
            const SizedBox(width: 4),
            _buildDockButton(
              context,
              'KB',
              onToggleKeyboardBar,
              key: const ValueKey('viewport-key-btn'),
              icon: Icons.keyboard_rounded,
              isAccent: showKeyboardBar,
            ),
            if (isZoomed && onResetZoom != null) ...[
              const SizedBox(width: 4),
              _buildDockButton(
                context,
                '${zoomScale.toStringAsFixed(1)}x',
                onResetZoom!,
                key: const ValueKey('viewport-dock-zoom-reset-btn'),
                icon: Icons.zoom_out_map_rounded,
                isAccent: true,
              ),
            ],
            _buildDockDivider(palette),
            _buildDockButton(
              context,
              'Controls',
              () => _openControlsSheet(context),
              key: const ValueKey('viewport-controls-more-btn'),
              icon: Icons.more_horiz_rounded,
              isAccent: true,
            ),
          ],
        ),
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
