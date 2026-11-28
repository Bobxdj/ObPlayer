import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';

class SpectrumBar extends StatelessWidget {
  final TelemetryNotifier telemetry;
  final ObTokens tokens;
  final double height;

  const SpectrumBar({
    super.key,
    required this.telemetry,
    required this.tokens,
    this.height = 36,
  });

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(
          painter: _SpectrumPainter(telemetry: telemetry, accent: tokens.accent),
        ),
      ),
    );
  }
}

class _SpectrumPainter extends CustomPainter {
  final TelemetryNotifier telemetry;
  final Color accent;

  _SpectrumPainter({required this.telemetry, required this.accent})
      : super(repaint: telemetry);

  @override
  void paint(Canvas canvas, Size size) {
    const bands = 32;
    final gap = 3.0;
    final barW = ((size.width - gap * (bands - 1)) / bands).clamp(2.0, 18.0);
    final totalW = bands * barW + (bands - 1) * gap;
    final startX = (size.width - totalW) * 0.5;

    final paint = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < bands; i++) {
      final mag = telemetry.frame[4 + i].clamp(0.0, 1.0);
      final h = (mag * size.height).clamp(2.0, size.height);
      final x = startX + i * (barW + gap);
      final y = size.height - h;
      paint.color = accent.withValues(alpha: 0.35 + mag * 0.65);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, y, barW, h),
          const Radius.circular(2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SpectrumPainter oldDelegate) =>
      oldDelegate.accent != accent;
}

class TelemetrySeekbar extends StatefulWidget {
  final TelemetryNotifier telemetry;
  final ObTokens tokens;
  final ValueChanged<double> onSeek;

  const TelemetrySeekbar({
    super.key,
    required this.telemetry,
    required this.tokens,
    required this.onSeek,
  });

  @override
  State<TelemetrySeekbar> createState() => _TelemetrySeekbarState();
}

class _TelemetrySeekbarState extends State<TelemetrySeekbar> {
  double? _dragRatio;

  String _fmt(double secs) {
    final s = secs.isFinite && secs > 0 ? secs.floor() : 0;
    final m = s ~/ 60;
    final r = s % 60;
    return '$m:${r.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: widget.telemetry,
        builder: (context, _) {
          final dur = widget.telemetry.duration;
          final pos = _dragRatio != null ? _dragRatio! * dur : widget.telemetry.position;
          final ratio = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;

          return Row(
            children: [
              SizedBox(
                width: 42,
                child: Text(
                  _fmt(pos),
                  style: TextStyle(fontSize: 11, color: widget.tokens.textSecondary),
                  textAlign: TextAlign.right,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (d) {
                    final box = context.findRenderObject() as RenderBox?;
                    if (box == null) return;
                    // Approximate track width inside row
                    final w = (box.size.width - 104).clamp(1.0, 10000.0);
                    final localX = (d.localPosition.dx).clamp(0.0, w);
                    setState(() => _dragRatio = (localX / w).clamp(0.0, 1.0));
                  },
                  onHorizontalDragEnd: (_) {
                    if (_dragRatio != null && dur > 0) {
                      widget.onSeek(_dragRatio! * dur);
                    }
                    setState(() => _dragRatio = null);
                  },
                  onTapDown: (d) {
                    if (dur <= 0) return;
                    final box = d.localPosition.dx;
                    final render = context.findRenderObject() as RenderBox?;
                    if (render == null) return;
                    final w = (render.size.width - 104).clamp(1.0, 10000.0);
                    final r = (box / w).clamp(0.0, 1.0);
                    widget.onSeek(r * dur);
                  },
                  child: SizedBox(
                    height: 20,
                    child: CustomPaint(
                      painter: _SeekPainter(
                        ratio: ratio,
                        accent: widget.tokens.accent,
                        trackBg: widget.tokens.borderSubtle,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 42,
                child: Text(
                  _fmt(dur),
                  style: TextStyle(fontSize: 11, color: widget.tokens.textSecondary),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SeekPainter extends CustomPainter {
  final double ratio;
  final Color accent;
  final Color trackBg;

  _SeekPainter({required this.ratio, required this.accent, required this.trackBg});

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height * 0.5;
    final bgPaint = Paint()
      ..color = trackBg
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, cy), Offset(size.width, cy), bgPaint);

    final fillX = (size.width * ratio).clamp(0.0, size.width);
    final fgPaint = Paint()
      ..color = accent
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, cy), Offset(fillX, cy), fgPaint);

    canvas.drawCircle(Offset(fillX, cy), 5.5, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(covariant _SeekPainter oldDelegate) =>
      oldDelegate.ratio != ratio || oldDelegate.accent != accent;
}
