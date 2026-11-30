import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/features/ai/widgets/active_charging_card_v2.dart';

/// QA 171: the "stop not sent" line follows the plug's own cut-off time.
void main() {
  testWidgets('before, at and after the cut-off time', (tester) async {
    final cutoff = DateTime(2026, 11, 30, 14, 40);
    var now = DateTime(2026, 11, 30, 14, 39, 30);
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: ActiveChargingCardV2(
                currentPercent: 63,
                targetPercent: 80,
                estimatedSoc: 63,
                remaining: const Duration(seconds: 30),
                completionTime: '14:40',
                sessionEnergyWh: 96,
                powerW: 412,
                voltageV: 231,
                currentA: 1.8,
                temperatureC: 31,
                timerVerified: true,
                endsOnTimer: true,
                stopUnsentNote:
                    'Chưa gửi được lệnh dừng. Ổ vẫn bật và tự ngắt lúc 14:40.',
                stopUnsentCutoff: cutoff,
                clock: () => now,
                onStop: () {},
              ),
            ),
          ),
        ),
      ),
    );
    final line = find.byKey(const ValueKey('session-stop-unsent'));
    expect(
      tester.widget<Text>(line).data,
      'Chưa gửi được lệnh dừng. Ổ vẫn bật và tự ngắt lúc 14:40.',
    );
    // The card's own timer fires when the time passes; the line switches.
    now = DateTime(2026, 11, 30, 14, 40);
    await tester.pump(const Duration(seconds: 31));
    expect(
      tester.widget<Text>(line).data,
      'Chưa gửi được lệnh dừng. Theo hẹn giờ, ổ đã tự ngắt lúc 14:40. '
      'App sẽ đọc lại ổ khi có mạng.',
    );
    now = DateTime(2026, 11, 30, 14, 41);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.widget<Text>(line).data, contains('ổ đã tự ngắt lúc 14:40'));
    await tester.pumpWidget(const SizedBox());
  });
}
