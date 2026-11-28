import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';

/// Extracts a vibrant dynamic accent color from album art bytes without blocking the UI.
Future<Color?> extractAccentColor(Uint8List bytes) async {
  try {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromList(bytes, completer.complete);
    final image = await completer.future;
    final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    if (byteData == null) return null;

    final data = byteData.buffer.asUint8List();
    double bestScore = -1.0;
    Color? bestColor;

    // Sample stride to keep extraction under ~1ms even for 512px covers
    final totalPixels = data.length ~/ 4;
    final stride = (totalPixels ~/ 400).clamp(1, 64);

    for (int px = 0; px < totalPixels; px += stride) {
      final i = px * 4;
      final r = data[i];
      final g = data[i + 1];
      final b = data[i + 2];
      final a = data[i + 3];
      if (a < 180) continue;

      final hsl = HSLColor.fromColor(Color.fromARGB(255, r, g, b));
      // Favor saturated, mid-lightness hues (avoid muddy darks and washed-out whites)
      if (hsl.lightness < 0.22 || hsl.lightness > 0.80) continue;
      final score = hsl.saturation * 2.0 + (1.0 - (hsl.lightness - 0.52).abs());
      if (score > bestScore) {
        bestScore = score;
        bestColor = hsl
            .withSaturation(hsl.saturation.clamp(0.55, 0.92))
            .withLightness(hsl.lightness.clamp(0.48, 0.66))
            .toColor();
      }
    }
    return bestColor;
  } catch (_) {
    return null;
  }
}
