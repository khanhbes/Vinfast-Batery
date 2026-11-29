import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/features/ai/widgets/active_charging_card_v2.dart';
import 'package:vinfast_battery/features/ai/widgets/charge_edit_controls.dart';
import 'package:vinfast_battery/features/ai/widgets/timed_charging_section_v2.dart';

Widget _card({required double powerW, required bool measured}) => MaterialApp(
  theme: LuxeTheme.data(),
  home: Scaffold(
    body: SingleChildScrollView(
      child: ActiveChargingCardV2(
        currentPercent: 100,
        targetPercent: 100,
        estimatedSoc: 100,
        remaining: const Duration(minutes: 20),
        completionTime: '10:30',
        sessionEnergyWh: 430,
        powerW: powerW,
        powerMeasured: measured,
        voltageV: 231,
        currentA: 0.04,
        temperatureC: 31,
        timerVerified: true,
        onStop: () {},
      ),
    ),
  ),
);

void main() {
  testWidgets('R-44: a plug drawing 4 W says the bike takes no power', (
    tester,
  ) async {
    await tester.pumpWidget(_card(powerW: 4, measured: true));
    expect(find.text('XE CHƯA NHẬN ĐIỆN'), findsOneWidget);
    expect(find.text('ĐANG SẠC'), findsNothing);
    // R-24: kWh with 2 decimals, as in History.
    expect(find.text('0.43 kWh'), findsOneWidget);
  });

  testWidgets('R-44: no reading yet is not "no power"', (tester) async {
    await tester.pumpWidget(_card(powerW: 0, measured: false));
    expect(find.text('ĐANG SẠC'), findsOneWidget);
    await tester.pumpWidget(_card(powerW: 420, measured: true));
    expect(find.text('ĐANG SẠC'), findsOneWidget);
  });

  testWidgets('R-43: − stops at the soonest valid end, never under 5 min', (
    tester,
  ) async {
    // Half a minute past: rounding down used to leave 4 min 30 s.
    final now = DateTime(2026, 11, 26, 7, 0, 30);
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: TimedChargingSectionV2(
              onStart: (_, _) async {},
              onOff: () {},
              readyForControl: true,
              clock: () => now,
            ),
          ),
        ),
      ),
    );
    final minus = find.byKey(const ValueKey('timed-end-minus'));
    for (var i = 0; i < 12; i++) {
      await tester.tap(minus);
      await tester.pump();
    }
    expect(find.text('07:10'), findsOneWidget);
    expect(find.textContaining('ít nhất 5 phút'), findsNothing);
    expect(tester.widget<ChargeStepButton>(minus).onTap, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a full battery is "đang đầy", not "đầy khoảng <now>"', (
    tester,
  ) async {
    final now = DateTime(2026, 11, 29, 14, 33);
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: TimedChargingSectionV2(
              onStart: (_, _) async {},
              onOff: () {},
              readyForControl: true,
              clock: () => now,
              estimate: (_) => const TimedChargeEstimate(
                endSoc: 100,
                fullAfter: Duration.zero,
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.textContaining('Pin đang đầy'), findsOneWidget);
    expect(find.textContaining('Pin đầy khoảng'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
