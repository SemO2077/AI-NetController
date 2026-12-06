import 'package:flutter/material.dart';

import '../theme/cyber_glass_theme.dart';

/// Lightweight Cyber-Glass surface card.
///
/// Deliberately avoids `BackdropFilter` so live telemetry gauges and countdowns
/// never trigger expensive blur repaints on Windows desktop.
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.highlighted = false,
    this.borderColor,
    this.borderRadius = 14,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool highlighted;
  final Color? borderColor;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final effectiveBorder = borderColor ??
        (highlighted ? palette.glassBorderActive : palette.glassBorderIdle);

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: palette.cardGradient(highlighted: highlighted),
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(
          color: effectiveBorder,
          width: highlighted ? 1.4 : 1.0,
        ),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.isDaylight
                ? palette.primary.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.30),
            blurRadius: 14,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

/// Compact pill badge for online/offline, verification, and security states.
class StatusPill extends StatelessWidget {
  const StatusPill({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.48)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
