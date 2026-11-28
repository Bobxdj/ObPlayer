import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obplayer/ffi/obplayer_ffi.dart';
import 'package:obplayer/theme/ob_tokens.dart';
import 'package:obplayer/widgets/spectrum_bar.dart';

void main() {
  testWidgets('SpectrumBar renders with TelemetryNotifier', (tester) async {
    final telemetry = TelemetryNotifier();
    const tokens = ObTokens();
    await tester.pumpWidget(
      MaterialApp(
        theme: tokens.toThemeData(),
        home: Scaffold(
          body: SpectrumBar(telemetry: telemetry, tokens: tokens),
        ),
      ),
    );
    expect(find.byType(SpectrumBar), findsOneWidget);
  });
}
