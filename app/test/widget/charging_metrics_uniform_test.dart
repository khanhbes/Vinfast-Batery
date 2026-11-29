import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/features/ai/widgets/active_charging_card_v2.dart';

/// 29/11/2026: "0.00 kWh" was scaled down next to "432 W" (FittedBox). Every
/// tile's number is now the same size; the row drops to two tiles when the
/// widest one would not fit. 320 and 412 dp, text ×1 and ×2.
Widget _card(double scale) => MaterialApp(
  theme: LuxeTheme.data(),
  builder: (context, page) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
    child: page!,
  ),
  home: Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: ActiveChargingCardV2(
        currentPercent: 11,
        targetPercent: 100,
        estimatedSoc: 11,
        remaining: const Duration(hours: 5, minutes: 33),
        completionTime: '03:09',
        countdownLabel: 'Đầy khoảng',
        sessionEnergyWh: 0,
        powerW: 432,
        powerMeasured: true,
        voltageV: 230,
        currentA: 2.58,
        temperatureC: 36,
        timerVerified: true,
        onStop: () {},
      ),
    ),
  ),
);

void main() {
  for (final width in [320.0, 412.0]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('tiles share one size at $width dp ×$scale', (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 1600));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(_card(scale));
        final values = ['432 W', '230 V', '2.58 A', '0.00 kWh'];
        final tops = <double>{};
        for (final value in values) {
          final finder = find.text(value);
          expect(finder, findsOneWidget, reason: value);
          final rich = tester.widget<Text>(finder).textSpan! as TextSpan;
          final number = rich.children!.first as TextSpan;
          expect(number.style!.fontSize, 17);
          // Never shrunk to fit: the reader's text size holds.
          expect(
            find.ancestor(of: finder, matching: find.byType(FittedBox)),
            findsNothing,
          );
          tops.add(tester.getTopLeft(finder).dy);
        }
        // Whole rows: four in one, or two and two.
        expect(tops.length, anyOf(1, 2));
        expect(find.text('Đầy khoảng 03:09'), findsOneWidget);
        expect(find.text('Ổ đã hẹn tắt'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
