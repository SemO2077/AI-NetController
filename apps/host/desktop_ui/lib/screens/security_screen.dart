import 'package:flutter/material.dart';

import '../controller/host_controller.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';

/// Security profile selector, granular Zero-Trust toggles, inline pending
/// HITL approvals queue, and banned devices management.
class SecurityScreen extends StatelessWidget {
  const SecurityScreen({super.key, required this.controller});

  final HostController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller.securityRevision,
        controller.connectionRevision,
      ]),
      builder: (context, _) {
        final palette = CyberPalette.of(context);
        final d = controller.daemon;
        final online = controller.connected && d.isRunning;
        final controlsEnabled = online && !controller.busyAction;
        final pending = controller.pendingApprovals;

        return ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            if (pending.isNotEmpty) ...<Widget>[
              GlassCard(
                borderColor: palette.accent,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Icon(Icons.shield_outlined,
                            color: palette.accent, size: 18),
                        const SizedBox(width: 8),
                        Text(
                          'Pending HITL Approvals (${pending.length})',
                          style:
                              Theme.of(context).textTheme.titleMedium?.copyWith(
                                    color: palette.accent,
                                  ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    for (final req in pending)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: palette.terminalBackground,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: palette.accent.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Wrap(
                            spacing: 12,
                            runSpacing: 10,
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: <Widget>[
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 520),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Text(
                                      req.command,
                                      style: TextStyle(
                                        fontFamily: 'Consolas',
                                        fontSize: 13,
                                        color: palette.terminalText,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      req.reason,
                                      style:
                                          Theme.of(context).textTheme.bodySmall,
                                    ),
                                  ],
                                ),
                              ),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: <Widget>[
                                  OutlinedButton(
                                    onPressed: online
                                        ? () => controller.resolveApproval(
                                              req.approvalId,
                                              approved: false,
                                            )
                                        : null,
                                    child: const Text('Deny'),
                                  ),
                                  FilledButton(
                                    onPressed: online
                                        ? () => controller.resolveApproval(
                                              req.approvalId,
                                              approved: true,
                                            )
                                        : null,
                                    child: const Text('Approve'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
            GlassCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Security Profile',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'One-click posture presets. HMAC authentication and AEAD encryption remain enforced across all profiles.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 14),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final wide = constraints.maxWidth >= 620;
                      final cards = <Widget>[
                        _ProfileOption(
                          key: const Key('profile_zero_trust'),
                          title: 'Zero Trust',
                          subtitle: 'HITL + Auto-Ban + Geofence, Clipboard locked',
                          icon: Icons.verified_user,
                          color: palette.accent,
                          selected:
                              d.securityProfile == SecurityProfile.zeroTrust,
                          enabled: controlsEnabled,
                          onTap: () => controller
                              .applySecurityProfile(SecurityProfile.zeroTrust),
                        ),
                        _ProfileOption(
                          key: const Key('profile_balanced'),
                          title: 'Balanced',
                          subtitle: 'HITL + Auto-Ban + Clipboard sync enabled',
                          icon: Icons.security,
                          color: palette.primary,
                          selected:
                              d.securityProfile == SecurityProfile.balanced,
                          enabled: controlsEnabled,
                          onTap: () => controller
                              .applySecurityProfile(SecurityProfile.balanced),
                        ),
                        _ProfileOption(
                          key: const Key('profile_view_only'),
                          title: 'View Only',
                          subtitle:
                              'Blocks remote mouse/keyboard & clipboard write',
                          icon: Icons.visibility,
                          color: palette.warning,
                          selected:
                              d.securityProfile == SecurityProfile.viewOnly,
                          enabled: controlsEnabled,
                          onTap: () => controller
                              .applySecurityProfile(SecurityProfile.viewOnly),
                        ),
                      ];

                      if (wide) {
                        return Row(
                          children: <Widget>[
                            Expanded(child: cards[0]),
                            const SizedBox(width: 12),
                            Expanded(child: cards[1]),
                            const SizedBox(width: 12),
                            Expanded(child: cards[2]),
                          ],
                        );
                      }
                      return Column(
                        children: <Widget>[
                          cards[0],
                          const SizedBox(height: 10),
                          cards[1],
                          const SizedBox(height: 10),
                          cards[2],
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            GlassCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Shield Controls',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  _ShieldToggle(
                    switchKey: const Key('toggle_hitl'),
                    title: 'Human-in-the-Loop (HITL) Approval',
                    subtitle:
                        'Require local confirmation for risky shell commands',
                    value: d.requireHitlApproval,
                    enabled: controlsEnabled,
                    onChanged: (_) => controller.sendAction('toggle_hitl'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_view_only'),
                    title: 'View-Only Mode',
                    subtitle:
                        'Disable remote mouse, keyboard, and touch injection',
                    value: d.viewOnlyMode,
                    enabled: controlsEnabled,
                    onChanged: (_) => controller.sendAction('toggle_view_only'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_clipboard_sync'),
                    title: 'Clipboard Relay',
                    subtitle:
                        'Allow encrypted clipboard sync with paired clients',
                    value: d.clipboardSyncAllowed,
                    enabled: controlsEnabled,
                    onChanged: (_) =>
                        controller.sendAction('toggle_clipboard_sync'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_auto_ban'),
                    title: 'Auto-Ban Intrusion Shield',
                    subtitle: 'Automatically blacklist repeated auth failures',
                    value: d.autoBanIntrusion,
                    enabled: controlsEnabled,
                    onChanged: (_) => controller.sendAction('toggle_auto_ban'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_subnet_geofence'),
                    title: 'RFC1918 Subnet Geofence',
                    subtitle: 'Accept connections from private LAN subnets only',
                    value: d.subnetGeofenceOnly,
                    enabled: controlsEnabled,
                    onChanged: (_) =>
                        controller.sendAction('toggle_subnet_geofence'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_auto_lock'),
                    title: 'Auto-Lock Workstation on Disconnect',
                    subtitle:
                        'Lock Windows session when active controller drops',
                    value: d.autoLockOnDisconnect,
                    enabled: controlsEnabled,
                    onChanged: (_) => controller.sendAction('toggle_auto_lock'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_file_transfer'),
                    title: 'Chunked File Transfer',
                    subtitle:
                        'Allow sandboxed SHA-256 verified file transfers',
                    value: d.fileTransferEnabled,
                    enabled: controlsEnabled,
                    onChanged: (_) =>
                        controller.sendAction('toggle_file_transfer'),
                  ),
                  _ShieldToggle(
                    switchKey: const Key('toggle_audio_control'),
                    title: 'Remote Audio & Media Control',
                    subtitle: 'Permit remote volume and media key commands',
                    value: d.audioControlEnabled,
                    enabled: controlsEnabled,
                    onChanged: (_) =>
                        controller.sendAction('toggle_audio_control'),
                    showDivider: false,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _BannedDevicesCard(
              devices: d.blacklistedDevices,
              enabled: controlsEnabled,
              onUnban: controller.unbanDevice,
              onClearAll: controller.clearBlacklist,
            ),
          ],
        );
      },
    );
  }
}

class _BannedDevicesCard extends StatelessWidget {
  const _BannedDevicesCard({
    required this.devices,
    required this.enabled,
    required this.onUnban,
    required this.onClearAll,
  });

  final List<BlacklistedDevice> devices;
  final bool enabled;
  final ValueChanged<BlacklistedDevice> onUnban;
  final VoidCallback onClearAll;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return GlassCard(
      key: const Key('banned_devices_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.gpp_bad_outlined, size: 18, color: palette.accent),
                  const SizedBox(width: 8),
                  Text(
                    'Banned Devices (${devices.length})',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ],
              ),
              if (devices.isNotEmpty)
                OutlinedButton.icon(
                  key: const Key('clear_blacklist_button'),
                  onPressed: enabled ? onClearAll : null,
                  icon: const Icon(Icons.delete_sweep, size: 16),
                  label: const Text('Clear All'),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (devices.isEmpty)
            Text(
              'No blacklisted IPs or devices. Repeated auth failures or manual bans appear here.',
              style: Theme.of(context).textTheme.bodySmall,
            )
          else
            for (final ban in devices)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: palette.terminalBackground,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: palette.accent.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            ban.device.isNotEmpty ? ban.device : ban.ip,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          Text(
                            <String>[
                              if (ban.ip.isNotEmpty) ban.ip,
                              if (ban.reason.isNotEmpty) ban.reason,
                            ].join('  •  '),
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                      OutlinedButton.icon(
                        key: Key('unban_${ban.id}'),
                        onPressed: enabled ? () => onUnban(ban) : null,
                        icon: const Icon(Icons.restore, size: 15),
                        label: const Text('Unban'),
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

class _ProfileOption extends StatelessWidget {
  const _ProfileOption({
    super.key,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.color,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: selected
              ? color.withValues(alpha: 0.14)
              : palette.terminalBackground,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? color : palette.dividerColor,
            width: selected ? 1.6 : 1.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(icon,
                    size: 18, color: selected ? color : palette.textSecondary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: selected ? color : palette.textPrimary,
                        ),
                  ),
                ),
                if (selected) Icon(Icons.check_circle, size: 16, color: color),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _ShieldToggle extends StatelessWidget {
  const _ShieldToggle({
    required this.switchKey,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.showDivider = true,
  });

  final Key switchKey;
  final String title;
  final String subtitle;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: <Widget>[
        SwitchListTile(
          key: switchKey,
          contentPadding: EdgeInsets.zero,
          title: Text(title, style: Theme.of(context).textTheme.titleSmall),
          subtitle: Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
          value: value,
          onChanged: enabled ? onChanged : null,
        ),
        if (showDivider) const Divider(height: 1),
      ],
    );
  }
}
