import 'package:flutter/material.dart';

enum SurfaceMode {
  solidDark,
  frostedBlur,
  liquidGlass,
}

class ObTokens {
  final Color bgBase;
  final Color bgElevated;
  final Color bgSurface;
  final Color borderSubtle;
  final Color textPrimary;
  final Color textSecondary;
  final Color accent;
  final SurfaceMode surfaceMode;
  final bool reduceEffects;
  final bool reduceMotion;

  const ObTokens({
    this.bgBase = const Color(0xFF070709),
    this.bgElevated = const Color(0xFF0F1015),
    this.bgSurface = const Color(0xFF171921),
    this.borderSubtle = const Color(0x1FFFFFFF),
    this.textPrimary = const Color(0xFFF4F5F8),
    this.textSecondary = const Color(0xFF9399A8),
    this.accent = const Color(0xFF6C8CFF),
    this.surfaceMode = SurfaceMode.liquidGlass,
    this.reduceEffects = false,
    this.reduceMotion = false,
  });

  ObTokens copyWith({
    Color? accent,
    SurfaceMode? surfaceMode,
    bool? reduceEffects,
    bool? reduceMotion,
  }) {
    return ObTokens(
      bgBase: bgBase,
      bgElevated: bgElevated,
      bgSurface: bgSurface,
      borderSubtle: borderSubtle,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      accent: accent ?? this.accent,
      surfaceMode: surfaceMode ?? this.surfaceMode,
      reduceEffects: reduceEffects ?? this.reduceEffects,
      reduceMotion: reduceMotion ?? this.reduceMotion,
    );
  }

  static const SpringDescription snappySpring = SpringDescription(
    mass: 1.0,
    stiffness: 460.0,
    damping: 30.0,
  );

  static const SpringDescription gentleSpring = SpringDescription(
    mass: 1.0,
    stiffness: 260.0,
    damping: 26.0,
  );

  static const Curve smoothCurve = Curves.easeOutCubic;

  ThemeData toThemeData() {
    return ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: bgBase,
      colorScheme: ColorScheme.dark(
        primary: accent,
        surface: bgElevated,
        onSurface: textPrimary,
      ),
      fontFamily: 'Segoe UI',
      useMaterial3: true,
    );
  }
}
