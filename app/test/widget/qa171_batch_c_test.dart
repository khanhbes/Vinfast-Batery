import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/services/assistant_context_coordinator.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/theme/plan_style.dart';
import 'package:vinfast_battery/core/widgets/floating_battery_bot.dart';
import 'package:vinfast_battery/core/widgets/luxe_kit.dart';
import 'package:vinfast_battery/core/widgets/luxe_skeleton.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/features/battery_monitor/charge_habits_screen.dart';
import 'package:vinfast_battery/features/home/widgets/dashboard_style_heroes.dart';

/// QA 171 batch C (C2, C8, C10, C11, C13, C14, C16).
Widget _app(
  Widget child, {
  PlanTier tier = PlanTier.free,
  double width = 412,
}) => MaterialApp(
  theme: LuxeTheme.data(tier: tier),
  home: Scaffold(
    body: Center(
      child: SizedBox(width: width, child: child),
    ),
  ),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('C2 the Pinova Bot button', () {
    Widget host() => ProviderScope(
      child: MaterialApp(
        theme: LuxeTheme.data(),
        home: const Scaffold(body: Stack(children: [FloatingBatteryBot()])),
      ),
    );

    testWidgets('tucked with no bubble: 28 dp visible', (tester) async {
      await tester.pumpWidget(host());
      await tester.pump(const Duration(milliseconds: 400));
      final positioned = tester.widget<AnimatedPositioned>(
        find.byType(AnimatedPositioned).first,
      );
      final scale = tester.widget<AnimatedScale>(
        find.byType(AnimatedScale).last,
      );
      expect(positioned.right, FloatingBatteryBot.dockedRight);
      expect(scale.scale, 0.86);
      final visible = 56 + positioned.right! - 56 * (1 - scale.scale) / 2;
      expect(visible, closeTo(28, 0.5));
      expect(56 * scale.scale, closeTo(48, 0.5));
    });

    testWidgets('open while it speaks a bubble', (tester) async {
      await tester.pumpWidget(host());
      final container = ProviderScope.containerOf(
        tester.element(find.byType(FloatingBatteryBot)),
      );
      container
          .read(assistantContextCoordinatorProvider)
          .showBubble('Xin chào');
      await tester.pump(const Duration(milliseconds: 400));
      final positioned = tester.widget<AnimatedPositioned>(
        find.byType(AnimatedPositioned).first,
      );
      expect(positioned.right, 16);
      expect(
        tester.widget<AnimatedScale>(find.byType(AnimatedScale).last).scale,
        1.0,
      );
      container.read(assistantContextCoordinatorProvider).dismissBubble();
      await tester.pump(const Duration(seconds: 1));
    });
  });

  testWidgets('C8 skeleton blocks take the plan glass', (tester) async {
    List<Color> blockColors() => tester
        .widgetList<Container>(find.byType(Container))
        .map((c) => c.decoration)
        .whereType<BoxDecoration>()
        .where((d) => d.gradient is LinearGradient && d.border != null)
        .map((d) => (d.gradient! as LinearGradient).colors.first)
        .toList();
    await tester.pumpWidget(
      _app(const LuxeSkeleton.list(), tier: PlanTier.free),
    );
    final free = blockColors();
    await tester.pumpWidget(
      _app(const LuxeSkeleton.list(), tier: PlanTier.ultra),
    );
    await tester.pump(const Duration(seconds: 1));
    final ultra = blockColors();
    expect(free, isNotEmpty);
    expect(free.first, PlanStyle.free.glassColors.first);
    expect(ultra.first, PlanStyle.ultra.glassColors.first);
    expect(free.first, isNot(ultra.first));
  });

  for (final tier in PlanTier.values) {
    testWidgets('C10 extended button takes the plan gradient (${tier.id})', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          Align(
            child: LuxeExtendedFab(onPressed: () {}, label: 'Thêm mốc'),
          ),
          tier: tier,
        ),
      );
      final gradients = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((b) => b.decoration)
          .whereType<BoxDecoration>()
          .map((d) => d.gradient)
          .whereType<LinearGradient>()
          .map((g) => g.colors);
      expect(gradients, contains(PlanStyle.forTier(tier).accentColors));
      expect(
        tester.widget<Text>(find.text('Thêm mốc')).style!.color,
        PlanColors.ink,
      );
    });
  }

  testWidgets('C11 two stat tiles of a row are as tall as the taller', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(412, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chargeAssessmentProvider('v1').overrideWith(
            (ref) async => ChargeAssessment.fromMap({
              'sessions': 11,
              'enough': true,
              'minSessions': 3,
              'full': true,
              'score': 70,
              'grade': 'fair',
              'stats': {
                'perWeek': 1.4,
                'avgStartPct': 8,
                'avgEndPct': 100,
                'equivalentCycles': 10.1,
                'fullShare': 1.0,
                'lowStartShare': 1.0,
                'nightShare': 0.0,
                'kWh': 9.9,
              },
              'comments': const [],
              'suggestions': const [],
            }),
          ),
        ],
        child: MaterialApp(
          theme: LuxeTheme.data(),
          home: const ChargeHabitsScreen(vehicleId: 'v1'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1500));
    final left = tester.getSize(
      find.byKey(const ValueKey('habits-stat-perWeek')),
    );
    final right = tester.getSize(
      find.byKey(const ValueKey('habits-stat-avgStartPct')),
    );
    expect(left.height, right.height);
    final tall = tester.getTopLeft(
      find.byKey(const ValueKey('habits-stat-perWeek')),
    );
    expect(
      tester
          .getTopLeft(find.byKey(const ValueKey('habits-stat-avgStartPct')))
          .dy,
      tall.dy,
    );
  });

  testWidgets('C13 the fifth tile of "Gọn" takes the whole row', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        CompactMetricsHero(
          vehicle: VehicleModel(
            vehicleId: 'car',
            vehicleName: 'VinFast Feliz',
            ownerUid: 'u1',
            currentOdo: 5019,
            currentBattery: 31,
          ),
        ),
      ),
    );
    double widthOf(String label) => tester
        .getSize(
          find
              .ancestor(of: find.text(label), matching: find.byType(SizedBox))
              .first,
        )
        .width;
    expect(widthOf('Cập nhật pin'), greaterThan(widthOf('ODO') * 1.8));
  });

  testWidgets('C14 the bar names the page once the title scrolled off', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => LuxeScaffold(
              scrollTitle: 'Lộ trình',
              body: ListView(
                children: [
                  for (var i = 0; i < 40; i++)
                    SizedBox(height: 80, child: Text('dòng $i')),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Lộ trình'), findsOneWidget);
    expect(
      File(
        'lib/features/trip_planner/trip_planner_screen.dart',
      ).readAsStringSync(),
      contains("scrollTitle: 'Lộ trình'"),
    );
  });

  test('C16 the payment rows keep the value at the right edge', () {
    final source = File(
      'lib/features/premium/payment_sheet.dart',
    ).readAsStringSync();
    expect(source, contains('maxWidth: box.maxWidth * 0.55'));
    expect(
      source,
      isNot(contains('Flexible(\n          child: Text(\n            value,')),
    );
  });
}
