import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/cyber_glass_theme.dart';
import 'glass_card.dart';

/// Vector arc telemetry gauge wrapped in a [RepaintBoundary].
class TelemetryGaugeCard extends StatelessWidget {
  const TelemetryGaugeCard({
    super.key,
    required this.label,
    required this.valueText,
    required this.fraction,
    required this.accentColor,
    this.unit = '',
    this.subtitle = '',
    this.history = const <double>[],
    this.maxHistoryValue = 100,
    this.historyRevision = 0,
    this.reserveSparklineSpace = true,
  });

  final String label;
  final String valueText;
  final String unit;
  final String subtitle;
  final double fraction;
  final Color accentColor;
  final List<double> history;
  final double maxHistoryValue;
  final int historyRevision;
  final bool reserveSparklineSpace;

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    final clamped = fraction.clamp(0.0, 1.0);

    return RepaintBoundary(
      child: GlassCard(
        padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  label.toUpperCase(),
                  style: Theme.of(context).textTheme.labelSmall,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: accentColor,
                  shape: BoxShape.circle,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Center(
            child: SizedBox(
              width: 118,
              height: 86,
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _ArcGaugePainter(
                    fraction: clamped,
                    activeColor: accentColor,
                    trackColor: palette.dividerColor,
                  ),
                  child: Align(
                    alignment: const Alignment(0, 0.25),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          valueText,
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                            height: 1.05,
                          ),
                        ),
                        if (unit.isNotEmpty)
                          Text(
                            unit,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: accentColor,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (history.length >= 2) ...<Widget>[
            const SizedBox(height: 4),
            SizedBox(
              height: 22,
              width: double.infinity,
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _SparklinePainter(
                    samples: history,
                    maxValue: maxHistoryValue,
                    color: accentColor,
                    revision: historyRevision,
                  ),
                ),
              ),
            ),
          ] else if (reserveSparklineSpace) ...<Widget>[
            const SizedBox(height: 26),
          ],
          if (subtitle.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    ),
    );
  }
}

class _ArcGaugePainter extends CustomPainter {
  const _ArcGaugePainter({
    required this.fraction,
    required this.activeColor,
    required this.trackColor,
  });

  final double fraction;
  final Color activeColor;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 9.0;
    final radius = math.min(size.width, size.height * 1.25) / 2 - stroke;
    final center = Offset(size.width / 2, size.height * 0.62);
    final rect = Rect.fromCircle(center: center, radius: radius);

    const startAngle = math.pi * 0.80;
    const totalSweep = math.pi * 1.40;

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(rect, startAngle, totalSweep, false, trackPaint);

    if (fraction > 0) {
      final activePaint = Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round;

      canvas.drawArc(
        rect,
        startAngle,
        totalSweep * fraction,
        false,
        activePaint,
      );
    }
  }

  @override
  bool shouldRepaint(_ArcGaugePainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.trackColor != trackColor;
}

class _SparklinePainter extends CustomPainter {
  const _SparklinePainter({
    required this.samples,
    required this.maxValue,
    required this.color,
    this.revision = 0,
  });

  final List<double> samples;
  final double maxValue;
  final Color color;
  final int revision;

  @override
  void paint(Canvas canvas, Size size) {
    if (samples.length < 2) return;
    final safeMax = maxValue <= 0 ? 1.0 : maxValue;
    final path = Path();
    for (var i = 0; i < samples.length; i++) {
      final x = (i / (samples.length - 1)) * size.width;
      final norm = (samples[i] / safeMax).clamp(0.0, 1.0);
      final y = size.height - norm * (size.height - 2) - 1;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    final paint = Paint()
      ..color = color.withValues(alpha: 0.72)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_SparklinePainter oldDelegate) =>
      oldDelegate.revision != revision ||
      oldDelegate.samples.length != samples.length ||
      oldDelegate.maxValue != maxValue ||
      oldDelegate.color != color;
}
