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

/// Extracts 3 dark-adapted dominant palette colors from album art for drifting backgrounds.
Future<List<Color>> extractAmbientPalette(Uint8List bytes) async {
  const fallback = [
    Color(0xFF5D1709),
    Color(0xFF9C2C0C),
    Color(0xFF1E0B07),
  ];
  try {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromList(bytes, completer.complete);
    final image = await completer.future;
    final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    if (byteData == null) return fallback;

    final data = byteData.buffer.asUint8List();
    final totalPixels = data.length ~/ 4;
    final stride = (totalPixels ~/ 300).clamp(1, 96);

    final buckets = <int, (int count, int r, int g, int b)>{};
    for (int px = 0; px < totalPixels; px += stride) {
      final i = px * 4;
      final a = data[i + 3];
      if (a < 180) continue;
      final r = data[i];
      final g = data[i + 1];
      final b = data[i + 2];
      // Quantize to 4-bit per channel bucket
      final key = ((r >> 5) << 6) | ((g >> 5) << 3) | (b >> 5);
      final prev = buckets[key];
      buckets[key] = prev == null ? (1, r, g, b) : (prev.$1 + 1, prev.$2 + r, prev.$3 + g, prev.$4 + b);
    }
    if (buckets.isEmpty) return fallback;

    final sorted = buckets.values.toList()
      ..sort((a, b) => b.$1.compareTo(a.$1));

    final picked = <Color>[];
    for (final entry in sorted) {
      final c = Color.fromARGB(
        255,
        (entry.$2 ~/ entry.$1).clamp(0, 255),
        (entry.$3 ~/ entry.$1).clamp(0, 255),
        (entry.$4 ~/ entry.$1).clamp(0, 255),
      );
      final hsl = HSLColor.fromColor(c);
      if (hsl.lightness < 0.08 && picked.isNotEmpty) continue;
      final tinted = hsl
          .withSaturation(hsl.saturation.clamp(0.35, 0.85))
          .withLightness(hsl.lightness.clamp(0.14, 0.36))
          .toColor();
      final distinct = picked.every((p) =>
          (p.r - tinted.r).abs() + (p.g - tinted.g).abs() + (p.b - tinted.b).abs() > 0.16);
      if (distinct || picked.isEmpty) {
        picked.add(tinted);
        if (picked.length == 3) break;
      }
    }
    while (picked.length < 3) {
      final base = HSLColor.fromColor(picked.first);
      picked.add(base
          .withLightness((base.lightness * (picked.length == 1 ? 1.35 : 0.45)).clamp(0.06, 0.42))
          .toColor());
    }
    return picked;
  } catch (_) {
    return fallback;
  }
}
