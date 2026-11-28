import 'dart:ui';
import 'package:flutter/material.dart';
import '../ffi/obplayer_ffi.dart';
import '../theme/ob_tokens.dart';

class LiquidGlassShaderCache {
  static FragmentProgram? _program;
  static bool _loading = false;

  static Future<void> ensureLoaded() async {
    if (_program != null || _loading) return;
    _loading = true;
    try {
      _program = await FragmentProgram.fromAsset('shaders/liquid_glass.frag');
    } catch (_) {
      // Fallback gracefully if shader asset unavailable in test environment
      _program = null;
    } finally {
      _loading = false;
    }
  }

  static FragmentProgram? get program => _program;
}

/// Builds a 5x4 color saturation boost matrix for BackdropFilter composition.
List<double> _saturationMatrix(double sat) {
  final inv = 1.0 - sat;
  final r = 0.2126 * inv;
  final g = 0.7152 * inv;
  final b = 0.0722 * inv;
  return <double>[
    r + sat, g, b, 0, 0,
    r, g + sat, b, 0, 0,
    r, g, b + sat, 0, 0,
    0, 0, 0, 1, 0,
  ];
}

class LiquidGlassSurface extends StatefulWidget {
  final Widget child;
  final ObTokens tokens;
  final TelemetryNotifier? telemetry;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;
  final double? height;
  final double? width;

  const LiquidGlassSurface({
    super.key,
    required this.child,
    required this.tokens,
    this.telemetry,
    this.borderRadius = 14.0,
    this.padding,
    this.height,
    this.width,
  });

  @override
  State<LiquidGlassSurface> createState() => _LiquidGlassSurfaceState();
}

class _LiquidGlassSurfaceState extends State<LiquidGlassSurface> {
  @override
  void initState() {
    super.initState();
    LiquidGlassShaderCache.ensureLoaded().then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final tk = widget.tokens;
    final radius = BorderRadius.circular(widget.borderRadius);

    // Solid Dark or reduceEffects -> high-contrast solid surface without blur/shader
    if (tk.reduceEffects || tk.surfaceMode == SurfaceMode.solidDark) {
      return Container(
        width: widget.width,
        height: widget.height,
        padding: widget.padding,
        decoration: BoxDecoration(
          color: tk.bgElevated.withValues(alpha: 0.96),
          borderRadius: radius,
          border: Border.all(color: tk.borderSubtle, width: 1.0),
        ),
        child: widget.child,
      );
    }

    final isLiquid = tk.surfaceMode == SurfaceMode.liquidGlass;
    final blurSigma = isLiquid ? 24.0 : 18.0;
    final saturation = isLiquid ? 1.72 : 1.50;

    final blurFilter = ImageFilter.blur(
      sigmaX: blurSigma,
      sigmaY: blurSigma,
      tileMode: TileMode.clamp,
    );
    final satFilter = ColorFilter.matrix(_saturationMatrix(saturation));
    final composed = ImageFilter.compose(outer: blurFilter, inner: satFilter);

    final program = isLiquid ? LiquidGlassShaderCache.program : null;

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: composed,
          child: CustomPaint(
            foregroundPainter: _SpecularRimAndRefractionPainter(
              borderRadius: widget.borderRadius,
              accent: tk.accent,
              program: program,
              telemetry: widget.telemetry,
              isLiquid: isLiquid,
            ),
            child: Container(
              width: widget.width,
              height: widget.height,
              padding: widget.padding,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    tk.bgElevated.withValues(alpha: isLiquid ? 0.42 : 0.62),
                    tk.bgBase.withValues(alpha: isLiquid ? 0.56 : 0.72),
                  ],
                ),
                borderRadius: radius,
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

class _SpecularRimAndRefractionPainter extends CustomPainter {
  final double borderRadius;
  final Color accent;
  final FragmentProgram? program;
  final TelemetryNotifier? telemetry;
  final bool isLiquid;

  _SpecularRimAndRefractionPainter({
    required this.borderRadius,
    required this.accent,
    required this.program,
    required this.telemetry,
    required this.isLiquid,
  }) : super(repaint: telemetry);

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(borderRadius));

    // 1. Custom GLSL edge refraction pass (when Liquid Glass + shader loaded)
    if (isLiquid && program != null) {
      final shader = program!.fragmentShader();
      final t = telemetry?.position ?? 0.0;
      final bass = telemetry?.bass ?? 0.0;
      shader.setFloat(0, size.width);
      shader.setFloat(1, size.height);
      shader.setFloat(2, borderRadius);
      shader.setFloat(3, t);
      shader.setFloat(4, bass);
      shader.setFloat(5, accent.r);
      shader.setFloat(6, accent.g);
      shader.setFloat(7, accent.b);
      shader.setFloat(8, accent.a);
      canvas.drawRRect(rrect, Paint()..shader = shader);
    }

    // 2. 1px Directional Specular Rim Border (top-left bright -> bottom-right subtle)
    final rimRect = rect.deflate(0.5);
    final rimRRect = RRect.fromRectAndRadius(
      rimRect,
      Radius.circular((borderRadius - 0.5).clamp(0.0, 100.0)),
    );
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Colors.white.withValues(alpha: isLiquid ? 0.34 : 0.22),
          accent.withValues(alpha: isLiquid ? 0.18 : 0.08),
          Colors.white.withValues(alpha: 0.06),
        ],
        stops: const [0.0, 0.45, 1.0],
      ).createShader(rect);
    canvas.drawRRect(rimRRect, rimPaint);
  }

  @override
  bool shouldRepaint(covariant _SpecularRimAndRefractionPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.accent != accent ||
      oldDelegate.program != program ||
      oldDelegate.isLiquid != isLiquid;
}
