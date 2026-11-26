import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/models/vehicle_context.dart';
import 'package:vinfast_battery/core/providers/vehicle_context_provider.dart';
import 'package:vinfast_battery/core/services/guide_registry.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/widgets/coach_mark_overlay.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/features/ai/widgets/history_luxe_widgets.dart';
import 'package:vinfast_battery/features/ai/widgets/start_charge_confirmation_sheet.dart';
import 'package:vinfast_battery/features/battery_monitor/charge_habits_screen.dart';
import 'package:vinfast_battery/features/home/widgets/luxe_vehicle_hero.dart';
import 'package:vinfast_battery/features/more/more_screen.dart';
import 'package:vinfast_battery/features/premium/premium_gate.dart';

/// QA 170 group 1: R-23 (small layout breaks), R-08 (text that did not
/// follow the phone's size), R-03 (a page TalkBack read as one block).
Widget _app(Widget child, {double scale = 1, double width = 360}) =>
    MaterialApp(
      theme: LuxeTheme.data(),
      builder: (context, page) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(scale),
          disableAnimations: true,
        ),
        child: page!,
      ),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            child: SingleChildScrollView(child: child),
          ),
        ),
      ),
    );

final _car = VehicleModel(
  vehicleId: 'car',
  ownerUid: 'u',
  vehicleName: 'VinFast Feliz S',
  licensePlate: '1200',
  currentBattery: 60,
  currentOdo: 1200,
);

void main() {
  testWidgets('R-23: the plate sits under the name, which stays on a line', (
    tester,
  ) async {
    // 412 dp: the test font's square glyphs fit the name on one line only
    // when the plate is not beside it.
    await tester.pumpWidget(_app(LuxeVehicleHero(vehicle: _car), width: 412));
    await tester.pump(const Duration(seconds: 2));
    final name = find.text('VinFast Feliz S');
    final plate = find.byKey(const ValueKey('hero-plate'));
    expect(plate, findsOneWidget);
    expect(
      tester.getTopLeft(plate).dy,
      greaterThan(tester.getBottomLeft(name).dy - 1),
    );
    // One line: "S" no longer drops to a second line at 360 dp.
    expect(tester.getSize(name).height, lessThan(24 * 1.15 * 1.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('R-23: no reading yet is "—" alone, without a "%"', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(LuxeVehicleHero(vehicle: _car.copyWith(hasBatteryData: false))),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('—'), findsOneWidget);
    expect(find.text('%'), findsNothing);
    await tester.pumpWidget(_app(LuxeVehicleHero(vehicle: _car)));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('%'), findsOneWidget);
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('R-08: the range follows the text size (×$scale)', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(LuxeVehicleHero(vehicle: _car), scale: scale, width: 320),
      );
      await tester.pump(const Duration(seconds: 2));
      final range = find.byKey(const ValueKey('hero-range'));
      expect(range, findsOneWidget);
      // No FittedBox shrinks it back to the default size.
      expect(
        find.ancestor(of: range, matching: find.byType(FittedBox)),
        findsNothing,
      );
      expect(tester.getSize(range).height, greaterThanOrEqualTo(19 * scale));
      expect(tester.takeException(), isNull);
    });
  }

  for (final scale in [1.0, 2.0]) {
    testWidgets('R-08: Cài đặt shows the whole vehicle name (×$scale)', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            vehicleContextProvider.overrideWithValue(
              VehicleContext(vehicleId: _car.vehicleId, vehicle: _car),
            ),
          ],
          child: MaterialApp(
            theme: LuxeTheme.data(),
            builder: (context, page) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: page!,
            ),
            home: const Scaffold(body: MoreScreen()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      final name = find.byKey(const ValueKey('settings-vehicle-name'));
      expect(find.text('VinFast Feliz S'), findsWidgets);
      final tag = tester.getRect(find.text('Đổi xe'));
      final nameRect = tester.getRect(name);
      if (scale > 1) {
        // Large text: the name has its own lines, the battery and "Đổi xe"
        // go under it. (At ×1 the test font's square glyphs are about twice
        // as wide as the phone's, so the line count is checked here only.)
        final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(of: name, matching: find.byType(RichText)),
        );
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(tag.top, greaterThanOrEqualTo(nameRect.bottom - 1));
      } else {
        expect((tag.center.dy - nameRect.center.dy).abs(), lessThan(8));
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('R-08: a long History figure wraps at large text', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        const Row(
          children: [
            Expanded(
              child: HistoryKpi(label: 'Thời gian', value: '25 giờ'),
            ),
            Expanded(
              child: HistoryKpi(label: 'Thời gian', value: '25 giờ 17 phút'),
            ),
            Expanded(
              child: HistoryKpi(label: 'Phiên', value: '12'),
            ),
          ],
        ),
        scale: 2,
        width: 320,
      ),
    );
    final figure = find.text('25 giờ 17 phút');
    expect(
      find.ancestor(of: figure, matching: find.byType(FittedBox)),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('R-23: a value lines up at the end of its row', (tester) async {
    await tester.pumpWidget(
      _app(
        const Column(
          children: [
            LuxeInfoRow(
              icon: Icons.schedule_rounded,
              label: 'Thời gian dự kiến',
              value: '6 giờ 51 phút',
            ),
            LuxeInfoRow(
              icon: Icons.power_settings_new_rounded,
              label: 'Tự ngắt lúc',
              value: '16:50',
            ),
          ],
        ),
      ),
    );
    final long = tester.getRect(find.text('6 giờ 51 phút'));
    final short = tester.getRect(find.text('16:50'));
    expect((long.right - short.right).abs(), lessThan(1));
  });

  testWidgets('R-23: a locked row keeps its full width, the tag on its edge', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: _app(
          const PremiumLocked(
            feature: PremiumFeature.ultraLook,
            allowed: false,
            reserveTagSpace: true,
            child: SizedBox(
              key: ValueKey('locked-row'),
              height: 72,
              width: double.infinity,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.getSize(find.byKey(const ValueKey('locked-row'))).width, 360);
    final tag = tester.getRect(
      find.byKey(const ValueKey('premium-locked-tag-ultra_look')),
    );
    final row = tester.getRect(find.byKey(const ValueKey('locked-row')));
    // The pill straddles the row's top edge, never over its middle.
    expect(tag.center.dy, lessThan(row.top + 12));
    expect(tester.takeException(), isNull);
  });

  testWidgets('R-23: the guide card keeps one height across its steps', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final first = GlobalKey();
    final second = GlobalKey();
    CoachMarkStep step(GlobalKey anchor, String id, String text) =>
        CoachMarkStep(
          id: id,
          titleVi: 'Bước $id',
          titleEn: 'Step $id',
          descriptionVi: text,
          descriptionEn: text,
          anchorKey: anchor,
        );
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        builder: (context, page) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: page!,
        ),
        home: Scaffold(
          body: Stack(
            children: [
              Positioned(
                top: 60,
                left: 20,
                child: SizedBox(key: first, width: 120, height: 48),
              ),
              Positioned(
                top: 120,
                left: 20,
                child: SizedBox(key: second, width: 120, height: 48),
              ),
              Positioned.fill(
                child: CoachMarkOverlay(
                  steps: [
                    step(first, 'A', 'Một dòng.'),
                    step(
                      second,
                      'B',
                      List.filled(
                        6,
                        'Một câu dài hơn để thẻ cao hơn.',
                      ).join(' '),
                    ),
                  ],
                  showDontShowAgain: false,
                  onFinish: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey('coach-tooltip'));
    final before = tester.getSize(card).height;
    // Test locale is English.
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('Step 2 of 2'), findsOneWidget);
    expect(tester.getSize(card).height, before);
  });

  testWidgets('R-03: TalkBack stops at each line of Thói quen sạc', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(360, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chargeAssessmentProvider('v1').overrideWith(
            (ref) async => ChargeAssessment.fromMap(const {
              'sessions': 11,
              'enough': true,
              'minSessions': 3,
              'full': false,
              'score': 50,
              'grade': 'poor',
              'stats': {'perWeek': 1.4, 'avgStartPct': 8, 'avgEndPct': 100},
              'comments': [
                {'level': 'warn', 'text': 'Câu nhận xét thứ nhất.'},
              ],
              'suggestions': ['Câu gợi ý thứ hai.'],
            }),
          ),
        ],
        child: MaterialApp(
          theme: LuxeTheme.data(),
          home: const ChargeHabitsScreen(vehicleId: 'v1'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final node = tester.getSemantics(find.text('Câu gợi ý thứ hai.'));
    expect(node.label, contains('Câu gợi ý thứ hai.'));
    expect(node.label, isNot(contains('Câu nhận xét thứ nhất.')));
    semantics.dispose();
  });
}
