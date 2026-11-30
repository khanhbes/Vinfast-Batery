import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/providers/vehicle_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import 'package:vinfast_battery/data/services/notification_service.dart';
import 'package:vinfast_battery/features/smart_charging/night_nudge.dart';
import 'package:vinfast_battery/features/smart_charging/night_nudge_scheduler.dart';

/// QA 171 A5: one real notification for the next 21:00 (Asia/Ho_Chi_Minh).
class _Gateway implements HabitReminderGateway {
  final scheduled =
      <int, ({String title, String body, String payload, DateTime at})>{};
  bool allowed = true;

  @override
  Future<bool> ready() async => allowed;

  @override
  Future<void> cancel(int id) async => scheduled.remove(id);

  @override
  Future<void> schedule(
    int id,
    String body,
    tz.TZDateTime when, {
    required ReminderRepeat repeat,
    String title = 'Đến giờ sạc xe',
    String payload = 'smart_charge/current',
  }) async {
    expect(repeat, ReminderRepeat.none);
    scheduled[id] = (title: title, body: body, payload: payload, at: when);
  }

  @override
  Future<List<int>> pendingIds() async => scheduled.keys.toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  DateTime? next({
    required DateTime now,
    bool enabled = true,
    bool allowed = true,
    bool linked = true,
    bool hasData = true,
    num soc = 40,
    bool charging = false,
    bool? planFree = true,
  }) => NightNudge.nextNotification(
    now: now,
    enabled: enabled,
    allowed: allowed,
    shellyLinked: linked,
    hasBatteryData: hasData,
    soc: soc,
    charging: charging,
    planFree: planFree,
  );

  // 21:00 in Ho Chi Minh is 14:00 UTC.
  final noonVn = DateTime.utc(2026, 11, 30, 5);
  final todayAt21 = DateTime.utc(2026, 11, 30, 14);

  group('the pure rule', () {
    test('before 21:00 it is today, after it tomorrow', () {
      expect(next(now: noonVn), todayAt21);
      expect(next(now: DateTime.utc(2026, 11, 30, 13, 59)), todayAt21);
      expect(
        next(now: DateTime.utc(2026, 11, 30, 14)),
        todayAt21.add(const Duration(days: 1)),
      );
      expect(
        next(now: DateTime.utc(2026, 11, 30, 18)),
        todayAt21.add(const Duration(days: 1)),
      );
    });

    test('every local condition is needed', () {
      expect(next(now: noonVn, enabled: false), isNull);
      expect(next(now: noonVn, allowed: false), isNull);
      expect(next(now: noonVn, linked: false), isNull);
      expect(next(now: noonVn, hasData: false), isNull);
      expect(next(now: noonVn, charging: true), isNull);
      expect(next(now: noonVn, soc: 75), todayAt21);
      expect(next(now: noonVn, soc: 76), isNull);
    });

    test('the plan must be known to be free', () {
      expect(next(now: noonVn, planFree: false), isNull);
      expect(next(now: noonVn, planFree: null), isNull);
    });
  });

  group('the scheduler', () {
    late _Gateway gateway;
    late NightNudgeInputs input;
    late int planReads;
    late bool? planFree;
    late DateTime now;
    late NightNudgeScheduler scheduler;

    NightNudgeInputs inputs({num soc = 40, bool charging = false}) =>
        NightNudgeInputs(
          vehicleId: 'VF-1',
          enabled: true,
          allowed: true,
          shellyLinked: true,
          hasBatteryData: true,
          soc: soc,
          charging: charging,
        );

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      tz_data.initializeTimeZones();
      gateway = _Gateway();
      NotificationService().habitGateway = gateway;
      input = inputs();
      planReads = 0;
      planFree = true;
      now = noonVn;
      scheduler = NightNudgeScheduler(
        inputs: () async => input,
        planFree: (_) async {
          planReads++;
          return planFree;
        },
        clock: () => now,
      );
    });

    tearDown(() {
      scheduler.dispose();
      NotificationService().habitGateway = null;
    });

    test('schedules once, with the title, body and payload', () async {
      await scheduler.request(force: true);
      expect(gateway.scheduled.keys, [NotificationService.idNightNudge]);
      final item = gateway.scheduled[NotificationService.idNightNudge]!;
      expect(item.title, 'Hẹn sạc đêm nay?');
      expect(
        item.body,
        'Pin đang khoảng 40%. Chạm để hẹn sạc tới 80–90% trước giờ bạn dậy.',
      );
      expect(item.payload, 'night_charge/VF-1');
      expect(item.at.toUtc(), todayAt21);
      await scheduler.request(force: true);
      expect(gateway.scheduled, hasLength(1));
    });

    test('cancelled when the level goes above the limit', () async {
      await scheduler.request(force: true);
      expect(gateway.scheduled, hasLength(1));
      input = inputs(soc: 80);
      await scheduler.request(force: true);
      expect(gateway.scheduled, isEmpty);
    });

    test('cancelled when charging starts', () async {
      await scheduler.request(force: true);
      input = inputs(charging: true);
      await scheduler.request(force: true);
      expect(gateway.scheduled, isEmpty);
    });

    test('the plan is read only when the local conditions hold', () async {
      input = inputs(soc: 90);
      await scheduler.request(force: true);
      expect(planReads, 0);
      input = inputs();
      await scheduler.request(force: true);
      expect(planReads, 1);
    });

    test('a plan that is armed, or unknown, schedules nothing', () async {
      planFree = false;
      await scheduler.request(force: true);
      expect(gateway.scheduled, isEmpty);
      planFree = null;
      await scheduler.request(force: true);
      expect(gateway.scheduled, isEmpty);
    });

    test('unforced runs wait 30 s', () async {
      await scheduler.request();
      expect(gateway.scheduled, hasLength(1));
      input = inputs(soc: 80);
      now = now.add(const Duration(seconds: 10));
      await scheduler.request();
      expect(gateway.scheduled, hasLength(1), reason: 'too soon');
      await scheduler.request(force: true);
      expect(gateway.scheduled, isEmpty);
    });

    test('without the permission nothing is scheduled', () async {
      gateway.allowed = false;
      await scheduler.request(force: true);
      expect(gateway.scheduled, isEmpty);
      expect(await NotificationService().canNotify(), isFalse);
    });
  });

  testWidgets('no selected vehicle: the host never reads vehicleProvider', (
    tester,
  ) async {
    final read = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedVehicleIdProvider.overrideWith((ref) => ''),
          vehicleProvider.overrideWith((ref, id) {
            read.add(id);
            return const Stream.empty();
          }),
          nightNudgeSchedulerProvider.overrideWith((ref) {
            final scheduler = NightNudgeScheduler(
              inputs: () async => null,
              planFree: (_) async => null,
            );
            ref.onDispose(scheduler.dispose);
            return scheduler;
          }),
        ],
        child: const MaterialApp(home: NightNudgeHost()),
      ),
    );
    await tester.pump();
    expect(read, isEmpty);
  });
}
