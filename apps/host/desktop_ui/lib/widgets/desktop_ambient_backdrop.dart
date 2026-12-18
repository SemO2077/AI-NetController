import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/cyber_glass_theme.dart';

class _StarSeed {
  const _StarSeed(this.cosAngle, this.sinAngle, this.baseDist, this.speed,
      this.usePrimary);

  final double cosAngle;
  final double sinAngle;
  final double baseDist;
  final double speed;
  final bool usePrimary;
}

/// Precomputed starfield seeds so `paint()` never constructs `Random` per frame.
final List<_StarSeed> _kStarSeeds = _generateStars();

List<_StarSeed> _generateStars() {
  final rng = math.Random(17);
  return List<_StarSeed>.generate(70, (i) {
    final angle = rng.nextDouble() * math.pi * 2.0;
    return _StarSeed(
      math.cos(angle),
      math.sin(angle),
      rng.nextDouble(),
      0.3 + rng.nextDouble() * 0.6,
      i % 4 == 0,
    );
  }, growable: false);
}

/// Multi-engine ambient Cyber-Glass backdrop for the Windows desktop shell.
///
/// Optimized for low idle GPU usage:
/// - Pauses animation when the app/window loses focus or is minimized.
/// - Throttles repaints to ~20 FPS instead of spinning at 60–144 Hz.
/// - Hoists reusable [Paint] objects and starfield seeds out of `paint()`.
/// - Disables animation under WidgetTests and reduced-motion accessibility.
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
    with WidgetsBindingObserver {
  static const Duration _frameInterval = Duration(milliseconds: 50); // ~20 FPS
  static const double _cycleDurationMs = 22000.0;

  Timer? _timer;
  double _phase = 0.35;
  bool _windowActive = true;

  bool _isTestBinding() =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void didUpdateWidget(DesktopAmbientBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active != _windowActive) {
      _windowActive = active;
      _syncTimer();
    }
  }

  void _syncTimer() {
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final shouldRun = _windowActive &&
        widget.mode != DesktopBackdropMode.minimal &&
        !disableAnimations &&
        !_isTestBinding();
    if (shouldRun && _timer == null) {
      _timer = Timer.periodic(_frameInterval, (_) {
        if (!mounted) return;
        setState(() {
          _phase =
              (_phase + (_frameInterval.inMilliseconds / _cycleDurationMs)) %
                  1.0;
        });
      });
    } else if (!shouldRun && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: CustomPaint(
        painter: _DesktopBackdropPainter(
          palette: widget.palette,
          mode: widget.mode,
          phase: _phase,
        ),
        child: const SizedBox.expand(),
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

  static final Paint _bgPaint = Paint();
  static final Paint _orbPaint = Paint();
  static final Paint _linePaint = Paint()..strokeWidth = 1.0;
  static final Paint _starPaint = Paint();
  static final Paint _wavePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.8;
  static final Paint _ribbonPaint = Paint()..style = PaintingStyle.fill;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;

    _bgPaint.shader = (palette.isAmoled
            ? const LinearGradient(
                colors: <Color>[Color(0xFF000000), Color(0xFF020308)],
              )
            : palette.backgroundGradient)
        .createShader(rect);
    canvas.drawRect(rect, _bgPaint);

    if (mode == DesktopBackdropMode.minimal) return;

    final t = phase * math.pi * 2.0;
    final alphaFactor = palette.isDaylight ? 0.55 : 1.0;

    switch (mode) {
      case DesktopBackdropMode.caustics:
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
      case DesktopBackdropMode.aurora:
        _drawAuroraRibbon(
          canvas,
          size,
          yBase: size.height * 0.24,
          amp: size.height * 0.08,
          phaseOffset: t,
          color: palette.primary.withValues(alpha: 0.16 * alphaFactor),
          bandHeight: size.height * 0.22,
        );
        _drawAuroraRibbon(
          canvas,
          size,
          yBase: size.height * 0.42,
          amp: size.height * 0.09,
          phaseOffset: t + 1.9,
          color: palette.secondary.withValues(alpha: 0.13 * alphaFactor),
          bandHeight: size.height * 0.24,
        );
        _drawAuroraRibbon(
          canvas,
          size,
          yBase: size.height * 0.62,
          amp: size.height * 0.06,
          phaseOffset: t + 3.6,
          color: palette.accent.withValues(alpha: 0.08 * alphaFactor),
          bandHeight: size.height * 0.18,
        );
        break;
      case DesktopBackdropMode.cyber:
        final horizonY = size.height * 0.45;
        _linePaint.color = palette.primary.withValues(alpha: 0.18 * alphaFactor);
        final cx = size.width * 0.5;
        for (int i = -6; i <= 6; i++) {
          canvas.drawLine(
            Offset(cx + i * size.width * 0.05, horizonY),
            Offset(cx + i * size.width * 0.22, size.height),
            _linePaint,
          );
        }
        final shift = phase % 1.0;
        for (int r = 0; r < 8; r++) {
          final p = (r + shift) / 8.0;
          final y = horizonY + (size.height - horizonY) * (p * p);
          canvas.drawLine(Offset(0, y), Offset(size.width, y), _linePaint);
        }
        break;
      case DesktopBackdropMode.starfield:
        final cx = size.width * 0.5;
        final cy = size.height * 0.5;
        final maxR = size.longestSide * 0.60;
        for (final seed in _kStarSeeds) {
          final dist = (seed.baseDist + phase * seed.speed) % 1.0;
          final r = dist * maxR;
          final pos = Offset(cx + seed.cosAngle * r, cy + seed.sinAngle * r);
          _starPaint.color =
              (seed.usePrimary ? palette.primary : palette.textPrimary)
                  .withValues(alpha: (0.16 + dist * 0.65) * alphaFactor);
          canvas.drawCircle(pos, 0.8 + dist * 1.6, _starPaint);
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
          _wavePaint.color = waveColors[w].withValues(alpha: 0.24 * alphaFactor);
          canvas.drawPath(path, _wavePaint);
        }
        break;
      case DesktopBackdropMode.minimal:
        break;
    }
  }

  void _drawOrb(Canvas canvas, Offset center, double radius, Color color) {
    _orbPaint.shader = RadialGradient(
      colors: <Color>[color, color.withValues(alpha: 0.0)],
    ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, _orbPaint);
  }

  void _drawAuroraRibbon(
    Canvas canvas,
    Size size, {
    required double yBase,
    required double amp,
    required double phaseOffset,
    required Color color,
    required double bandHeight,
  }) {
    final path = Path();
    const step = 36.0;
    path.moveTo(0, yBase);
    for (double x = 0; x <= size.width + step; x += step) {
      final normX = x / size.width;
      final y = yBase +
          math.sin(normX * math.pi * 2.2 + phaseOffset) * amp +
          math.cos(normX * math.pi * 4.0 - phaseOffset * 0.7) * (amp * 0.35);
      path.lineTo(x, y);
    }
    for (double x = size.width + step; x >= 0; x -= step) {
      final normX = x / size.width;
      final y = yBase +
          bandHeight +
          math.sin(normX * math.pi * 1.8 + phaseOffset + 0.8) * (amp * 0.8);
      path.lineTo(x, y);
    }
    path.close();

    _ribbonPaint.shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: <Color>[
        color.withValues(alpha: 0.0),
        color,
        color.withValues(alpha: 0.0),
      ],
    ).createShader(Rect.fromLTWH(0, yBase - amp, size.width, bandHeight + amp * 2));
    canvas.drawPath(path, _ribbonPaint);
  }

  @override
  bool shouldRepaint(_DesktopBackdropPainter oldDelegate) =>
      oldDelegate.mode != mode ||
      oldDelegate.phase != phase ||
      oldDelegate.palette != palette;
}
