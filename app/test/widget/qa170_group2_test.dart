import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/providers/app_providers.dart';
import 'package:vinfast_battery/core/services/pinova_api.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/utils/number_text.dart';
import 'package:vinfast_battery/core/widgets/app_popup.dart';
import 'package:vinfast_battery/core/widgets/charge_confirm_control.dart';
import 'package:vinfast_battery/data/models/maintenance_task_model.dart';
import 'package:vinfast_battery/data/models/user_notification.dart';
import 'package:vinfast_battery/data/models/vehicle_learning_status.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/data/services/shelly_connection_coordinator.dart';
import 'package:vinfast_battery/features/battery_monitor/battery_health_screen.dart';
import 'package:vinfast_battery/features/battery_monitor/charge_habits_screen.dart';
import 'package:vinfast_battery/features/home/widgets/luxe_vehicle_hero.dart';
import 'package:vinfast_battery/features/more/widgets/luxe_tile_grid.dart';
import 'package:vinfast_battery/features/notifications/notification_center_screen.dart';
import 'package:vinfast_battery/features/settings/profile_screen.dart';
import 'package:vinfast_battery/features/smart_charging/night_charging_screen.dart';
import 'package:vinfast_battery/features/smart_charging/shelly_connect_screen.dart';
import 'package:vinfast_battery/features/tips/tip_library.dart';
import 'package:vinfast_battery/features/utilities/utilities_screen.dart';

import 'smart_charging_control_screen_test.dart' show app, harness;

/// QA 170 group 2: the review's notes per screen (Tiện ích, Tổng quan,
/// Thông báo, Thói quen sạc, Sức khỏe pin, Sạc đêm, Sạc AI, Hồ sơ, Ổ Shelly).
Widget _host(
  Widget child, {
  double scale = 1,
  double width = 360,
  List<Override> overrides = const [],
}) => ProviderScope(
  overrides: overrides,
  child: MaterialApp(
    theme: LuxeTheme.data(),
    builder: (context, page) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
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
  ),
);

final _car = VehicleModel(
  vehicleId: 'car',
  ownerUid: 'u',
  vehicleName: 'Feliz',
  licensePlate: '29H1-123.45',
  currentBattery: 60,
  currentOdo: 4800,
  batteryType: 'LFP',
);

MaintenanceTaskModel _task(String title, int odo, {bool done = false}) =>
    MaintenanceTaskModel(
      vehicleId: 'car',
      title: title,
      description: '',
      targetOdo: odo,
      isCompleted: done,
      createdAt: DateTime(2026, 11, 1),
    );

class _FakeNight extends NightChargingApi {
  _FakeNight(this.plan) : super(api: PinovaApi());
  NightPlan? plan;
  final armed = <int>[];

  @override
  Future<NightPlan?> get(String vehicleId) async => plan;

  @override
  Future<NightPlan?> arm(
    String vehicleId, {
    required double currentSoc,
    required int targetSoc,
    required TimeOfDay wake,
  }) async {
    armed.add(targetSoc);
    return plan;
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('Tiện ích: a number the phone has', () {
    test('the range waits for the learned model', () {
      expect(UtilitiesTileText.range(_car, null, null), isNull);
    });

    test('Bảo dưỡng names the milestone that needs the owner', () {
      final now = DateTime(2026, 11, 26);
      expect(UtilitiesTileText.maintenance(const [], 4800, now: now), isNull);
      expect(
        UtilitiesTileText.maintenance(
          [_task('Lần 3', 11000), _task('Lần 2', 6000)],
          4800,
          now: now,
        ),
        'Mốc kế ở ${groupThousands(6000)} km',
      );
      expect(
        UtilitiesTileText.maintenance(
          [_task('Lần 2', 4900), _task('Lần 3', 11000)],
          4800,
          now: now,
        ),
        'Sắp đến hạn · Lần 2',
      );
      expect(
        UtilitiesTileText.maintenance(
          [_task('Lần 1', 1000), _task('Lần 2', 4900, done: true)],
          4800,
          now: now,
        ),
        'Đã quá hạn · Lần 1',
      );
    });

    test('AI cá nhân says what it learned, or that learning is off', () {
      VehicleLearningStatus status(
        Map<String, dynamic> charge, {
        bool on = true,
      }) => VehicleLearningStatus.fromJson({
        'vehicleId': 'car',
        'consentEnabled': on,
        'autoTrain': true,
        'charge': charge,
        'trip': const <String, dynamic>{},
      })!;
      expect(
        UtilitiesTileText.personalAi(status(const {}, on: false)),
        'Đang tắt quyền học',
      );
      expect(
        UtilitiesTileText.personalAi(
          status({
            'learning': {'state': 'learning', 'charges': 2, 'needCharges': 5},
          }),
        ),
        'Đang học · 2/5 lần sạc',
      );
      expect(
        UtilitiesTileText.personalAi(
          status({
            'learning': {'state': 'enough', 'charges': 12},
          }),
        ),
        'Đã học từ 12 lần sạc',
      );
    });
  });

  testWidgets('an odd last tile takes the whole row', (tester) async {
    LuxeTile tile(String title) => LuxeTile(
      key: ValueKey('tile-$title'),
      icon: Icons.bolt_rounded,
      title: title,
      value: 'Giá trị',
      onTap: () {},
    );
    await tester.pumpWidget(
      _host(LuxeTileGrid(tiles: [tile('A'), tile('B'), tile('C')])),
    );
    final a = tester.getSize(find.byKey(const ValueKey('tile-A'))).width;
    final c = tester.getSize(find.byKey(const ValueKey('tile-C'))).width;
    expect(c, 360);
    expect(a, lessThan(180));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the Overview vehicle card is shorter (about 420 dp)', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        LuxeVehicleHero(vehicle: _car, onCharge: () {}, onOpenVehicle: () {}),
        width: 380,
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    // 419 dp before (478 on the phone, whose font is taller).
    expect(tester.getSize(find.byType(LuxeVehicleHero)).height, lessThan(380));
    expect(tester.takeException(), isNull);
  });

  test('a long e-mail breaks at "@" and ".", not inside a word', () {
    expect(
      breakableEmail('nguyen.van.a@gmail.com'),
      'nguyen.​van.​a​@gmail.​com',
    );
    expect(breakableEmail(''), '');
  });

  test('Ổ Shelly says when it last read the plug', () {
    final now = DateTime(2026, 11, 26, 14, 30);
    expect(
      lastReadText(DateTime(2026, 11, 26, 14, 29, 40), now),
      'Vừa đọc lúc 14:29',
    );
    expect(
      lastReadText(DateTime(2026, 11, 26, 9, 5), now),
      'Đọc lần cuối lúc 09:05',
    );
    expect(
      lastReadText(DateTime(2026, 11, 24, 21, 0), now),
      'Đọc lần cuối lúc 21:00 24/11',
    );
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('a notification card is compact (×$scale)', (tester) async {
      // ×1 at a phone's width (the test font's glyphs are twice as wide).
      tester.view.physicalSize = Size(scale == 1 ? 412 : 320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = StreamController<List<UserNotification>>();
      addTearDown(controller.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            notificationsProvider.overrideWith((ref, uid) => controller.stream),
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
            home: const NotificationCenterScreen(
              initialUid: 'qa',
              accountChanges: Stream.empty(),
            ),
          ),
        ),
      );
      controller.add([
        UserNotification(
          id: 'a',
          userId: 'qa',
          type: NotificationType.system,
          title: 'Đã sạc xong',
          message: List.filled(8, 'Pin đã đạt mục tiêu sạc.').join(' '),
          status: NotificationStatus.read,
          createdAt: DateTime.now().subtract(const Duration(hours: 2)),
        ),
      ]);
      await tester.pumpAndSettle();
      final body = find.byKey(const ValueKey('inbox-body-a'));
      expect(tester.widget<Text>(body).maxLines, 2);
      if (scale == 1) {
        // The text stops at two lines (it ran to eight before) and the
        // time sits beside the title, not on a line of its own.
        final card = find.ancestor(of: body, matching: find.byType(InkWell));
        expect(tester.getSize(card.first).height, lessThan(110));
        final title = tester.getRect(find.text('Đã sạc xong'));
        final time = tester.getRect(find.byKey(const ValueKey('inbox-time-a')));
        expect(time.bottom, lessThan(title.bottom + 4));
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Thói quen sạc lifts the figure a warning is about', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 2600));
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
              'stats': {
                'perWeek': 1.4,
                'avgStartPct': 8,
                'avgEndPct': 90,
                'fullShare': 0.1,
                'lowStartShare': 0.82,
                'nightShare': 0.5,
              },
              'comments': [
                {
                  'level': 'warn',
                  'stat': 'lowStartShare',
                  'text': '82% số lần bắt đầu sạc khi pin dưới 15%.',
                },
                {'level': 'good', 'stat': 'fullShare', 'text': 'Ít khi đầy.'},
              ],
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
    expect(find.text('Cần chú ý'), findsOneWidget);
    final low = tester.getTopLeft(
      find.byKey(const ValueKey('habits-stat-lowStartShare')),
    );
    final perWeek = tester.getTopLeft(
      find.byKey(const ValueKey('habits-stat-perWeek')),
    );
    // The flagged figure comes first.
    expect(low.dy, lessThanOrEqualTo(perWeek.dy));
    expect(low.dx, lessThanOrEqualTo(perWeek.dx));
    expect(tester.takeException(), isNull);
  });

  group('Sức khỏe pin', () {
    late TipLibrary saved;
    setUp(() {
      saved = TipLibrary.instance;
      TipLibrary.instance = TipLibrary(
        asset: () async => jsonEncode({
          'tips': [
            {
              'id': 'b1',
              'category': 'battery',
              'title': 'Mẹo pin lithium',
              'body': 'Thân mẹo một.',
              'appliesTo': 'lithium',
            },
            {
              'id': 'b2',
              'category': 'battery',
              'title': 'Mẹo ắc quy chì',
              'body': 'Thân mẹo hai.',
              'appliesTo': 'leadAcid',
            },
            {
              'id': 'b3',
              'category': 'battery',
              'title': 'Mẹo chung',
              'body': 'Thân mẹo ba.',
            },
            {
              'id': 'c1',
              'category': 'charge',
              'title': 'Mẹo sạc',
              'body': 'Không thuộc nhóm.',
            },
          ],
        }),
        remote: () async => const {},
      );
    });
    tearDown(() => TipLibrary.instance = saved);

    testWidgets('the lower half holds two tips for this battery', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            batteryHealthProvider('car').overrideWith(
              (ref) async => BatteryHealth.fromMap({'nominalCapacityWh': 2340}),
            ),
            vehicleProvider('car').overrideWith((ref) => Stream.value(_car)),
          ],
          child: MaterialApp(
            theme: LuxeTheme.data(),
            home: const BatteryHealthScreen(vehicleId: 'car'),
          ),
        ),
      );
      await tester.runAsync(() => TipLibrary.instance.load());
      await tester.pump(const Duration(milliseconds: 600));
      // The vehicle's stream answers a frame later in a test.
      await tester.pump();
      expect(find.text('GIỮ PIN BỀN'), findsOneWidget);
      expect(find.text('Mẹo pin lithium'), findsOneWidget);
      expect(find.text('Mẹo chung'), findsOneWidget);
      // LFP: the lead-acid tip and other groups stay out.
      expect(find.text('Mẹo ắc quy chì'), findsNothing);
      expect(find.text('Mẹo sạc'), findsNothing);
      expect(find.byKey(const ValueKey('health-more-tips')), findsOneWidget);
    });
  });

  testWidgets('Sạc đêm books again like last time, still by the swipe', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 2600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final api = _FakeNight(
      NightPlan.fromMap({
        'state': 'done',
        'targetSoc': 90,
        'wakeAt': '05:45',
        'result': {'endSoc': 89},
      }),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [nightChargingApiProvider.overrideWithValue(api)],
        child: MaterialApp(
          theme: LuxeTheme.data(),
          home: const NightChargingScreen(
            vehicleId: 'v1',
            currentSoc: 40,
            initialTarget: 80,
            initialWake: TimeOfDay(hour: 7, minute: 0),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 800));
    final repeat = find.byKey(const ValueKey('night-repeat-last'));
    expect(repeat, findsOneWidget);
    expect(find.text('Hẹn lại như lần trước: 90%, dậy 05:45'), findsOneWidget);
    await tester.tap(repeat);
    await tester.pump(const Duration(milliseconds: 600));
    // QA 148: tonight's % first.
    final confirm = find.byKey(const ValueKey('start-soc-confirm'));
    expect(confirm, findsOneWidget);
    await tester.tap(confirm);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 400));
    final control = tester.widget<ChargeConfirmControl>(
      find.byType(ChargeConfirmControl),
    );
    expect(control.label, 'Vuốt để hẹn sạc 90%');
    expect(find.text('05:45'), findsWidgets);
    // Nothing is booked until the swipe.
    expect(api.armed, isEmpty);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Sạc AI: the presets fit the first screen of a phone', (
    tester,
  ) async {
    ShellyConnectionCoordinator.shared.activateAccount(null);
    addTearDown(AppPopup.dismiss);
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(app(harness()));
    await tester.pump(const Duration(seconds: 1));
    final dial = tester.getSize(
      find.byKey(const ValueKey('target-battery-selector')),
    );
    expect(dial.height, lessThan(290));
    expect(find.byKey(const ValueKey('dial-legend')), findsOneWidget);
    // Ring and presets in less room than the ring alone took (340 dp).
    final top = tester
        .getRect(find.byKey(const ValueKey('target-battery-selector')))
        .top;
    final preset = tester.getRect(find.text('90%').first);
    expect(preset.bottom - top, lessThan(340));
    expect(tester.takeException(), isNull);
  });
}
