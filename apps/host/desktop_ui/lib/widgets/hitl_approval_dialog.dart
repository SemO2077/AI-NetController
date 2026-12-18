import 'dart:async';

import 'package:flutter/material.dart';

import '../models/models.dart';
import '../theme/cyber_glass_theme.dart';

/// Neon Coral local Human-in-the-Loop (HITL) confirmation dialog.
///
/// Mirrors the high-contrast confirmation modal in `agent/agent_gui.py`:
/// displays the flagged command, firewall reason, remaining deadline countdown,
/// and explicit Deny / Approve buttons. Auto-dismisses as denied (`false`) if
/// the daemon deadline expires.
class HitlApprovalDialog extends StatefulWidget {
  const HitlApprovalDialog({
    super.key,
    required this.approval,
    this.clock,
  });

  final PendingApproval approval;
  final DateTime Function()? clock;

  @override
  State<HitlApprovalDialog> createState() => _HitlApprovalDialogState();
}

class _HitlApprovalDialogState extends State<HitlApprovalDialog> {
  Timer? _tick;
  late int _remainingSec;

  int _computeRemaining() {
    final nowSec = (widget.clock ?? DateTime.now)().millisecondsSinceEpoch ~/ 1000;
    final diff = widget.approval.deadline - nowSec;
    return diff < 0 ? 0 : diff;
  }

  @override
  void initState() {
    super.initState();
    _remainingSec = _computeRemaining();
    if (_remainingSec <= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          // Return null on timeout so the caller does not dispatch a redundant
          // deny request for an approval that already expired.
          Navigator.of(context).pop(null);
        }
      });
      return;
    }
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final next = _computeRemaining();
      if (next <= 0) {
        _tick?.cancel();
        Navigator.of(context).pop(null);
        return;
      }
      setState(() {
        _remainingSec = next;
      });
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final coral = palette.accent;

    return AlertDialog(
      backgroundColor: palette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: coral, width: 1.8),
      ),
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
      contentPadding: const EdgeInsets.fromLTRB(20, 6, 20, 16),
      actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      title: Row(
        children: <Widget>[
          Icon(Icons.shield_outlined, color: coral, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'HITL Command Approval Required',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            decoration: BoxDecoration(
              color: coral.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: coral.withValues(alpha: 0.6)),
            ),
            child: Text(
              '${_remainingSec}s',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: coral,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'A remote client requested execution of a command gated by the Host AST Firewall.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            Text(
              'COMMAND',
              style: Theme.of(context).textTheme.labelSmall,
            ),
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: palette.terminalBackground,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: coral.withValues(alpha: 0.45)),
              ),
              child: SelectableText(
                widget.approval.command,
                style: TextStyle(
                  fontFamily: 'Consolas',
                  fontSize: 13,
                  color: palette.terminalText,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'REASON',
              style: Theme.of(context).textTheme.labelSmall,
            ),
            const SizedBox(height: 4),
            Text(
              widget.approval.reason,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 10),
            Text(
              'Request ID: ${widget.approval.approvalId}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: palette.textTertiary,
                  ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        OutlinedButton.icon(
          key: const Key('hitl_deny_button'),
          onPressed: () => Navigator.of(context).pop(false),
          style: OutlinedButton.styleFrom(
            foregroundColor: coral,
            side: BorderSide(color: coral.withValues(alpha: 0.7)),
          ),
          icon: const Icon(Icons.block, size: 16),
          label: const Text('Deny'),
        ),
        FilledButton.icon(
          key: const Key('hitl_approve_button'),
          onPressed: () => Navigator.of(context).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: palette.success,
            foregroundColor: CyberPalette.contrastInkFor(palette.success),
          ),
          icon: const Icon(Icons.check_circle_outline, size: 16),
          label: const Text('Approve Once'),
        ),
      ],
    );
  }
}
