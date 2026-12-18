import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'controller/host_controller.dart';
import 'models/models.dart';
import 'screens/pairing_screen.dart';
import 'screens/security_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/stream_center_screen.dart';
import 'screens/telemetry_screen.dart';
import 'screens/updates_screen.dart';
import 'theme/cyber_glass_theme.dart';
import 'widgets/desktop_ambient_backdrop.dart';
import 'widgets/glass_card.dart';
import 'widgets/hitl_approval_dialog.dart';

/// Root Flutter widget for the AI NetController Windows control panel.
class HostControlApp extends StatelessWidget {
  const HostControlApp({
    super.key,
    required this.controller,
    this.clock,
  });

  final HostController controller;
  final DateTime Function()? clock;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller.themeRevision,
      builder: (context, _) {
        final palette = controller.palette;
        return MaterialApp(
          title: 'AI NetController Host',
          debugShowCheckedModeBanner: false,
          theme: buildCyberGlassTheme(palette),
          home: HostShellScreen(controller: controller, clock: clock),
        );
      },
    );
  }
}

class HostShellScreen extends StatefulWidget {
  const HostShellScreen({
    super.key,
    required this.controller,
    this.clock,
  });

  final HostController controller;
  final DateTime Function()? clock;

  @override
  State<HostShellScreen> createState() => _HostShellScreenState();
}

class _HostShellScreenState extends State<HostShellScreen> {
  static const int _maxPromptedApprovalIds = 200;
  static const List<String> _screenTitles = <String>[
    'Live Telemetry',
    'Stream & Displays',
    'QR Pairing',
    'Security & HITL',
    'Updates',
    'Settings',
  ];

  int _selectedIndex = 0;
  bool _hitlModalOpen = false;
  final LinkedHashSet<String> _promptedApprovalIds = LinkedHashSet<String>();
  int _lastShownToastSeq = 0;
  late List<Widget> _screens;

  @override
  void initState() {
    super.initState();
    _lastShownToastSeq = widget.controller.toastSequence;
    _screens = _buildScreens(widget.controller);
    widget.controller.securityRevision.addListener(_maybePresentHitlDialog);
    widget.controller.connectionRevision.addListener(_maybeShowActionToast);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _maybePresentHitlDialog();
      _maybeShowActionToast();
    });
  }

  List<Widget> _buildScreens(HostController controller) => <Widget>[
        RepaintBoundary(child: TelemetryScreen(controller: controller)),
        RepaintBoundary(child: StreamCenterScreen(controller: controller)),
        RepaintBoundary(child: PairingScreen(controller: controller)),
        RepaintBoundary(child: SecurityScreen(controller: controller)),
        RepaintBoundary(child: UpdatesScreen(controller: controller)),
        RepaintBoundary(child: SettingsScreen(controller: controller)),
      ];

  @override
  void didUpdateWidget(covariant HostShellScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.securityRevision
          .removeListener(_maybePresentHitlDialog);
      oldWidget.controller.connectionRevision
          .removeListener(_maybeShowActionToast);
      _lastShownToastSeq = widget.controller.toastSequence;
      _screens = _buildScreens(widget.controller);
      widget.controller.securityRevision.addListener(_maybePresentHitlDialog);
      widget.controller.connectionRevision.addListener(_maybeShowActionToast);
    }
  }

  @override
  void dispose() {
    widget.controller.securityRevision.removeListener(_maybePresentHitlDialog);
    widget.controller.connectionRevision.removeListener(_maybeShowActionToast);
    super.dispose();
  }

  void _rememberPrompted(String approvalId) {
    _promptedApprovalIds.remove(approvalId);
    _promptedApprovalIds.add(approvalId);
    while (_promptedApprovalIds.length > _maxPromptedApprovalIds) {
      _promptedApprovalIds.remove(_promptedApprovalIds.first);
    }
  }

  void _maybeShowActionToast() {
    if (!mounted) return;
    final seq = widget.controller.toastSequence;
    final msg = widget.controller.actionMessage;
    if (msg == null || seq == _lastShownToastSeq) return;
    _lastShownToastSeq = seq;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final palette = CyberPalette.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: widget.controller.actionIsError
            ? palette.accent
            : palette.surfaceElevated,
      ),
    );
  }

  void _maybePresentHitlDialog() {
    if (!mounted || _hitlModalOpen) return;
    final pending = widget.controller.pendingApprovals;
    if (pending.isEmpty) return;

    final nowSec = (widget.clock ?? DateTime.now)().millisecondsSinceEpoch ~/ 1000;
    PendingApproval? next;
    for (final item in pending) {
      if (!_promptedApprovalIds.contains(item.approvalId) &&
          item.deadline > nowSec) {
        next = item;
        break;
      }
    }
    if (next == null) return;

    _hitlModalOpen = true;
    _rememberPrompted(next.approvalId);
    final approval = next;

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) {
        _hitlModalOpen = false;
        return;
      }
      try {
        final approved = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => HitlApprovalDialog(
            approval: approval,
            clock: widget.clock,
          ),
        );
        // Only send explicit user decisions; null means timeout auto-dismiss.
        if (mounted && approved != null) {
          await widget.controller.resolveApproval(
            approval.approvalId,
            approved: approved,
          );
        }
      } finally {
        _hitlModalOpen = false;
        if (mounted) {
          _maybePresentHitlDialog();
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final palette = CyberPalette.of(context);

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.digit1, control: true): () =>
            setState(() => _selectedIndex = 0),
        const SingleActivator(LogicalKeyboardKey.digit2, control: true): () =>
            setState(() => _selectedIndex = 1),
        const SingleActivator(LogicalKeyboardKey.digit3, control: true): () =>
            setState(() => _selectedIndex = 2),
        const SingleActivator(LogicalKeyboardKey.digit4, control: true): () =>
            setState(() => _selectedIndex = 3),
        const SingleActivator(LogicalKeyboardKey.digit5, control: true): () =>
            setState(() => _selectedIndex = 4),
        const SingleActivator(LogicalKeyboardKey.digit6, control: true): () =>
            setState(() => _selectedIndex = 5),
        const SingleActivator(LogicalKeyboardKey.keyP, control: true): () {
          if (controller.connected &&
              controller.daemon.isRunning &&
              !controller.busyAction) {
            unawaited(controller.togglePause());
          }
        },
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): () =>
            unawaited(controller.refreshAll()),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: Stack(
            children: <Widget>[
              Positioned.fill(
                child: IgnorePointer(
                  child: DesktopAmbientBackdrop(
                    palette: palette,
                    mode: controller.backdropMode,
                  ),
                ),
              ),
              Row(
                children: <Widget>[
                  ListenableBuilder(
                    listenable: Listenable.merge(<Listenable>[
                      controller.connectionRevision,
                      controller.securityRevision,
                      controller.updateRevision,
                      controller.streamRevision,
                    ]),
                    builder: (context, _) => RepaintBoundary(
                      child: _NavRailPanel(
                        selectedIndex: _selectedIndex,
                        pendingHitlCount: controller.pendingApprovals.length,
                        hasUpdateBadge:
                            (controller.updateStatus?.updateAvailable ??
                                    false) ||
                                controller.showRollbackBanner,
                        connected: controller.connected,
                        versionLabel: controller.daemon.agentVersion ??
                            controller.updateStatus?.agentVersion ??
                            'Host UI',
                        nativeStatus: controller.daemon.native,
                        onSelect: (index) =>
                            setState(() => _selectedIndex = index),
                      ),
                    ),
                  ),
                  VerticalDivider(
                    width: 1,
                    thickness: 1,
                    color: palette.dividerColor,
                  ),
                  Expanded(
                    child: Column(
                      children: <Widget>[
                        ListenableBuilder(
                          listenable: Listenable.merge(<Listenable>[
                            controller.connectionRevision,
                            controller.securityRevision,
                            controller.themeRevision,
                          ]),
                          builder: (context, _) => RepaintBoundary(
                            child: _TopControlBar(
                              controller: controller,
                              screenTitle: _screenTitles[_selectedIndex],
                            ),
                          ),
                        ),
                        ListenableBuilder(
                          listenable: controller.connectionRevision,
                          builder: (context, _) {
                            final err = controller.connectionError;
                            if (err == null) return const SizedBox.shrink();
                            return _ConnectionErrorStrip(
                              message: err,
                              onRetry: () => unawaited(controller.refreshAll()),
                            );
                          },
                        ),
                        Expanded(
                          child: IndexedStack(
                            index: _selectedIndex,
                            children: _screens,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavRailPanel extends StatelessWidget {
  const _NavRailPanel({
    required this.selectedIndex,
    required this.pendingHitlCount,
    required this.hasUpdateBadge,
    required this.connected,
    required this.versionLabel,
    required this.nativeStatus,
    required this.onSelect,
  });

  final int selectedIndex;
  final int pendingHitlCount;
  final bool hasUpdateBadge;
  final bool connected;
  final String versionLabel;
  final NativeStatus? nativeStatus;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final isDegraded = nativeStatus != null && !nativeStatus!.available;
    final pillColor = !connected
        ? palette.textTertiary
        : (isDegraded ? palette.accent : palette.success);
    final pillText = !connected
        ? 'OFFLINE'
        : (nativeStatus != null ? nativeStatus!.shortPillLabel : 'CONNECTED');

    return Container(
      width: 190,
      color: palette.surface.withValues(alpha: palette.isDaylight ? 0.82 : 0.72),
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
            child: Row(
              children: <Widget>[
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: <Color>[palette.primary, palette.secondary],
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    Icons.hub_outlined,
                    size: 18,
                    color: palette.onPrimary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'AI NetHost',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      Text(
                        connected ? 'API Connected' : 'API Offline',
                        style: TextStyle(
                          fontSize: 11,
                          color: connected ? palette.success : palette.accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: palette.dividerColor),
          const SizedBox(height: 10),
          _NavItem(
            key: const Key('nav_telemetry'),
            icon: Icons.speed,
            label: 'Telemetry',
            selected: selectedIndex == 0,
            onTap: () => onSelect(0),
          ),
          _NavItem(
            key: const Key('nav_stream'),
            icon: Icons.monitor,
            label: 'Stream & Displays',
            showDot: isDegraded,
            badgeColor: palette.accent,
            selected: selectedIndex == 1,
            onTap: () => onSelect(1),
          ),
          _NavItem(
            key: const Key('nav_pairing'),
            icon: Icons.qr_code_2,
            label: 'QR Pairing',
            selected: selectedIndex == 2,
            onTap: () => onSelect(2),
          ),
          _NavItem(
            key: const Key('nav_security'),
            icon: Icons.shield_outlined,
            label: 'Security',
            badgeCount: pendingHitlCount,
            badgeColor: palette.accent,
            selected: selectedIndex == 3,
            onTap: () => onSelect(3),
          ),
          _NavItem(
            key: const Key('nav_updates'),
            icon: Icons.system_update_alt,
            label: 'Updates',
            showDot: hasUpdateBadge,
            badgeColor: palette.warning,
            selected: selectedIndex == 4,
            onTap: () => onSelect(4),
          ),
          _NavItem(
            key: const Key('nav_settings'),
            icon: Icons.tune,
            label: 'Settings',
            selected: selectedIndex == 5,
            onTap: () => onSelect(5),
          ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                StatusPill(
                  key: const Key('nav_footer_pill'),
                  label: pillText,
                  color: pillColor,
                  icon: isDegraded
                      ? Icons.warning_amber_rounded
                      : (connected ? Icons.memory : Icons.cloud_off),
                ),
                const SizedBox(height: 6),
                Text(
                  versionLabel.startsWith('v')
                      ? versionLabel
                      : (versionLabel == 'Host UI'
                          ? versionLabel
                          : 'v$versionLabel'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: palette.textTertiary,
                        fontSize: 11,
                        fontFamily: 'Consolas',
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

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badgeCount = 0,
    this.showDot = false,
    this.badgeColor,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int badgeCount;
  final bool showDot;
  final Color? badgeColor;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final fg = selected ? palette.primary : palette.textSecondary;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Material(
        color: selected
            ? palette.primary.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              gradient: selected
                  ? LinearGradient(
                      colors: <Color>[
                        palette.primary.withValues(alpha: 0.22),
                        palette.secondary.withValues(alpha: 0.12),
                      ],
                    )
                  : null,
              border: Border.all(
                color: selected
                    ? palette.primary.withValues(alpha: 0.55)
                    : Colors.transparent,
              ),
            ),
            child: Row(
              children: <Widget>[
                Icon(icon, size: 18, color: fg),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color:
                          selected ? palette.textPrimary : palette.textSecondary,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (badgeCount > 0)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: badgeColor ?? palette.accent,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '$badgeCount',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: CyberPalette.contrastInkFor(
                          badgeColor ?? palette.accent,
                        ),
                      ),
                    ),
                  )
                else if (showDot)
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: badgeColor ?? palette.warning,
                      shape: BoxShape.circle,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TopControlBar extends StatelessWidget {
  const _TopControlBar({
    required this.controller,
    required this.screenTitle,
  });

  final HostController controller;
  final String screenTitle;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final d = controller.daemon;

    return Container(
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(
        color:
            palette.surface.withValues(alpha: palette.isDaylight ? 0.78 : 0.65),
        border: Border(bottom: BorderSide(color: palette.dividerColor)),
      ),
      child: Row(
        children: <Widget>[
          Flexible(
            child: Text(
              screenTitle,
              style: Theme.of(context).textTheme.titleMedium,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const Spacer(),
          StatusPill(
            label: d.securityProfile.label.toUpperCase(),
            color: palette.primary,
            icon: Icons.security,
          ),
          const SizedBox(width: 8),
          Tooltip(
            message: 'Quick View-Only Mode',
            child: IconButton(
              key: const Key('topbar_view_only_toggle'),
              onPressed: (controller.connected &&
                      d.isRunning &&
                      !controller.busyAction)
                  ? () => controller.sendAction('toggle_view_only')
                  : null,
              icon: Icon(
                d.viewOnlyMode ? Icons.visibility : Icons.mouse,
                size: 18,
                color: d.viewOnlyMode ? palette.warning : palette.textSecondary,
              ),
            ),
          ),
          Tooltip(
            message: 'Cycle Polarity (${controller.themeMode.shortLabel})',
            child: IconButton(
              key: const Key('topbar_theme_cycle'),
              onPressed: controller.cycleThemeMode,
              icon: Icon(
                controller.themeMode == AppThemeMode.daylight
                    ? Icons.wb_sunny_rounded
                    : (controller.themeMode == AppThemeMode.amoled
                        ? Icons.contrast_rounded
                        : Icons.nightlight_round),
                size: 19,
                color: controller.themeMode == AppThemeMode.daylight
                    ? const Color(0xFFF59E0B)
                    : palette.primary,
              ),
            ),
          ),
          PopupMenuButton<CyberAccentPreset>(
            key: const Key('topbar_accent_switcher'),
            tooltip: 'Quick Accent Palette',
            onSelected: controller.setAccentPreset,
            icon: Icon(Icons.palette_rounded, size: 19, color: palette.primary),
            itemBuilder: (_) => <PopupMenuEntry<CyberAccentPreset>>[
              for (final preset in CyberAccentPreset.values)
                PopupMenuItem<CyberAccentPreset>(
                  value: preset,
                  child: Row(
                    children: <Widget>[
                      Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: preset.resolvedPrimary(controller.themeMode),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(preset.label),
                    ],
                  ),
                ),
            ],
          ),
          IconButton(
            tooltip: 'Refresh from daemon API (Ctrl+R)',
            onPressed: () => unawaited(controller.refreshAll()),
            icon: Icon(Icons.refresh, size: 19, color: palette.textSecondary),
          ),
        ],
      ),
    );
  }
}

class _ConnectionErrorStrip extends StatelessWidget {
  const _ConnectionErrorStrip({
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      color: palette.accent.withValues(alpha: 0.16),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: 16, color: palette.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: message,
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: palette.textPrimary,
                    ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          TextButton(
            onPressed: onRetry,
            child: const Text('Retry'),
          ),
        ],
      ),
    );
  }
}
