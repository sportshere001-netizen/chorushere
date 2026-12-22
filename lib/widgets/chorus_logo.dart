import 'package:flutter/material.dart';

class ChorusHereLogo extends StatelessWidget {
  final double size;
  const ChorusHereLogo({super.key, this.size = 44});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _ChorusLogoPainter()),
    );
  }
}

class _ChorusLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width;
    final center = Offset(s / 2, s / 2);

    // Warm Espresso Badge
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0, 0, s, s),
        Radius.circular(s * 0.26),
      ),
      Paint()..color = const Color(0xFF1E1916),
    );

    // Outer Concentric Acoustic Rings
    canvas.drawCircle(
      center,
      s * 0.39,
      Paint()
        ..color = const Color(0xFFB5653B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.032,
    );
    canvas.drawCircle(
      center,
      s * 0.31,
      Paint()
        ..color = const Color(0xFFE0A463)
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.028,
    );

    // Twin Synchronized Speaker Pillars + Harmonic Bridge ("H")
    final pillarPaint = Paint()..color = const Color(0xFFF5EFE6);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(s * 0.33, s * 0.31, s * 0.075, s * 0.38),
        Radius.circular(s * 0.03),
      ),
      pillarPaint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(s * 0.595, s * 0.31, s * 0.075, s * 0.38),
        Radius.circular(s * 0.03),
      ),
      pillarPaint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(s * 0.39, s * 0.472, s * 0.22, s * 0.056),
        Radius.circular(s * 0.025),
      ),
      Paint()..color = const Color(0xFFE0A463),
    );

    // Center Sync Node
    canvas.drawCircle(center, s * 0.048, Paint()..color = const Color(0xFFB5653B));
    canvas.drawCircle(center, s * 0.022, Paint()..color = const Color(0xFFF5EFE6));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
