import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/services/dev_view.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/data/models/charge_report.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/data/models/smart_charging_session.dart';
import 'package:vinfast_battery/features/ai/widgets/active_charging_card_v2.dart';
import 'package:vinfast_battery/features/ai/widgets/charge_process_section.dart';

/// QA 167 (owner's choice): anomalies while charging for every plan, the
/// process and the score for Pro/Ultra; shadow warnings only in develop mode.
Map<String, dynamic> _report({bool full = true}) => {
  'level': 'warning',
  'full': full,
  'shadow': false,
  'events': [
    {
      'kind': 'power_low',
      'level': 'warning',
      'message': 'Công suất sạc 405 W, thấp hơn mức thường của xe (448 W).',
      'observed': 405,
      'expected': 448,
      'shadow': false,
      'action': 'notified',
      'startedAt': 1800000000,
    },
    {
      'kind': 'voltage',
      'level': 'warning',
      'message': 'Điện áp 196 V, ngoài vùng khuyến nghị 200–250 V.',
      'shadow': true,
      'action': 'none',
    },
  ],
  if (full) ...{
    'phases': [
      {'phase': 'startup', 'start': 1800000000, 'minutes': 0.5},
      {
        'phase': 'steady',
        'start': 1800000030,
        'minutes': 180,
        'energyWh': 1344,
      },
      {'phase': 'taper', 'start': 1800010830, 'minutes': 6.5, 'energyWh': 22},
    ],
    'components': {
      'normal': 92,
      'habits': 85,
      'efficiency': null,
      'monitoring': 97,
    },
    'score': {'score': 70, 'label': 'Khá', 'cap': 70},
  },
};

Future<void> _pump(WidgetTester tester, Widget child, double scale) async {
  await tester.binding.setSurfaceSize(Size(320, scale == 1 ? 2400 : 4800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: LuxeTheme.data(),
        builder: (context, page) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: page!,
        ),
        home: Scaffold(body: SingleChildScrollView(child: child)),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  tearDown(() => DevView.instance.debugSet(unlocked: false, on: false));

  test('the report parses events, phases and the capped score', () {
    final report = ChargeReport.fromMap(_report());
    expect(report.full, isTrue);
    expect(report.score, 70);
    expect(report.components['efficiency'], isNull);
    expect(report.phases.map((p) => p.label), contains('Sạc ổn định'));
    expect(report.events.where((e) => e.isLive).length, 1);
  });

  test('the worst live event skips shadow ones and prefers alarms', () {
    final events = ChargeAnomalyEvent.listFrom([
      {'kind': 'a', 'level': 'warning', 'message': 'a'},
      {'kind': 'b', 'level': 'alarm', 'message': 'b', 'shadow': true},
      {'kind': 'c', 'level': 'alarm', 'message': 'c', 'action': 'cut'},
    ]);
    final worst = ChargeAnomalyEvent.worst(events)!;
    expect(worst.kind, 'c');
    expect(worst.cut, isTrue);
    expect(ChargeAnomalyEvent.worst(events.take(2).skip(1)), isNull);
  });

  test('a session carries its anomalies; the new stop reason has a label', () {
    final session = SmartChargingSession.fromJson({
      'session_id': 's',
      'vehicle_id': 'v',
      'version': 3,
      'created_at': '2026-11-19T08:00:00Z',
      'updated_at': '2026-11-19T09:00:00Z',
      'ai_stop_at': '2026-11-19T11:00:00Z',
      'hard_deadline_at': '2026-11-19T15:00:00Z',
      'effective_stop_at': '2026-11-19T11:00:00Z',
      'absolute_safety_stop_at': '2026-11-19T15:00:00Z',
      'state': 'interrupted',
      'strategy': 'target_soc',
      'stop_reason': 'anomaly_cutoff',
      'start_soc': 20,
      'target_soc': 80,
      'anomaly_events': [
        {
          'kind': 'power_high',
          'level': 'alarm',
          'message': 'x',
          'action': 'cut',
        },
      ],
    });
    expect(session.anomalyEvents.single.offersRelearn, isTrue);
    expect(
      ChargingStopReason.anomalyCutoff.label,
      'Ngắt vì bất thường khi sạc',
    );
    expect(PremiumFeature.chargeReport.id, 'charge_report');
    expect(PremiumFeature.chargeReport.tier, PlanTier.pro);
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('process section at 320 dp ×$scale', (tester) async {
      await _pump(
        tester,
        ChargeProcessSection(
          sessionId: 's',
          vehicleId: 'v',
          loader: (_) async => ChargeReport.fromMap(_report()),
        ),
        scale,
      );
      expect(find.text('Quá trình sạc'), findsOneWidget);
      expect(find.textContaining('405 W'), findsOneWidget);
      expect(find.textContaining('196 V'), findsNothing); // shadow
      expect(find.text('70'), findsOneWidget);
      expect(find.text('Sạc ổn định'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('live anomaly line at 320 dp ×$scale', (tester) async {
      await _pump(
        tester,
        ChargeAnomalyLine(
          event: ChargeAnomalyEvent.listFrom([
            {
              'kind': 'temperature_rise',
              'level': 'alarm',
              'action': 'cut',
              'message':
                  'Ổ cắm nóng lên 24 °C so với lúc bắt đầu, nhiều hơn mức thường (12 °C).',
            },
          ]).single,
        ),
        scale,
      );
      expect(find.text('Đã ngắt sạc vì bất thường'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('develop mode lists shadow warnings', (tester) async {
    DevView.instance.debugSet(unlocked: true, on: true);
    await _pump(
      tester,
      ChargeProcessSection(
        sessionId: 's',
        vehicleId: 'v',
        loader: (_) async => ChargeReport.fromMap(_report()),
      ),
      1,
    );
    expect(find.textContaining('196 V'), findsOneWidget);
    expect(find.text('Chạy ngầm, chưa gửi cho bạn'), findsOneWidget);
  });

  testWidgets('free plans see the anomalies, the score is locked', (
    tester,
  ) async {
    await _pump(
      tester,
      ChargeProcessSection(
        sessionId: 's',
        vehicleId: 'v',
        loader: (_) async => ChargeReport.fromMap(_report(full: false)),
      ),
      1,
    );
    expect(find.textContaining('405 W'), findsOneWidget);
    expect(find.text('Điểm lần sạc và các giai đoạn sạc'), findsOneWidget);
    expect(find.text('70'), findsNothing);
  });

  testWidgets('a cut for power offers learning a new charger', (tester) async {
    await _pump(
      tester,
      ChargeProcessSection(
        sessionId: 's',
        vehicleId: 'v',
        loader: (_) async => ChargeReport.fromMap({
          'level': 'alarm',
          'full': false,
          'events': [
            {
              'kind': 'power_high',
              'level': 'alarm',
              'action': 'cut',
              'message': 'Công suất 620 W, cao hơn mức thường của xe (448 W).',
            },
          ],
        }),
      ),
      1,
    );
    expect(find.text('Tôi đã đổi bộ sạc'), findsOneWidget);
  });
}
