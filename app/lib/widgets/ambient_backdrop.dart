import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';

/// Audio-reactive ambient radial backdrop behind floating Liquid Glass surfaces.
class AmbientBackdrop extends StatelessWidget {
  final TelemetryNotifier telemetry;
  final ObTokens tokens;

  const AmbientBackdrop({
    super.key,
    required this.telemetry,
    required this.tokens,
  });

  @override
  Widget build(BuildContext context) {
    if (tokens.reduceEffects || tokens.surfaceMode == SurfaceMode.solidDark) {
      return const SizedBox.shrink();
    }
    return RepaintBoundary(
      child: CustomPaint(
        painter: _AmbientPainter(telemetry: telemetry, tokens: tokens),
        size: Size.infinite,
      ),
    );
  }
}

class _AmbientPainter extends CustomPainter {
  final TelemetryNotifier telemetry;
  final ObTokens tokens;

  _AmbientPainter({required this.telemetry, required this.tokens})
      : super(repaint: telemetry);

  @override
  void paint(Canvas canvas, Size size) {
    final bass = tokens.reduceMotion ? 0.0 : telemetry.bass.clamp(0.0, 1.0);
    final accent = tokens.accent;

    final r1 = (size.shortestSide * (0.48 + bass * 0.14)).clamp(120.0, 900.0);
    final p1 = Paint()
      ..shader = RadialGradient(
        colors: [
          accent.withValues(alpha: 0.22 + bass * 0.14),
          accent.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromCircle(
        center: Offset(size.width * 0.18, size.height * 0.85),
        radius: r1,
      ));
    canvas.drawCircle(Offset(size.width * 0.18, size.height * 0.85), r1, p1);

    final r2 = (size.shortestSide * (0.42 + bass * 0.10)).clamp(100.0, 800.0);
    final p2 = Paint()
      ..shader = RadialGradient(
        colors: [
          const Color(0xFF9C5CFF).withValues(alpha: 0.14 + bass * 0.10),
          Colors.transparent,
        ],
      ).createShader(Rect.fromCircle(
        center: Offset(size.width * 0.84, size.height * 0.22),
        radius: r2,
      ));
    canvas.drawCircle(Offset(size.width * 0.84, size.height * 0.22), r2, p2);
  }

  @override
  bool shouldRepaint(covariant _AmbientPainter oldDelegate) =>
      oldDelegate.tokens.accent != tokens.accent ||
      oldDelegate.tokens.reduceMotion != tokens.reduceMotion;
}
