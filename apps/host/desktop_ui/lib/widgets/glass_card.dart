import 'package:flutter/material.dart';

import '../theme/cyber_glass_theme.dart';

/// Lightweight Cyber-Glass surface card with prismatic rim painter and
/// top specular highlight strip while staying BackdropFilter-free on desktop.
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.highlighted = false,
    this.borderColor,
    this.borderRadius,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool highlighted;
  final Color? borderColor;
  final double? borderRadius;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final effectiveRadius = borderRadius ?? palette.cardRadius;
    final rimColors = borderColor != null
        ? <Color>[borderColor!, borderColor!]
        : palette.rimGradientColors(highlighted: highlighted);

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: palette.cardGradient(highlighted: highlighted),
        borderRadius: BorderRadius.circular(effectiveRadius),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.isDaylight
                ? palette.primary.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.34),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
          if (highlighted || palette.rimStyle == DesktopRimStyle.chromatic)
            BoxShadow(
              color: palette.primary.withValues(
                alpha: highlighted ? 0.14 : 0.06,
              ),
              blurRadius: 18,
              spreadRadius: -4,
            ),
        ],
      ),
      child: CustomPaint(
        foregroundPainter: DesktopRimPainter(
          radius: effectiveRadius,
          colors: rimColors,
          strokeWidth: highlighted ? 1.35 : 1.0,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(effectiveRadius),
          child: Stack(
            children: <Widget>[
              Positioned(
                top: 0,
                left: 14,
                right: 14,
                child: IgnorePointer(
                  child: Container(
                    height: 1.15,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      gradient: LinearGradient(
                        colors: <Color>[
                          Colors.white.withValues(
                            alpha: palette.isDaylight ? 0.88 : 0.28,
                          ),
                          palette.primary.withValues(
                            alpha: highlighted ? 0.60 : 0.28,
                          ),
                          palette.secondary.withValues(
                            alpha: highlighted ? 0.45 : 0.14,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Padding(padding: padding, child: child),
            ],
          ),
        ),
      ),
    );
  }
}

/// Specular gradient rim painter for [GlassCard].
///
/// Exposed publicly as [DesktopRimPainter] so unit tests can assert
/// [shouldRepaint] reacts to color value changes, not just list length.
class DesktopRimPainter extends CustomPainter {
  const DesktopRimPainter({
    required this.radius,
    required this.colors,
    required this.strokeWidth,
  });

  final double radius;
  final List<Color> colors;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || colors.isEmpty) return;
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(
      rect.deflate(strokeWidth * 0.5),
      Radius.circular(radius),
    );
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    if (colors.length >= 2) {
      paint.shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: colors,
      ).createShader(rect);
    } else {
      paint.color = colors.first;
    }
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(DesktopRimPainter oldDelegate) {
    if (oldDelegate.radius != radius ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.colors.length != colors.length) {
      return true;
    }
    for (var i = 0; i < colors.length; i++) {
      if (oldDelegate.colors[i] != colors[i]) {
        return true;
      }
    }
    return false;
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
