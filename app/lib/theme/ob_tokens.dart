import 'package:flutter/material.dart';

class ObTokens {
  final Color bgBase;
  final Color bgElevated;
  final Color bgSurface;
  final Color borderSubtle;
  final Color textPrimary;
  final Color textSecondary;
  final Color accent;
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
    this.reduceEffects = false,
    this.reduceMotion = false,
  });

  static const SpringDescription snappySpring = SpringDescription(
    mass: 1.0,
    stiffness: 420.0,
    damping: 32.0,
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
