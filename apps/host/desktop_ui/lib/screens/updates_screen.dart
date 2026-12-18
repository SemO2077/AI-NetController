import 'package:flutter/material.dart';

import '../controller/host_controller.dart';
import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';

/// Host Agent update manager: displays current vs. latest versions, Ed25519
/// signature verification status, rollback warning banner, exit-42 confirmation
/// guard, and apply progress.
class UpdatesScreen extends StatelessWidget {
  const UpdatesScreen({super.key, required this.controller});

  final HostController controller;

  Future<void> _confirmAndApply(BuildContext context, String latestTag) async {
    final palette = CyberPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: palette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: palette.warning, width: 1.5),
        ),
        title: Row(
          children: <Widget>[
            Icon(Icons.system_update_alt, color: palette.warning),
            const SizedBox(width: 8),
            const Expanded(child: Text('Confirm Host Agent Update')),
          ],
        ),
        content: Text(
          'Applying $latestTag restarts the Host Daemon (exit code 42). '
          'If launched standalone without the AI NetController launcher shim, '
          'you will need to restart ainet_host.exe manually after staging finishes.\n\n'
          'Active remote viewer sessions will temporarily disconnect.',
        ),
        actions: <Widget>[
          OutlinedButton(
            key: const Key('update_confirm_cancel'),
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('update_confirm_apply'),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Apply Update'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await controller.applyHostUpdate();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller.updateRevision,
        controller.connectionRevision,
      ]),
      builder: (context, _) {
        final palette = CyberPalette.of(context);
        final status = controller.updateStatus;
        final daemon = controller.daemon;
        final online = controller.connected && daemon.isRunning;
        final updateState = controller.effectiveUpdateState;
        final lastResult = controller.lastUpdateResult;

        final currentVersion = status?.agentVersion ??
            daemon.agentVersion ??
            (daemon.isRunning ? 'connected (unreported)' : 'offline');
        final latestTag = (status?.latestTag.isNotEmpty ?? false)
            ? status!.latestTag
            : 'Checking...';
        final verification = status?.verification ?? const UpdateVerification();
        final isInFlight =
            controller.applyingUpdate || (updateState?.inFlight ?? false);
        final signatureBlocked = verification.isInvalid || verification.isMissing;
        final canApply = online &&
            !isInFlight &&
            !signatureBlocked &&
            (status?.agentReachable ?? daemon.isRunning);

        return ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            if (controller.showRollbackBanner) ...<Widget>[
              _RollbackBanner(
                state: updateState!,
                onDismiss: controller.dismissRollbackBanner,
              ),
              const SizedBox(height: 16),
            ],
            GlassCard(
              highlighted: status?.updateAvailable ?? false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            'Host Agent Updates',
                            style: Theme.of(context).textTheme.headlineSmall,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Verified staged updates with Ed25519 manifest signature & automatic rollback guard.',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                      _VerificationBadge(verification: verification),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Wrap(
                    spacing: 28,
                    runSpacing: 12,
                    children: <Widget>[
                      _VersionMetric(
                        key: const Key('update_current_version'),
                        label: 'CURRENT VERSION',
                        value: currentVersion,
                        accent: palette.textPrimary,
                      ),
                      _VersionMetric(
                        key: const Key('update_latest_version'),
                        label: 'LATEST RELEASE',
                        value: latestTag,
                        accent: (status?.updateAvailable ?? false)
                            ? palette.primary
                            : palette.success,
                      ),
                      _VersionMetric(
                        label: 'STATUS',
                        value: _friendlyStatus(status, updateState),
                        accent: palette.sky,
                      ),
                      if (status?.channel != null)
                        _VersionMetric(
                          label: 'CHANNEL',
                          value: status!.channel!.toUpperCase(),
                          accent: palette.textSecondary,
                        ),
                    ],
                  ),
                  if (status?.sha256 != null) ...<Widget>[
                    const SizedBox(height: 14),
                    Text(
                      'ARTIFACT SHA-256',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      status!.sha256!,
                      style: TextStyle(
                        fontFamily: 'Consolas',
                        fontSize: 12,
                        color: palette.textSecondary,
                      ),
                    ),
                  ],
                  if (verification.reason != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      'Verification note: ${verification.reason}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: signatureBlocked
                                ? palette.accent
                                : palette.textSecondary,
                          ),
                    ),
                  ] else if (verification.isMissing) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      'Apply is blocked because the release manifest is missing an Ed25519 signature.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: palette.accent,
                          ),
                    ),
                  ],
                  if (isInFlight) ...<Widget>[
                    const SizedBox(height: 16),
                    _UpdateProgressPanel(
                      key: const Key('update_progress_panel'),
                      state: updateState,
                    ),
                  ],
                  const SizedBox(height: 18),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: <Widget>[
                      OutlinedButton.icon(
                        key: const Key('update_check_button'),
                        onPressed: (!online || controller.checkingUpdates)
                            ? null
                            : controller.checkForUpdates,
                        icon: const Icon(Icons.sync, size: 16),
                        label: Text(
                          controller.checkingUpdates
                              ? 'Checking...'
                              : 'Check for Updates',
                        ),
                      ),
                      FilledButton.icon(
                        key: const Key('update_apply_button'),
                        onPressed: canApply
                            ? () => _confirmAndApply(context, latestTag)
                            : null,
                        icon: const Icon(Icons.system_update_alt, size: 16),
                        label: Text(
                          isInFlight
                              ? 'Applying Update...'
                              : ((status?.updateAvailable ?? false)
                                  ? 'Apply $latestTag'
                                  : 'Apply / Verify Latest'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if ((status?.changelog.isNotEmpty ?? false) ||
                (lastResult != null && lastResult.logs.isNotEmpty) ||
                (lastResult?.error != null)) ...<Widget>[
              const SizedBox(height: 16),
              GlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (status?.changelog.isNotEmpty ?? false) ...<Widget>[
                      Text(
                        'Release Notes',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        status!.changelog,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                    if (lastResult != null &&
                        (lastResult.logs.isNotEmpty ||
                            lastResult.error != null)) ...<Widget>[
                      if (status?.changelog.isNotEmpty ?? false)
                        const Divider(height: 24),
                      Text(
                        'Update Execution Output',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      if (lastResult.error != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            lastResult.error!,
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(
                                  color: palette.accent,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: palette.terminalBackground,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: palette.dividerColor),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            for (final line in lastResult.logs)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: Text(
                                  line,
                                  style: TextStyle(
                                    fontFamily: 'Consolas',
                                    fontSize: 12,
                                    color: palette.terminalText,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  String _friendlyStatus(UpdateStatus? status, AgentUpdateState? state) {
    if (state != null && state.state != 'IDLE' && state.state.isNotEmpty) {
      return state.state;
    }
    switch (status?.componentStatus) {
      case 'available':
        return 'UPDATE AVAILABLE';
      case 'up_to_date':
        return 'UP TO DATE';
      case 'offline':
        return 'AGENT OFFLINE';
      default:
        return 'UNKNOWN';
    }
  }
}

class _RollbackBanner extends StatelessWidget {
  const _RollbackBanner({
    required this.state,
    required this.onDismiss,
  });

  final AgentUpdateState state;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final prev =
        state.previousVersion ?? state.currentVersion ?? 'previous build';
    final failed = state.pendingVersion ?? 'staged release';

    return GlassCard(
      key: const Key('update_rollback_banner'),
      borderColor: palette.warning,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.restore, color: palette.warning, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'Automatic Rollback Completed',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: palette.warning,
                      ),
                ),
                const SizedBox(height: 4),
                Text(
                  state.message ??
                      'Staged update ($failed) failed health verification and rolled back cleanly to $prev.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                if (state.bootAttempts != null) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    'Failed boot attempts: ${state.bootAttempts}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            tooltip: 'Dismiss rollback notice',
            onPressed: onDismiss,
            icon: Icon(Icons.close, size: 18, color: palette.textSecondary),
          ),
        ],
      ),
    );
  }
}

class _VerificationBadge extends StatelessWidget {
  const _VerificationBadge({required this.verification});

  final UpdateVerification verification;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    if (verification.isValid) {
      return StatusPill(
        key: const Key('update_verify_badge'),
        label: 'ED25519 VERIFIED',
        color: palette.success,
        icon: Icons.verified,
      );
    }
    if (verification.isInvalid) {
      return StatusPill(
        key: const Key('update_verify_badge'),
        label: 'SIGNATURE INVALID',
        color: palette.accent,
        icon: Icons.gpp_bad,
      );
    }
    if (verification.isMissing) {
      return StatusPill(
        key: const Key('update_verify_badge'),
        label: 'SIGNATURE MISSING',
        color: palette.accent,
        icon: Icons.gpp_maybe,
      );
    }
    return StatusPill(
      key: const Key('update_verify_badge'),
      label: 'VERIFY: ${verification.ed25519Status.toUpperCase()}',
      color: palette.warning,
      icon: Icons.help_outline,
    );
  }
}

class _VersionMetric extends StatelessWidget {
  const _VersionMetric({
    super.key,
    required this.label,
    required this.value,
    required this.accent,
  });

  final String label;
  final String value;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(label, style: Theme.of(context).textTheme.labelSmall),
        const SizedBox(height: 4),
        Text(
          value,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: accent,
          ),
        ),
      ],
    );
  }
}

class _UpdateProgressPanel extends StatelessWidget {
  const _UpdateProgressPanel({super.key, required this.state});

  final AgentUpdateState? state;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final stage = state?.state ?? 'APPLYING';
    final progress = state?.progress;
    final pctLabel = progress != null ? ' ${(progress * 100).round()}%' : '';

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.terminalBackground,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.glassBorderActive),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                'STAGE: $stage$pctLabel',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: palette.primary,
                    ),
              ),
              if (state?.pendingVersion != null) ...<Widget>[
                const Spacer(),
                Text(
                  'Target ${state!.pendingVersion}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              key: const Key('update_progress_bar'),
              value: progress,
              minHeight: 7,
              backgroundColor: palette.dividerColor,
              color: palette.primary,
            ),
          ),
          if (state?.message != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              state!.message!,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }
}
