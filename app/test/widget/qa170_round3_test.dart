import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/services/assistant_context_coordinator.dart';
import 'package:vinfast_battery/core/utils/start_soc_freshness.dart';
import 'package:vinfast_battery/core/widgets/floating_battery_bot.dart';
import 'package:vinfast_battery/data/models/personal_charging_profile.dart';
import 'package:vinfast_battery/features/battery_monitor/battery_health_screen.dart';
import 'package:vinfast_battery/features/charge_monitor/charge_monitor_screen.dart';

Future<double> _botRight(WidgetTester tester, double scale) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        assistantContextCoordinatorProvider.overrideWith(
          (ref) => AssistantContextCoordinator(),
        ),
      ],
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(360, 800),
            textScaler: TextScaler.linear(scale),
          ),
          child: const Scaffold(body: Stack(children: [FloatingBatteryBot()])),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  final positioned = tester.widget<AnimatedPositioned>(
    find.byType(AnimatedPositioned).first,
  );
  return positioned.right!;
}

void main() {
  testWidgets('R-09: the bot is tucked into the edge at every text size', (
    tester,
  ) async {
    // QA 171 C2: tucked at ×1.0 as well.
    expect(await _botRight(tester, 1.0), lessThan(0));
    expect(await _botRight(tester, 1.3), lessThan(0));
    expect(await _botRight(tester, 2.0), lessThan(0));
    // Still a button the owner can reach.
    expect(find.byTooltip('Mở Pinova Bot'), findsOneWidget);
  });

  test('R-56: a missing consent flag is "allowed" everywhere', () {
    expect(BatteryHealth.fromMap(const {}).consentEnabled, isTrue);
    expect(
      BatteryHealth.fromMap(const {'consentEnabled': false}).consentEnabled,
      isFalse,
    );
    expect(
      ChargeMonitorView.fromMap(const {
        'status': {'learningAllowed': false},
      }).learningAllowed,
      isFalse,
    );
    expect(ChargeMonitorView.fromMap(const {}).learningAllowed, isTrue);
    expect(
      PersonalChargingProfile.fromJson(const {
        'vehicleId': 'v1',
      }).consentEnabled,
      isTrue,
    );
  });

  test('R-45: the stale-% note is one short sentence', () {
    final note = StartSocFreshness.staleNote(
      DateTime(2026, 11, 26, 7),
      'manual',
      DateTime(2026, 11, 26, 10),
    );
    expect(
      note,
      'Số này lưu từ 3 giờ trước. Xe đã chạy thì đọc lại trên '
      'đồng hồ xe.',
    );
  });
}
