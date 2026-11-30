import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/features/auth/onboarding_chat_screen.dart';
import 'package:vinfast_battery/features/battery_monitor/charge_habits_screen.dart';
import 'package:vinfast_battery/features/smart_charging/night_nudge.dart';
import 'package:vinfast_battery/features/smart_charging/shelly_needed.dart';

/// QA 171 Đợt D (wording and consistency) and Đợt E (data).
String _src(String path) => File(path).readAsStringSync();

Map<String, dynamic> _habits(int startHour) => {
  'sessions': 11,
  'enough': true,
  'minSessions': 3,
  'full': true,
  'score': 70,
  'grade': 'fair',
  'stats': {
    'perWeek': 1.4,
    'avgStartPct': 30,
    'avgEndPct': 85,
    'avgDepthPct': 55,
    'equivalentCycles': 3.1,
    'fullShare': 0.1,
    'lowStartShare': 0.0,
    'nightShare': 0.5,
    'kWh': 9.9,
    'confirmedShare': 1.0,
  },
  'comments': const [],
  'suggestions': const [],
  'charts': {
    'weekdayHour': [
      for (var d = 0; d < 7; d++) [for (var h = 0; h < 24; h++) 0],
    ],
    'startPct': [0, 0, 0, 11, 0, 0, 0, 0, 0, 0],
    'endPct': [0, 0, 0, 0, 0, 0, 0, 0, 11, 0],
    'weeklyKWh': const [],
  },
  'schedule': {
    'startHour': startHour,
    'weekdays': [0, 2, 4],
    'typicalStartPct': 30,
    'targetPct': 85,
    'estimatedMinutes': 180,
  },
};

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('D1 terms', () {
    test('no LFP, CSV, relay or SOC in what the owner reads', () {
      expect(
        _src('lib/data/models/vehicle_model.dart'),
        contains('Pin lithium sắt'),
      );
      expect(
        _src('lib/data/models/vehicle_model.dart'),
        contains("DevView.instance.on ? 'Pin lithium LFP'"),
      );
      expect(
        _src('lib/features/ai/smart_charge_history_screen.dart'),
        isNot(contains('Xuất CSV')),
      );
      expect(
        _src('lib/features/settings/personal_ai_settings_screen.dart'),
        isNot(contains("title: 'Nhập file chuyến đi (CSV)'")),
      );
      final connect = _src(
        'lib/features/smart_charging/shelly_connect_screen.dart',
      );
      for (final phrase in ['đóng relay', 'ngắt relay', 'kiểm tra relay']) {
        expect(connect, isNot(contains(phrase)));
      }
      expect(
        _src('lib/features/ai/widgets/session_soc_summary.dart'),
        isNot(contains("'• Số đo SOC")),
      );
    });

    test(
      'the vehicle card and the spec rows print the chemistry through the helper',
      () {
        final garage = _src('lib/features/settings/vehicle_garage_screen.dart');
        expect(garage, contains('batteryChemistryLabel(batteryType)'));
        expect(garage, isNot(contains('?batteryType,')));
        expect(
          _src('lib/features/settings/catalog_spec_rows.dart'),
          contains('batteryChemistryLabel(chemistry)'),
        );
      },
    );

    test('one name for a session stopped before its target', () {
      final widgets = _src('lib/features/ai/widgets/history_luxe_widgets.dart');
      expect(
        widgets,
        contains("ChargingSessionState.cancelled => ('Dừng sớm'"),
      );
      expect(
        widgets,
        contains("ChargingSessionState.interrupted => ('Dừng sớm'"),
      );
      expect(widgets, isNot(contains("'Đã dừng'")));
      expect(widgets, isNot(contains("'Gián đoạn'")));
    });
  });

  group('D2 one sentence for how many charges are needed', () {
    test('the template', () {
      expect(chargesNeeded(3, 1), 'Cần 3 lần sạc qua ổ Shelly · đã có 1');
    });

    test('used where the plan lists them', () {
      expect(
        _src('lib/features/battery_monitor/charge_habits_screen.dart'),
        contains('chargesNeeded(a.minSessions, a.sessions)'),
      );
      final monitor = _src(
        'lib/features/charge_monitor/charge_monitor_screen.dart',
      );
      expect('chargesNeeded('.allMatches(monitor).length, 2);
      expect(
        _src('lib/features/settings/personal_ai_settings_screen.dart'),
        contains('chargesNeeded(status.required'),
      );
    });
  });

  group('D3 night is 21:00 to 06:00', () {
    test('the window', () {
      expect((NightNudge.nightStartHour, NightNudge.nightEndHour), (21, 6));
      expect(NightNudge.isNightHour(20), isFalse);
      expect(NightNudge.isNightHour(21), isTrue);
      expect(NightNudge.isNightHour(5), isTrue);
      expect(NightNudge.isNightHour(6), isFalse);
    });

    for (final (hour, shown) in [
      (20, false),
      (21, true),
      (5, true),
      (6, false),
    ]) {
      testWidgets('"Áp dụng vào Sạc đêm" for a habit at $hour:00 is $shown', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(412, 3000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              chargeAssessmentProvider('v1').overrideWith(
                (ref) async => ChargeAssessment.fromMap(_habits(hour)),
              ),
            ],
            child: MaterialApp(
              theme: LuxeTheme.data(),
              home: const ChargeHabitsScreen(vehicleId: 'v1'),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 1500));
        expect(
          find.byKey(const ValueKey('habits-apply-night')),
          shown ? findsOneWidget : findsNothing,
        );
      });
    }
  });

  group('D4 sentences', () {
    test('N-07 the push notice needs a plug, N-10 one duration format', () {
      final control = _src(
        'lib/features/ai/smart_charging_control_screen.dart',
      );
      expect(
        RegExp(
          r"ShellyNeeded\(\s*what: 'Sạc AI',\s*quiet: true,\s*child: PushOffNotice\(\),?\s*\)",
        ).hasMatch(control),
        isTrue,
      );
      expect(
        control,
        contains("'\${formatChargeDuration(duration)}? Ổ Shelly"),
      );
    });

    testWidgets('N-08 "Lộ trình" only when the plan has it', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: LuxeTheme.data(),
          home: const Scaffold(body: ShellyNeededLine(what: 'Lịch sử sạc')),
        ),
      );
      expect(find.textContaining('Lộ trình'), findsOneWidget);
      expect(
        Entitlement.fromMap({
          'tier': 'free',
          'features': {'trip_estimate': false},
        }).allows(PremiumFeature.tripEstimate),
        isFalse,
      );
      expect(
        _src('lib/features/smart_charging/shelly_needed.dart'),
        contains("_hasTripPlanner(context) ? 'Lộ trình, ' : ''"),
      );
    });

    test('N-12 the last check names what the percent is of', () {
      expect(
        _src('lib/features/battery_monitor/battery_health_screen.dart'),
        contains('% dung lượng danh định'),
      );
    });
  });

  group('D5 to D8', () {
    test('D5 the three ways in and one name for the code', () {
      final connect = _src(
        'lib/features/smart_charging/shelly_connect_screen.dart',
      );
      for (final label in ['Cùng Wi-Fi', 'Tài khoản Shelly', 'Mã kết nối']) {
        expect(connect, contains("'$label'"));
      }
      expect(connect, isNot(contains('Mã Admin')));
      expect(connect, isNot(contains('Cloud Auth Key')));
      expect(
        connect,
        contains('Cài đặt → Cài đặt người dùng → Authorization cloud key'),
      );
    });

    test('D6 a plan a code activated says so', () {
      expect(
        Entitlement.fromMap({
          'tier': 'pro',
          'status': 'active',
          'source': 'promo',
        }).source,
        'promo',
      );
      expect(
        _src('lib/features/premium/premium_screen.dart'),
        contains('Đã kích hoạt bằng mã ưu đãi · dùng đến'),
      );
    });

    test('D7 the overview row is hidden while the first reading is asked', () {
      expect(
        _src('lib/features/home/home_screen.dart'),
        contains('vehicleAsync.valueOrNull?.hasBatteryData == false'),
      );
    });

    test('D8 the test is the primary button, the assessment a link', () {
      final health = _src(
        'lib/features/battery_monitor/battery_health_screen.dart',
      );
      expect(
        RegExp(
          r"TextButton\.icon\(\s*key: const ValueKey\('health-assessment'\)",
        ).hasMatch(health),
        isTrue,
      );
      expect(
        RegExp(
          r"FilledButton\.icon\(\s*key: const ValueKey\('health-test-charge'\)",
        ).hasMatch(health),
        isTrue,
      );
    });
  });

  group('E1 maintenance by vehicle', () {
    test('the query has the vehicle filter and the reminder is stored', () {
      final repo = _src('lib/data/repositories/maintenance_repository.dart');
      expect(repo, contains(".where('vehicleId', isEqualTo: vehicleId)"));
      expect(repo, contains('reminderSentAt'));
      expect(repo, isNot(contains("doc.data()['vehicleId'] == vehicleId")));
      expect(
        _src('lib/data/services/maintenance_reminder_service.dart'),
        contains('markReminderSent'),
      );
    });
  });

  group('E3 editing from the summary', () {
    test('a step opened from the summary returns to it', () {
      final edit = OnboardingSummaryEdit();
      expect(edit.redirect(5, 6), 6, reason: 'not editing');
      edit.begin();
      expect(edit.redirect(5, 6), 8);
      expect(edit.editing, isFalse);
      edit.begin();
      expect(edit.redirect(1, 2), 2, reason: 'model then details');
      expect(edit.redirect(2, 3), 8);
    });

    testWidgets('each summary line is a 48 dp "Sửa <nhãn>" button', (
      tester,
    ) async {
      var edited = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: LuxeTheme.data(),
          home: Scaffold(
            body: OnboardingSummaryRow(
              label: 'Biển số',
              value: '59X1-123.45',
              missing: false,
              onEdit: () => edited++,
            ),
          ),
        ),
      );
      expect(
        tester.getSize(find.byType(OnboardingSummaryRow)).height,
        greaterThanOrEqualTo(48),
      );
      expect(find.bySemanticsLabel('Sửa Biển số'), findsOneWidget);
      await tester.tap(find.byType(OnboardingSummaryRow));
      expect(edited, 1);
    });
  });
}
