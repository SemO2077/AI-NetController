import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/cyber_glass_theme.dart';

/// Multi-engine ambient Cyber-Glass backdrop for the Windows desktop shell,
/// automatically disabling ticker loops under WidgetTests and reduced motion.
class DesktopAmbientBackdrop extends StatefulWidget {
  const DesktopAmbientBackdrop({
    super.key,
    required this.palette,
    required this.mode,
  });

  final CyberPalette palette;
  final DesktopBackdropMode mode;

  @override
  State<DesktopAmbientBackdrop> createState() => _DesktopAmbientBackdropState();
}

class _DesktopAmbientBackdropState extends State<DesktopAmbientBackdrop>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _running = false;

  bool _isTestBinding() =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 22),
      value: 0.35,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(DesktopAmbientBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  void _syncTicker() {
    final disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final shouldRun = widget.mode != DesktopBackdropMode.minimal &&
        !disableAnimations &&
        !_isTestBinding();
    if (shouldRun && !_running) {
      _controller.repeat();
      _running = true;
    } else if (!shouldRun && _running) {
      _controller.stop();
      _running = false;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          return CustomPaint(
            painter: _DesktopBackdropPainter(
              palette: widget.palette,
              mode: widget.mode,
              phase: _controller.value,
            ),
            child: const SizedBox.expand(),
          );
        },
      ),
    );
  }
}

class _DesktopBackdropPainter extends CustomPainter {
  const _DesktopBackdropPainter({
    required this.palette,
    required this.mode,
    required this.phase,
  });

  final CyberPalette palette;
  final DesktopBackdropMode mode;
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;

    canvas.drawRect(
      rect,
      Paint()
        ..shader = (palette.isAmoled
                ? const LinearGradient(
                    colors: <Color>[Color(0xFF000000), Color(0xFF020308)],
                  )
                : palette.backgroundGradient)
            .createShader(rect),
    );

    if (mode == DesktopBackdropMode.minimal) return;

    final t = phase * math.pi * 2.0;
    final alphaFactor = palette.isDaylight ? 0.55 : 1.0;

    switch (mode) {
      case DesktopBackdropMode.caustics:
      case DesktopBackdropMode.aurora:
        final c1 = Offset(
          size.width * (0.22 + 0.08 * math.sin(t)),
          size.height * (0.22 + 0.08 * math.cos(t)),
        );
        final c2 = Offset(
          size.width * (0.78 + 0.08 * math.cos(t)),
          size.height * (0.74 + 0.08 * math.sin(t)),
        );
        _drawOrb(
          canvas,
          c1,
          size.longestSide * 0.36,
          palette.primary.withValues(alpha: 0.16 * alphaFactor),
        );
        _drawOrb(
          canvas,
          c2,
          size.longestSide * 0.34,
          palette.secondary.withValues(alpha: 0.14 * alphaFactor),
        );
        break;
      case DesktopBackdropMode.cyber:
        final horizonY = size.height * 0.45;
        final paint = Paint()
          ..color = palette.primary.withValues(alpha: 0.18 * alphaFactor)
          ..strokeWidth = 1.0;
        final cx = size.width * 0.5;
        for (int i = -6; i <= 6; i++) {
          canvas.drawLine(
            Offset(cx + i * size.width * 0.05, horizonY),
            Offset(cx + i * size.width * 0.22, size.height),
            paint,
          );
        }
        final shift = phase % 1.0;
        for (int r = 0; r < 8; r++) {
          final p = (r + shift) / 8.0;
          final y = horizonY + (size.height - horizonY) * (p * p);
          canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
        }
        break;
      case DesktopBackdropMode.starfield:
        final rng = math.Random(17);
        final cx = size.width * 0.5;
        final cy = size.height * 0.5;
        for (int i = 0; i < 70; i++) {
          final angle = rng.nextDouble() * math.pi * 2.0;
          final dist = (rng.nextDouble() + phase * (0.3 + rng.nextDouble() * 0.6)) %
              1.0;
          final r = dist * size.longestSide * 0.60;
          final pos = Offset(cx + math.cos(angle) * r, cy + math.sin(angle) * r);
          canvas.drawCircle(
            pos,
            0.8 + dist * 1.6,
            Paint()
              ..color = (i % 4 == 0 ? palette.primary : palette.textPrimary)
                  .withValues(alpha: (0.16 + dist * 0.65) * alphaFactor),
          );
        }
        break;
      case DesktopBackdropMode.waves:
        final waveColors = <Color>[
          palette.primary,
          palette.secondary,
          palette.accent,
        ];
        for (int w = 0; w < 3; w++) {
          final path = Path();
          final baseY = size.height * (0.30 + w * 0.20);
          path.moveTo(0, baseY);
          for (double x = 0; x <= size.width; x += 22) {
            final y = baseY +
                math.sin((x / size.width) * math.pi * 3.0 + t + w * 1.2) *
                    24.0;
            path.lineTo(x, y);
          }
          canvas.drawPath(
            path,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.8
              ..color = waveColors[w].withValues(alpha: 0.24 * alphaFactor),
          );
        }
        break;
      case DesktopBackdropMode.minimal:
        break;
    }
  }

  void _drawOrb(Canvas canvas, Offset center, double radius, Color color) {
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[color, color.withValues(alpha: 0.0)],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );
  }

  @override
  bool shouldRepaint(_DesktopBackdropPainter oldDelegate) =>
      oldDelegate.mode != mode ||
      oldDelegate.phase != phase ||
      oldDelegate.palette != palette;
}
