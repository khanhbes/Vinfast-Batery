import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import 'package:vinfast_battery/core/services/dev_view.dart';
import 'package:vinfast_battery/core/services/guide_registry.dart';
import 'package:vinfast_battery/core/services/screen_tour.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/widgets/app_popup.dart';
import 'package:vinfast_battery/core/widgets/coach_mark_overlay.dart';
import 'package:vinfast_battery/core/widgets/luxe_settings.dart';
import 'package:vinfast_battery/data/models/smart_charger_binding.dart';
import 'package:vinfast_battery/data/models/smart_charger_status.dart';
import 'package:vinfast_battery/data/services/notification_service.dart';
import 'package:vinfast_battery/data/services/shelly_connection_coordinator.dart';
import 'package:vinfast_battery/features/ai/controllers/smart_charging_controller.dart';
import 'package:vinfast_battery/features/ai/smart_charging_control_screen.dart';
import 'package:vinfast_battery/features/battery_monitor/charge_habits_screen.dart';
import 'package:vinfast_battery/features/settings/system_settings_parts.dart';

import 'smart_charging_control_screen_test.dart'
    show HarnessController, app, harness, sampleSession;

/// QA 171 batch A: A1 the Charge tab follows a % entered elsewhere, A4 the
/// habit reminder can be seen and switched off, A6 two small fixes, A7 the
/// Charge guide.
Widget _controlScreen(
  HarnessController controller, {
  required double soc,
  bool hasReading = true,
  ProviderContainer? container,
}) {
  final screen = MaterialApp(
    navigatorKey: AppPopup.navigatorKey,
    scaffoldMessengerKey: AppPopup.messengerKey,
    home: SmartChargingControlScreen(
      vehicleId: 'VF-001',
      currentSoc: soc,
      hasBatteryReading: hasReading,
    ),
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: screen);
  }
  return ProviderScope(
    overrides: [
      smartChargingControllerProvider.overrideWith((ref, args) => controller),
    ],
    child: screen,
  );
}

/// The per-vehicle controller outlives the screen (the pill, History and
/// Settings listen to it): a container that keeps it alive does the same.
ProviderContainer _keepAlive(HarnessController controller) {
  final container = ProviderContainer(
    overrides: [
      smartChargingControllerProvider.overrideWith((ref, args) => controller),
    ],
  );
  container.listen(
    smartChargingControllerProvider(
      const SmartChargingControllerArgs(vehicleId: 'VF-001', currentSoc: 20),
    ),
    (previous, next) {},
  );
  addTearDown(container.dispose);
  return container;
}

/// Real text metrics: the test font (Ahem) makes every line far wider.
Future<bool> _loadRoboto(WidgetTester tester) async {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) return false;
  final dir = '$root/bin/cache/artifacts/material_fonts';
  final files = [
    for (final name in ['Regular', 'Medium', 'Bold'])
      File('$dir/Roboto-$name.ttf'),
  ];
  if (!files.every((file) => file.existsSync())) return false;
  await tester.runAsync(() async {
    final loader = FontLoader('Roboto');
    for (final file in files) {
      loader.addFont(
        Future.value(ByteData.sublistView(file.readAsBytesSync())),
      );
    }
    await loader.load();
  });
  return true;
}

Finder _plain(String text) => find.byWidgetPredicate(
  (widget) =>
      widget is Text &&
      (widget.data ?? widget.textSpan?.toPlainText())?.replaceAll(' ', ' ') ==
          text,
);

Finder _label(String text) => find.byWidgetPredicate(
  (widget) => widget is LuxeSectionLabel && widget.text == text,
);

double _freshTarget(double soc) {
  final fresh = SmartChargingController(
    vehicleId: 'VF-001',
    currentSoc: soc,
    autoInitialize: false,
  );
  final target = fresh.state.draft.targetSoc;
  fresh.dispose();
  return target;
}

class _FakeHabitGateway implements HabitReminderGateway {
  final scheduled = <int>{};
  bool allowed = true;
  bool failCancel = false;

  @override
  Future<bool> ready() async => allowed;

  @override
  Future<void> cancel(int id) async {
    if (failCancel) throw StateError('cancel failed');
    scheduled.remove(id);
  }

  @override
  Future<void> schedule(
    int id,
    String body,
    tz.TZDateTime when, {
    required ReminderRepeat repeat,
    String title = 'Đến giờ sạc xe',
    String payload = 'smart_charge/current',
  }) async => scheduled.add(id);

  @override
  Future<List<int>> pendingIds() async => scheduled.toList();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ShellyConnectionCoordinator.shared.activateAccount(null);
  });
  tearDown(AppPopup.dismiss);

  group('A1 the Charge tab follows a % entered elsewhere', () {
    testWidgets('a live controller with 100 takes the new reading', (
      tester,
    ) async {
      final controller = harness();
      final container = _keepAlive(controller);
      controller.syncCurrentSoc(100);
      expect(controller.state.draft.currentSoc, 100);

      await tester.pumpWidget(
        _controlScreen(
          controller,
          soc: 100,
          hasReading: false,
          container: container,
        ),
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _controlScreen(controller, soc: 72, container: container),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(controller.state.draft.currentSoc, 72);
      expect(controller.state.draft.targetSoc, _freshTarget(72));
      expect(find.textContaining('Pin đã đầy'), findsNothing);
    });

    testWidgets('an untouched target follows the new level', (tester) async {
      final controller = harness();
      expect(controller.state.draft.targetSoc, _freshTarget(20));

      await tester.pumpWidget(_controlScreen(controller, soc: 40));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(controller.state.draft.currentSoc, 40);
      expect(controller.state.draft.targetSoc, _freshTarget(40));
    });

    testWidgets('a target the owner moved here is kept', (tester) async {
      final controller = harness();
      controller.updateDraft(targetSoc: 60);

      await tester.pumpWidget(_controlScreen(controller, soc: 40));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));

      expect(controller.state.draft.currentSoc, 40);
      expect(controller.state.draft.targetSoc, 60);
    });

    test('the rest of the draft survives a new level', () {
      final controller = harness();
      controller.seed(
        controller.state.copyWith(
          draft: controller.state.draft.withPower(
            powerHintW: 440,
            livePowerW: 430,
          ),
        ),
      );
      controller.syncCurrentSoc(55);
      expect(controller.state.draft.currentSoc, 55);
      expect(controller.state.draft.powerHintW, 440);
      expect(controller.state.draft.livePowerW, 430);
      controller.dispose();
    });

    testWidgets('no reading yet: the controller is left alone', (tester) async {
      final controller = harness();

      await tester.pumpWidget(
        _controlScreen(controller, soc: 100, hasReading: false),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(controller.state.draft.currentSoc, 20);
    });
  });

  group('A4 the habit reminder can be seen and switched off', () {
    late _FakeHabitGateway gateway;

    setUp(() {
      tz_data.initializeTimeZones();
      gateway = _FakeHabitGateway();
      NotificationService().habitGateway = gateway;
    });
    tearDown(() => NotificationService().habitGateway = null);

    Future<void> schedule() =>
        NotificationService().scheduleChargeHabitReminder(
          const TimeOfDay(hour: 21, minute: 0),
          targetPct: 85,
          weekdays: const [0, 2, 4],
        );

    test('scheduling makes the reminder active', () async {
      expect(await NotificationService().activeChargeHabitReminder(), isNull);
      await schedule();
      final active = await NotificationService().activeChargeHabitReminder();
      expect(active, isNotNull);
      expect(active!.hour, 21);
      expect(active.minute, 0);
      expect(active.weekdays, [0, 2, 4]);
      expect(active.targetPct, 85);
    });

    test('cancelling leaves no pending id and no active reminder', () async {
      await schedule();
      expect(gateway.scheduled, isNotEmpty);
      await NotificationService().cancelChargeHabitReminder();
      expect(
        gateway.scheduled.where(
          (id) =>
              id >= NotificationService.chargeHabitReminderId &&
              id <= NotificationService.chargeHabitReminderId + 7,
        ),
        isEmpty,
      );
      expect(await NotificationService().activeChargeHabitReminder(), isNull);
    });

    test(
      'a saved record with nothing pending is stale and is cleared',
      () async {
        await schedule();
        gateway.scheduled.clear();
        expect(await NotificationService().activeChargeHabitReminder(), isNull);
        gateway.scheduled.add(NotificationService.chargeHabitReminderId + 1);
        expect(
          await NotificationService().activeChargeHabitReminder(),
          isNull,
          reason: 'the stale record was forgotten',
        );
      },
    );

    test('without the notification permission nothing is saved', () async {
      gateway.allowed = false;
      expect(
        await NotificationService().scheduleChargeHabitReminder(
          const TimeOfDay(hour: 21, minute: 0),
          targetPct: 85,
        ),
        isFalse,
      );
      gateway.allowed = true;
      expect(await NotificationService().activeChargeHabitReminder(), isNull);
    });

    Map<String, dynamic> data() => {
      'sessions': 11,
      'enough': true,
      'minSessions': 3,
      'full': true,
      'score': 50,
      'grade': 'poor',
      'stats': {'perWeek': 1.4, 'avgStartPct': 8, 'lowStartShare': 1.0},
      'comments': const [],
      'suggestions': const [],
      'charts': {
        'weekdayHour': [for (var d = 0; d < 7; d++) List<int>.filled(24, 0)],
        'startPct': List<int>.filled(10, 0),
        'endPct': List<int>.filled(10, 0),
        'weeklyKWh': const [],
      },
      'schedule': {
        'startHour': 21,
        'weekdays': [0, 2, 4],
        'typicalStartPct': 8,
        'targetPct': 85,
        'estimatedMinutes': 233,
      },
    };

    Future<void> pumpHabits(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 3000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chargeAssessmentProvider(
              'v1',
            ).overrideWith((ref) async => ChargeAssessment.fromMap(data())),
          ],
          child: MaterialApp(
            theme: LuxeTheme.data(),
            navigatorKey: AppPopup.navigatorKey,
            scaffoldMessengerKey: AppPopup.messengerKey,
            builder: (context, page) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: page!,
            ),
            home: const ChargeHabitsScreen(vehicleId: 'v1'),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 1500));
    }

    testWidgets('the card shows the reminder and switches it off', (
      tester,
    ) async {
      await pumpHabits(tester);
      expect(find.byKey(const ValueKey('habits-remind')), findsOneWidget);
      expect(find.byKey(const ValueKey('habits-remind-off')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('habits-remind')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('habits-remind')), findsNothing);
      final line = find.byKey(const ValueKey('habits-remind-active'));
      expect(line, findsOneWidget);
      expect(
        tester.widget<Text>(line).data,
        startsWith('Đang nhắc lúc 21:00 mỗi '),
      );
      expect(find.byKey(const ValueKey('habits-remind-off')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('habits-remind-off')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(gateway.scheduled, isEmpty);
      expect(find.byKey(const ValueKey('habits-remind-off')), findsNothing);
      expect(find.byKey(const ValueKey('habits-remind')), findsOneWidget);
      AppPopup.dismiss();
      await tester.pump();
    });

    testWidgets('a failed switch-off keeps the reminder and says so', (
      tester,
    ) async {
      await schedule();
      await pumpHabits(tester);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      gateway.failCancel = true;
      await tester.tap(find.byKey(const ValueKey('habits-remind-off')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const ValueKey('habits-remind-active')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('habits-remind')), findsNothing);
      expect(find.text('Chưa tắt được nhắc. Thử lại sau.'), findsOneWidget);
      gateway.failCancel = false;
      AppPopup.dismiss();
      await tester.pump();
    });

    testWidgets('a reminder already on is shown when the screen opens', (
      tester,
    ) async {
      await schedule();
      await pumpHabits(tester);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const ValueKey('habits-remind-active')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('habits-remind')), findsNothing);
    });
  });

  group('A3 the card while the network is gone', () {
    SmartChargerStatus status({double power = 3}) => SmartChargerStatus(
      online: true,
      relay: true,
      powerW: power,
      voltageV: 229,
      currentA: 0.05,
      frequencyHz: 50,
      temperatureC: null,
      energyWh: 500,
    );

    testWidgets('stale readings keep their values and say when', (
      tester,
    ) async {
      final controller = harness();
      controller.seed(
        controller.state.copyWith(
          phase: SmartChargingViewPhase.active,
          chargerStatus: status(),
          session: sampleSession(),
          statusStale: true,
          statusSyncedAt: DateTime(2030, 1, 1, 17, 36),
          gatewayError: 'Không thể kết nối máy chủ.',
        ),
      );
      await tester.pumpWidget(app(controller));
      await tester.pump();
      expect(find.text('XE CHƯA NHẬN ĐIỆN'), findsOneWidget);
      expect(_plain('229 V'), findsOneWidget);
      expect(find.text('Số đọc lúc 17:36'), findsOneWidget);
    });

    testWidgets('never read: power, voltage and current show a dash', (
      tester,
    ) async {
      final controller = harness();
      controller.seed(
        controller.state.copyWith(
          phase: SmartChargingViewPhase.active,
          chargerStatus: null,
          session: sampleSession(),
          statusStale: true,
          gatewayError: 'Không thể kết nối máy chủ.',
        ),
      );
      await tester.pumpWidget(app(controller));
      await tester.pump();
      expect(find.text('ĐANG SẠC'), findsWidgets);
      expect(find.text('0'), findsNothing);
      expect(find.text('0.00'), findsNothing);
      expect(find.text('—'), findsNWidgets(3));
      expect(find.textContaining('Số đọc lúc'), findsNothing);
    });

    testWidgets('a stop that could not be sent says the plug is still on', (
      tester,
    ) async {
      final controller = harness();
      controller.seed(
        controller.state.copyWith(
          phase: SmartChargingViewPhase.active,
          chargerStatus: status(power: 402),
          session: sampleSession(),
          stopUnsent: true,
        ),
      );
      await tester.pumpWidget(app(controller));
      await tester.pump();
      final line = find.byKey(const ValueKey('session-stop-unsent'));
      expect(line, findsOneWidget);
      expect(
        tester.widget<Text>(line).data,
        matches(
          RegExp(
            r'^Chưa gửi được lệnh dừng\. Ổ vẫn bật và tự ngắt lúc \d\d:\d\d\.$',
          ),
        ),
      );
      controller.seed(controller.state.copyWith(stopUnsent: false));
      await tester.pump();
      expect(line, findsNothing);
    });
  });

  group('A6 small fixes', () {
    Future<void> pumpSettings(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: LuxeTheme.data(),
            home: Scaffold(
              body: SystemSettingsHost(
                builder: (context, system) => ListView(
                  children: [
                    LuxeSettingsGroup(
                      children: [
                        system.aboutRow,
                        system.dataRow,
                        ...system.systemRows,
                      ],
                    ),
                    GestureDetector(
                      key: const ValueKey('tap-version'),
                      onTap: system.onVersionTap,
                      child: const SizedBox(height: 48, width: 200),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
    }

    tearDown(() => DevView.instance.debugSet(unlocked: false, on: false));

    testWidgets('no empty "Ứng dụng" card for a normal owner', (tester) async {
      DevView.instance.debugSet(unlocked: false, on: false);
      await pumpSettings(tester);
      expect(_label('Ứng dụng'), findsNothing);
      expect(find.byKey(const ValueKey('settings-dev-view')), findsNothing);
      expect(find.byKey(const ValueKey('settings-scan-samples')), findsNothing);
      // QA 171 C15: "Giới thiệu" and the data line live in the tab now.
      expect(find.text('Giới thiệu'), findsOneWidget);
      expect(find.text('Dữ liệu tự lưu theo tài khoản'), findsOneWidget);
    });

    testWidgets('the section and its two rows once unlocked', (tester) async {
      DevView.instance.debugSet(unlocked: true, on: false);
      await pumpSettings(tester);
      expect(find.byKey(const ValueKey('settings-dev-view')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings-scan-samples')),
        findsOneWidget,
      );
    });
  });

  group('A7 the Charge guide', () {
    final a = GlobalKey(debugLabel: 'a');
    final b = GlobalKey(debugLabel: 'b');
    List<CoachMarkStep> steps() => [
      for (final (id, key) in [('a', a), ('b', b)])
        CoachMarkStep(
          id: id,
          titleVi: 'Bước $id',
          titleEn: 'Bước $id',
          descriptionVi: 'Mô tả $id',
          descriptionEn: id,
          anchorKey: key,
        ),
    ];

    setUp(() => ScreenTour.currentUid = () => 'u1');
    tearDown(CoachMarkOverlay.dismissActive);

    testWidgets('the page returns to where it was when the guide ends', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(360, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final scroll = ScrollController(initialScrollOffset: 0);
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: LuxeTheme.data(),
          home: Scaffold(
            body: SingleChildScrollView(
              controller: scroll,
              child: Column(
                children: [
                  SizedBox(key: a, height: 100, child: const Text('đích A')),
                  const SizedBox(height: 1500),
                  SizedBox(key: b, height: 100, child: const Text('đích B')),
                  const SizedBox(height: 600),
                ],
              ),
            ),
          ),
        ),
      );
      final context = tester.element(find.text('đích A'));
      late bool shown;
      await tester.runAsync(() async {
        shown = await ScreenTour.maybeShow(context, ScreenTour.charge, steps());
      });
      expect(shown, isTrue);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Next'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(scroll.offset, greaterThan(500), reason: 'moved to step B');

      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Done'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(scroll.offset, 0);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    });

    for (final (size, linked) in [
      for (final s in const [Size(411, 914), Size(360, 740)])
        for (final l in const [false, true]) (s, l),
    ]) {
      testWidgets('the tooltip of "Nhập mức pin" stays off its target at '
          '${size.width.toInt()}x${size.height.toInt()}, '
          '${linked ? 'with' : 'without'} a plug', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        if (!await _loadRoboto(tester)) {
          markTestSkipped('Roboto is not in the Flutter SDK cache');
          return;
        }
        final controller = harness();
        ShellyConnectionCoordinator.shared.activateAccount(
          linked ? 'u1' : null,
        );
        if (linked) {
          ShellyConnectionCoordinator.shared.updateServerSnapshot(
            uid: 'u1',
            vehicleId: 'VF-001',
            binding: const SmartChargerBinding(
              deviceId: 'dev',
              displayName: 'Shelly QA',
              model: 'S3PL-00112EU',
              provider: 'vault_cloud',
              mode: SmartChargerConnectionMode.serverCloud,
              powerMeterVerified: true,
              safeBootVerified: true,
              noLoadTestVerified: true,
            ),
            status: const SmartChargerStatus(
              online: true,
              relay: false,
              powerW: 0,
              voltageV: 230,
              currentA: 0,
              frequencyHz: 50,
              temperatureC: null,
              energyWh: 1,
            ),
          );
        }
        addTearDown(
          () => ShellyConnectionCoordinator.shared.activateAccount(null),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              smartChargingControllerProvider.overrideWith(
                (ref, args) => controller,
              ),
            ],
            child: MaterialApp(
              theme: LuxeTheme.data(),
              navigatorKey: AppPopup.navigatorKey,
              scaffoldMessengerKey: AppPopup.messengerKey,
              home: const SmartChargingControlScreen(
                vehicleId: 'VF-001',
                currentSoc: 20,
              ),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 1));
        final context = tester.element(find.byType(SmartChargingControlScreen));
        final tour = GuideRegistry.chargeTourSteps();
        CoachMarkOverlay.show(
          context: context,
          steps: [tour[1], tour[2]],
          onFinish: () {},
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        final screen = Offset.zero & size;
        for (var step = 0; step < 2; step++) {
          final anchor = tester
              .getRect(find.byKey(tour[1 + step].anchorKey))
              .intersect(screen);
          final tooltip = tester.getRect(
            find.byKey(const ValueKey('coach-tooltip')),
          );
          expect(
            tooltip.overlaps(anchor),
            isFalse,
            reason: 'step ${tour[1 + step].id}: $tooltip over $anchor',
          );
          expect(screen.contains(tooltip.topLeft), isTrue);
          expect(screen.contains(tooltip.bottomRight), isTrue);
          if (step == 1) {
            await tester.tap(find.text('Done'));
            await tester.pump();
          }
          if (step == 0) {
            await tester.tap(find.text('Next'));
            for (var i = 0; i < 4; i++) {
              await tester.pump(const Duration(milliseconds: 500));
            }
          }
        }
      });
    }
  });
}
