import 'dart:ui';

import 'package:flutter/material.dart';

import '../../theme/fluid_theme.dart';

/// Reusable Apple/Neon Liquid Glass surface with conditional backdrop blur,
/// multi-stop bevel tint, prismatic rim painter, and top specular reflection.
class LiquidGlassSurface extends StatelessWidget {
  final Widget child;
  final double? borderRadius;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final bool isSelected;
  final bool enableBlur;
  final bool showSpecularStrip;
  final Color? glowColor;

  const LiquidGlassSurface({
    super.key,
    required this.child,
    this.borderRadius,
    this.padding,
    this.margin,
    this.isSelected = false,
    this.enableBlur = true,
    this.showSpecularStrip = true,
    this.glowColor,
  });

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final radius = borderRadius ?? palette.cardRadius;
    final sigma = enableBlur ? palette.effectiveBlurSigma : 0.0;
    final rrect = BorderRadius.circular(radius);

    Widget content = CustomPaint(
      foregroundPainter: _LiquidRimPainter(
        radius: radius,
        colors: palette.rimGradientColors(isSelected: isSelected),
        strokeWidth: isSelected ? 1.45 : 1.05,
      ),
      child: Container(
        padding: padding,
        decoration: BoxDecoration(
          borderRadius: rrect,
          gradient: palette.cardBevelGradient(isSelected: isSelected),
        ),
        child: showSpecularStrip
            ? Stack(
                children: [
                  Positioned(
                    top: 0,
                    left: 10,
                    right: 10,
                    child: IgnorePointer(
                      child: FluidSpecularBar(
                        isSelected: isSelected,
                        height: 1.25,
                        margin: EdgeInsets.zero,
                      ),
                    ),
                  ),
                  child,
                ],
              )
            : child,
      ),
    );

    if (sigma > 0.5) {
      content = ClipRRect(
        borderRadius: rrect,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: content,
        ),
      );
    } else {
      content = ClipRRect(borderRadius: rrect, child: content);
    }

    return Container(
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: rrect,
        boxShadow: palette.elevationShadows(
          isSelected: isSelected,
          glowColor: glowColor,
        ),
      ),
      child: content,
    );
  }
}

class _LiquidRimPainter extends CustomPainter {
  final double radius;
  final List<Color> colors;
  final double strokeWidth;

  const _LiquidRimPainter({
    required this.radius,
    required this.colors,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || colors.isEmpty) return;
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(
      rect.deflate(strokeWidth * 0.5),
      Radius.circular(radius),
    );
    final shader = colors.length >= 2
        ? LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: colors,
          ).createShader(rect)
        : null;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    if (shader != null) {
      paint.shader = shader;
    } else {
      paint.color = colors.first;
    }
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(_LiquidRimPainter oldDelegate) {
    if (oldDelegate.radius != radius || oldDelegate.strokeWidth != strokeWidth) {
      return true;
    }
    if (oldDelegate.colors.length != colors.length) return true;
    for (int i = 0; i < colors.length; i++) {
      if (oldDelegate.colors[i] != colors[i]) return true;
    }
    return false;
  }
}
