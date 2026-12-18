import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/fluid_theme.dart';

/// Multi-engine GPU ambient backdrop painter supporting 8 distinct live modes
/// with test-safe ticker disabling and reduced-motion/thermal awareness.
class AmbientBackdropCanvas extends StatefulWidget {
  final CyberPalette palette;
  final AmbientBackdropMode mode;
  final BackdropSpeed speed;
  final BackdropIntensity intensity;
  final bool reducedMotion;
  final bool paused;

  const AmbientBackdropCanvas({
    super.key,
    required this.palette,
    this.mode = AmbientBackdropMode.caustics,
    this.speed = BackdropSpeed.live,
    this.intensity = BackdropIntensity.vivid,
    this.reducedMotion = false,
    this.paused = false,
  });

  @override
  State<AmbientBackdropCanvas> createState() => _AmbientBackdropCanvasState();
}

class _AmbientBackdropCanvasState extends State<AmbientBackdropCanvas>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _running = false;
  final Paint _basePaint = Paint();
  final Paint _orbPaint = Paint();
  final Paint _ribbonPaint = Paint();
  final Paint _gridPaint = Paint()..strokeWidth = 1.0;
  final Paint _horizonPaint = Paint();
  final Paint _starPaint = Paint();
  final Paint _wavePaint = Paint()..style = PaintingStyle.stroke;
  final Path _ribbonPath = Path();
  final Path _wavePath = Path();

  bool _isWidgetTestBinding() {
    final bindingName = WidgetsBinding.instance.runtimeType.toString();
    return bindingName.contains('Test');
  }

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 18),
      value: 0.35,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(AmbientBackdropCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  void _syncTicker() {
    final disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final shouldRun = !widget.reducedMotion &&
        !widget.paused &&
        !disableAnimations &&
        widget.speed != BackdropSpeed.still &&
        widget.mode != AmbientBackdropMode.minimal &&
        !_isWidgetTestBinding();

    if (shouldRun && !_running) {
      final ms = (18000 / widget.speed.speedMultiplier.clamp(0.3, 2.5)).round();
      _controller.duration = Duration(milliseconds: ms);
      _controller.repeat();
      _running = true;
    } else if (shouldRun && _running) {
      final ms = (18000 / widget.speed.speedMultiplier.clamp(0.3, 2.5)).round();
      if (_controller.duration?.inMilliseconds != ms) {
        _controller.duration = Duration(milliseconds: ms);
        _controller.repeat();
      }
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
            painter: _AmbientBackdropPainter(
              palette: widget.palette,
              mode: widget.mode,
              opacityMult: widget.intensity.opacityMultiplier,
              phase: _controller.value,
              basePaint: _basePaint,
              orbPaint: _orbPaint,
              ribbonPaint: _ribbonPaint,
              gridPaint: _gridPaint,
              horizonPaint: _horizonPaint,
              starPaint: _starPaint,
              wavePaint: _wavePaint,
              ribbonPath: _ribbonPath,
              wavePath: _wavePath,
            ),
            child: const SizedBox.expand(),
          );
        },
      ),
    );
  }
}

class _AmbientBackdropPainter extends CustomPainter {
  final CyberPalette palette;
  final AmbientBackdropMode mode;
  final double opacityMult;
  final double phase;
  final Paint basePaint;
  final Paint orbPaint;
  final Paint ribbonPaint;
  final Paint gridPaint;
  final Paint horizonPaint;
  final Paint starPaint;
  final Paint wavePaint;
  final Path ribbonPath;
  final Path wavePath;

  const _AmbientBackdropPainter({
    required this.palette,
    required this.mode,
    required this.opacityMult,
    required this.phase,
    required this.basePaint,
    required this.orbPaint,
    required this.ribbonPaint,
    required this.gridPaint,
    required this.horizonPaint,
    required this.starPaint,
    required this.wavePaint,
    required this.ribbonPath,
    required this.wavePath,
  });

  double _a(double base) {
    final daylightAdj = palette.isDaylight ? 0.72 : 1.0;
    return (base * opacityMult * daylightAdj).clamp(0.0, 0.90);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;

    // Base canvas gradient
    basePaint.shader = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: palette.isAmoled
          ? [const Color(0xFF000000), const Color(0xFF03040A)]
          : palette.isDaylight
              ? [
                  palette.background,
                  Color.lerp(palette.background, Colors.white, 0.45)!,
                ]
              : [
                  palette.background,
                  Color.lerp(palette.background, palette.surface, 0.65)!,
                ],
    ).createShader(rect);
    canvas.drawRect(rect, basePaint);

    if (mode == AmbientBackdropMode.minimal) return;

    final t = phase * math.pi * 2.0;

    switch (mode) {
      case AmbientBackdropMode.caustics:
        _paintOrbs(
          canvas,
          size,
          [
            (
              Offset(
                size.width * (0.20 + 0.14 * math.sin(t)),
                size.height * (0.18 + 0.08 * math.cos(t)),
              ),
              size.longestSide * 0.48,
              palette.primary.withValues(alpha: _a(0.32)),
            ),
            (
              Offset(
                size.width * (0.82 + 0.12 * math.cos(t * 1.1)),
                size.height * (0.36 + 0.14 * math.sin(t * 0.9)),
              ),
              size.longestSide * 0.44,
              palette.secondary.withValues(alpha: _a(0.28)),
            ),
            (
              Offset(
                size.width * (0.48 + 0.16 * math.sin(t * 0.8 + 1.2)),
                size.height * (0.82 + 0.10 * math.cos(t * 1.2)),
              ),
              size.longestSide * 0.50,
              palette.accent.withValues(alpha: _a(0.22)),
            ),
          ],
        );
        break;
      case AmbientBackdropMode.aurora:
        ribbonPaint.shader = LinearGradient(
          begin: Alignment(-1.0 + 0.3 * math.sin(t), -0.8),
          end: Alignment(1.0, 0.6 + 0.3 * math.cos(t)),
          colors: [
            palette.primary.withValues(alpha: _a(0.34)),
            palette.secondary.withValues(alpha: _a(0.26)),
            palette.sky.withValues(alpha: _a(0.24)),
            Colors.transparent,
          ],
        ).createShader(rect);
        ribbonPath
          ..reset()
          ..moveTo(0, size.height * (0.35 + 0.08 * math.sin(t)))
          ..quadraticBezierTo(
            size.width * 0.35,
            size.height * (0.14 + 0.10 * math.cos(t)),
            size.width * 0.70,
            size.height * (0.36 + 0.09 * math.sin(t + 1.4)),
          )
          ..quadraticBezierTo(
            size.width * 0.90,
            size.height * 0.48,
            size.width,
            size.height * 0.25,
          )
          ..lineTo(size.width, size.height * 0.72)
          ..quadraticBezierTo(
            size.width * 0.50,
            size.height * (0.58 + 0.08 * math.sin(t + 2.1)),
            0,
            size.height * 0.78,
          )
          ..close();
        canvas.drawPath(ribbonPath, ribbonPaint);
        break;
      case AmbientBackdropMode.fluid:
        _paintOrbs(
          canvas,
          size,
          [
            (
              Offset(
                size.width * (0.28 + 0.12 * math.cos(t)),
                size.height * (0.30 + 0.12 * math.sin(t)),
              ),
              size.longestSide * 0.54,
              palette.primary.withValues(alpha: _a(0.30)),
            ),
            (
              Offset(
                size.width * (0.72 + 0.10 * math.sin(t + 1.8)),
                size.height * (0.68 + 0.10 * math.cos(t + 1.0)),
              ),
              size.longestSide * 0.52,
              palette.secondary.withValues(alpha: _a(0.28)),
            ),
          ],
        );
        break;
      case AmbientBackdropMode.cyber:
        _paintCyberGrid(canvas, size, t);
        break;
      case AmbientBackdropMode.starfield:
        _paintStarfield(canvas, size, phase);
        break;
      case AmbientBackdropMode.bokeh:
        final bokehOrbs = List.generate(9, (i) {
          final fx = ((i * 0.37 + phase * (0.15 + (i % 3) * 0.08)) % 1.1) - 0.05;
          final fy = ((i * 0.53 + math.sin(t + i) * 0.04) % 1.0);
          final color = i % 3 == 0
              ? palette.primary
              : (i % 3 == 1 ? palette.secondary : palette.sky);
          return (
            Offset(fx * size.width, fy * size.height),
            48.0 + (i % 4) * 26.0,
            color.withValues(alpha: _a(0.24)),
          );
        });
        _paintOrbs(canvas, size, bokehOrbs);
        break;
      case AmbientBackdropMode.waves:
        _paintWaves(canvas, size, t);
        break;
      case AmbientBackdropMode.minimal:
        break;
    }
  }

  void _paintOrbs(
    Canvas canvas,
    Size size,
    List<(Offset, double, Color)> orbs,
  ) {
    for (final (center, radius, color) in orbs) {
      final rRect = Rect.fromCircle(center: center, radius: radius);
      orbPaint.shader = RadialGradient(
        colors: [color, color.withValues(alpha: 0.0)],
      ).createShader(rRect);
      canvas.drawCircle(center, radius, orbPaint);
    }
  }

  void _paintCyberGrid(Canvas canvas, Size size, double t) {
    final horizonY = size.height * 0.42;
    gridPaint
      ..color = palette.primary.withValues(alpha: _a(0.26))
      ..strokeWidth = 1.0;

    // Horizon glow
    final hRect = Rect.fromLTWH(0, horizonY - 40, size.width, 80);
    horizonPaint.shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        Colors.transparent,
        palette.primary.withValues(alpha: _a(0.24)),
        Colors.transparent,
      ],
    ).createShader(hRect);
    canvas.drawRect(hRect, horizonPaint);

    // Perspective vertical lines
    final cx = size.width * 0.5;
    for (int i = -6; i <= 6; i++) {
      final topX = cx + i * (size.width * 0.06);
      final bottomX = cx + i * (size.width * 0.22);
      canvas.drawLine(Offset(topX, horizonY), Offset(bottomX, size.height), gridPaint);
    }

    // Moving horizontal rows
    final shift = (t / (math.pi * 2.0)) % 1.0;
    for (int r = 0; r < 10; r++) {
      final p = ((r + shift) / 10.0);
      final y = horizonY + (size.height - horizonY) * (p * p);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }
  }

  void _paintStarfield(Canvas canvas, Size size, double phase) {
    final rng = math.Random(42);
    final cx = size.width * 0.5;
    final cy = size.height * 0.45;
    for (int i = 0; i < 65; i++) {
      final angle = rng.nextDouble() * math.pi * 2.0;
      final baseDist = rng.nextDouble();
      final speed = 0.35 + rng.nextDouble() * 0.9;
      final dist = (baseDist + phase * speed) % 1.0;
      final r = dist * size.longestSide * 0.65;
      final pos = Offset(cx + math.cos(angle) * r, cy + math.sin(angle) * r);
      final color = i % 5 == 0
          ? palette.primary
          : (i % 7 == 0 ? palette.secondary : palette.textPrimary);
      final alpha = _a((0.18 + dist * 0.72).clamp(0.0, 1.0));
      starPaint.color = color.withValues(alpha: alpha);
      canvas.drawCircle(pos, 0.9 + dist * 1.8, starPaint);
    }
  }

  void _paintWaves(Canvas canvas, Size size, double t) {
    final colors = [palette.primary, palette.secondary, palette.accent];
    for (int w = 0; w < 3; w++) {
      wavePath.reset();
      final baseY = size.height * (0.28 + w * 0.22);
      wavePath.moveTo(0, baseY);
      for (double x = 0; x <= size.width; x += 18) {
        final y = baseY +
            math.sin((x / size.width) * math.pi * 3.0 + t + w * 1.4) *
                (26.0 + w * 8.0);
        wavePath.lineTo(x, y);
      }
      wavePaint
        ..strokeWidth = 2.0 + w * 0.6
        ..color = colors[w].withValues(alpha: _a(0.32));
      canvas.drawPath(wavePath, wavePaint);
    }
  }

  @override
  bool shouldRepaint(_AmbientBackdropPainter oldDelegate) =>
      oldDelegate.mode != mode ||
      oldDelegate.phase != phase ||
      oldDelegate.opacityMult != opacityMult ||
      oldDelegate.palette != palette;
}
