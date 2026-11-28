import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obplayer/ffi/obplayer_ffi.dart';
import 'package:obplayer/theme/ob_tokens.dart';
import 'package:obplayer/widgets/liquid_glass_surface.dart';
import 'package:obplayer/widgets/spectrum_bar.dart';
import 'package:obplayer/widgets/spring_button.dart';

void main() {
  testWidgets('SpectrumBar, LiquidGlassSurface, and SpringButton render', (tester) async {
    final telemetry = TelemetryNotifier();
    const tokens = ObTokens();
    await tester.pumpWidget(
      MaterialApp(
        theme: tokens.toThemeData(),
        home: Scaffold(
          body: LiquidGlassSurface(
            tokens: tokens,
            telemetry: telemetry,
            child: SpringButton(
              onPressed: () {},
              child: SpectrumBar(telemetry: telemetry, tokens: tokens),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(SpectrumBar), findsOneWidget);
    expect(find.byType(LiquidGlassSurface), findsOneWidget);
    expect(find.byType(SpringButton), findsOneWidget);
  });
}
