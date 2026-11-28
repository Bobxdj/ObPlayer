import 'dart:ui';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';

class MilkDropShaderCache {
  static FragmentProgram? _program;
  static bool _loading = false;

  static Future<void> ensureLoaded() async {
    if (_program != null || _loading) return;
    _loading = true;
    try {
      _program = await FragmentProgram.fromAsset('shaders/milkdrop.frag');
    } catch (_) {
      _program = null;
    } finally {
      _loading = false;
    }
  }

  static FragmentProgram? get program => _program;
}

class MilkDropVisualizer extends StatefulWidget {
  final TelemetryNotifier telemetry;
  final ObTokens tokens;

  const MilkDropVisualizer({
    super.key,
    required this.telemetry,
    required this.tokens,
  });

  @override
  State<MilkDropVisualizer> createState() => _MilkDropVisualizerState();
}

class _MilkDropVisualizerState extends State<MilkDropVisualizer> {
  @override
  void initState() {
    super.initState();
    MilkDropShaderCache.ensureLoaded().then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.tokens.reduceEffects) {
      return const SizedBox.shrink();
    }
    return RepaintBoundary(
      child: CustomPaint(
        painter: _MilkDropPainter(
          telemetry: widget.telemetry,
          accent: widget.tokens.accent,
          program: MilkDropShaderCache.program,
        ),
        size: Size.infinite,
      ),
    );
  }
}

class _MilkDropPainter extends CustomPainter {
  final TelemetryNotifier telemetry;
  final Color accent;
  final FragmentProgram? program;

  _MilkDropPainter({
    required this.telemetry,
    required this.accent,
    required this.program,
  }) : super(repaint: telemetry);

  @override
  void paint(Canvas canvas, Size size) {
    final bass = telemetry.bass.clamp(0.0, 1.0);
    double midSum = 0.0;
    double trebleSum = 0.0;
    for (int i = 6; i < 18; i++) {
      midSum += telemetry.frame[4 + i];
    }
    for (int i = 18; i < 32; i++) {
      trebleSum += telemetry.frame[4 + i];
    }
    final mid = (midSum / 12.0).clamp(0.0, 1.0);
    final treble = (trebleSum / 14.0).clamp(0.0, 1.0);

    if (program != null) {
      final shader = program!.fragmentShader();
      shader.setFloat(0, size.width);
      shader.setFloat(1, size.height);
      shader.setFloat(2, telemetry.position);
      shader.setFloat(3, bass);
      shader.setFloat(4, mid);
      shader.setFloat(5, treble);
      shader.setFloat(6, accent.r);
      shader.setFloat(7, accent.g);
      shader.setFloat(8, accent.b);
      shader.setFloat(9, accent.a);
      canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
      return;
    }

    // Fallback concentric audio-reactive glow rings
    final center = Offset(size.width * 0.5, size.height * 0.5);
    for (int i = 0; i < 4; i++) {
      final r = (size.shortestSide * (0.18 + i * 0.12)) * (1.0 + bass * 0.25);
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..color = accent.withValues(alpha: (0.28 - i * 0.05).clamp(0.05, 0.3)),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MilkDropPainter oldDelegate) =>
      oldDelegate.accent != accent || oldDelegate.program != program;
}
