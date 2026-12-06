import 'package:flutter/material.dart';

import '../qr/qr_encoder.dart';

/// Vector ISO/IEC 18004 QR code widget backed by [generateQrMatrix].
///
/// Renders with a strict 4-module white quiet zone and sharp pixel-aligned
/// dark modules so mobile cameras decode it cleanly at any DPI.
class QrCodeView extends StatefulWidget {
  const QrCodeView({
    super.key,
    required this.data,
    this.size = 216,
    this.quietZoneModules = 4,
    this.darkColor = const Color(0xFF060B16),
    this.lightColor = Colors.white,
  });

  final String data;
  final double size;
  final int quietZoneModules;
  final Color darkColor;
  final Color lightColor;

  @override
  State<QrCodeView> createState() => _QrCodeViewState();
}

class _QrCodeViewState extends State<QrCodeView> {
  late QrMatrix _matrix;

  @override
  void initState() {
    super.initState();
    _matrix = generateQrMatrix(widget.data);
  }

  @override
  void didUpdateWidget(covariant QrCodeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) {
      _matrix = generateQrMatrix(widget.data);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Pairing QR code',
      value: widget.data,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox.square(
          dimension: widget.size,
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _QrPainter(
                matrix: _matrix,
                quietZoneModules: widget.quietZoneModules,
                darkColor: widget.darkColor,
                lightColor: widget.lightColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _QrPainter extends CustomPainter {
  const _QrPainter({
    required this.matrix,
    required this.quietZoneModules,
    required this.darkColor,
    required this.lightColor,
  });

  final QrMatrix matrix;
  final int quietZoneModules;
  final Color darkColor;
  final Color lightColor;

  @override
  void paint(Canvas canvas, Size size) {
    final bgPaint = Paint()..color = lightColor;
    canvas.drawRect(Offset.zero & size, bgPaint);

    final totalModules = matrix.size + quietZoneModules * 2;
    final modulePx = size.shortestSide / totalModules;
    final offsetX = (size.width - modulePx * totalModules) / 2;
    final offsetY = (size.height - modulePx * totalModules) / 2;

    final darkPaint = Paint()
      ..color = darkColor
      ..style = PaintingStyle.fill
      ..isAntiAlias = false;

    for (var r = 0; r < matrix.size; r++) {
      for (var c = 0; c < matrix.size; c++) {
        if (!matrix.isDark(r, c)) continue;
        final left = offsetX + (c + quietZoneModules) * modulePx;
        final top = offsetY + (r + quietZoneModules) * modulePx;
        // Slight +0.25 overlap prevents sub-pixel hairlines on fractional DPI.
        canvas.drawRect(
          Rect.fromLTWH(left, top, modulePx + 0.25, modulePx + 0.25),
          darkPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) =>
      oldDelegate.matrix != matrix ||
      oldDelegate.quietZoneModules != quietZoneModules ||
      oldDelegate.darkColor != darkColor ||
      oldDelegate.lightColor != lightColor;
}
