import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/providers/app_providers.dart';
import 'package:vinfast_battery/core/providers/entitlement_provider.dart';
import 'package:vinfast_battery/core/widgets/app_popup.dart';
import 'package:vinfast_battery/core/services/dev_view.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/data/models/personal_charging_profile.dart';
import 'package:vinfast_battery/data/models/vehicle_learning_status.dart';
import 'package:vinfast_battery/data/services/server_smart_charger_service.dart';
import 'package:vinfast_battery/features/settings/personal_ai_settings_screen.dart';
import 'package:vinfast_battery/features/utilities/utilities_screen.dart';
import 'package:vinfast_battery/core/models/vehicle_context.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/navigation/app_navigation.dart';
import 'package:vinfast_battery/core/widgets/floating_battery_bot.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/data/models/smart_charger_binding.dart';
import 'package:vinfast_battery/data/models/smart_charger_status.dart';
import 'package:vinfast_battery/data/services/shelly_connection_coordinator.dart';
import 'package:vinfast_battery/features/battery_monitor/charge_habits_screen.dart';
import 'package:vinfast_battery/features/charge_monitor/charge_monitor_screen.dart';
import 'package:vinfast_battery/features/smart_charging/night_charging_screen.dart'
    show NightPlan;
import 'package:vinfast_battery/features/smart_charging/shelly_needed.dart';
import 'package:vinfast_battery/features/utilities/utility_tile_cache.dart';
import 'package:vinfast_battery/features/ai/controllers/smart_charging_controller.dart';
import 'package:vinfast_battery/features/ai/smart_charging_control_screen.dart';
import 'package:vinfast_battery/features/ai/widgets/luxe_soc_dial.dart';

import 'smart_charging_control_screen_test.dart'
    show HarnessController, harness;

/// QA 171 C9, C15 and the C2 clearance on every tab.
Widget _screen(HarnessController controller, double soc) => ProviderScope(
  overrides: [
    smartChargingControllerProvider.overrideWith((ref, args) => controller),
  ],
  child: MaterialApp(
    navigatorKey: AppPopup.navigatorKey,
    scaffoldMessengerKey: AppPopup.messengerKey,
    home: SmartChargingControlScreen(vehicleId: 'VF-001', currentSoc: soc),
  ),
);

bool _dialFull(WidgetTester tester) => tester
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .map((p) => p.painter)
    .whereType<LuxeDialPainter>()
    .first
    .full;

class _Learning implements ServerSmartChargerService {
  _Learning({
    this.pending = 0,
    this.decision = 'promoted',
    this.startUp = false,
  });
  final int pending;
  final bool startUp;
  final String decision;
  bool _done = false;

  @override
  Future<({TrainingReport? report, VehicleLearningStatus? status})> trainModel(
    String vehicleId, {
    required String model,
    String mode = 'finetune',
  }) async {
    _done = true;
    final status = await learningStatus(vehicleId);
    return (report: status!.charge.report, status: status);
  }

  @override
  Future<PersonalChargingProfile> getPersonalProfile(String vehicleId) async =>
      PersonalChargingProfile.fromJson({
        'vehicleId': vehicleId,
        'consentEnabled': true,
      });

  @override
  Future<VehicleLearningStatus?> learningStatus(String vehicleId) async =>
      VehicleLearningStatus.fromJson({
        'vehicleId': 'car',
        'consentEnabled': true,
        'trainAllowed': true,
        'charge': {
          'pending': _done ? 0 : pending,
          'required': 3,
          if (startUp)
            'learning': {'state': 'learning', 'charges': 0, 'needCharges': 5},
          if (_done)
            'report': {
              'decision': decision,
              'mode': 'finetune',
              'used': 5,
              'beforeMae': 1.2,
              'afterMae': 0.6,
            },
          'ready': false,
          'trained': 12,
          'whPerPct': 26.15,
          'powerW': 437,
        },
        'trip': {
          'pending': 4,
          'required': 10,
          'ready': false,
          'trained': 77,
          'kmPerPct': 1.2,
          'model': {'refPctPerKm': 0.735, 'source': 'catalog'},
        },
      });

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Plan extends EntitlementNotifier {
  _Plan(this.tier);
  final PlanTier tier;

  @override
  Entitlement build() => Entitlement.fromMap({
    'tier': tier.id,
    'status': tier == PlanTier.free ? 'none' : 'active',
    'trialAvailable': tier == PlanTier.free,
    'features': {
      for (final f in PremiumFeature.values) f.id: tier.covers(f.tier),
    },
    'enforced': true,
  });

  @override
  Future<void> refresh() async {}
}

Future<void> _pumpUtilities(
  WidgetTester tester, {
  PlanTier tier = PlanTier.free,
  double width = 411,
  double height = 914,
  double scale = 1,
  String vehicleId = 'car',
}) async {
  await tester.binding.setSurfaceSize(Size(width, height));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        entitlementProvider.overrideWith(() => _Plan(tier)),
        selectedVehicleIdProvider.overrideWith((ref) => vehicleId),
      ],
      child: MaterialApp(
        theme: LuxeTheme.data(tier: tier),
        builder: (context, page) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: page!,
        ),
        home: const Scaffold(body: UtilitiesScreen()),
      ),
    ),
  );
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ShellyConnectionCoordinator.shared.activateAccount(null);
  });
  tearDown(AppPopup.dismiss);

  group('C9 full battery in Sạc AI', () {
    testWidgets('100%: pill and hint, no levels, no predict button', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(412, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = harness()..syncCurrentSoc(100);
      await tester.pumpWidget(_screen(controller, 100));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Pin đã đầy'), findsOneWidget);
      expect(_dialFull(tester), isTrue);
      expect(find.byKey(const ValueKey('full-edit-hint')), findsOneWidget);
      expect(find.text('Số chưa đúng? Chạm vào số để sửa.'), findsOneWidget);
      expect(find.byKey(const ValueKey('create-plan-button')), findsNothing);
      expect(find.text('DỰ ĐOÁN THỜI GIAN SẠC'), findsNothing);
      expect(find.text('80%'), findsNothing);
      expect(find.text('90%'), findsNothing);
      expect(
        find.text(
          'Pin đang đầy. Nhập lại mức pin thực tế trên xe để lên kế hoạch.',
        ),
        findsNothing,
      );
    });

    testWidgets('98%: the normal controls', (tester) async {
      await tester.binding.setSurfaceSize(const Size(412, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = harness()..syncCurrentSoc(98);
      await tester.pumpWidget(_screen(controller, 98));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byKey(const ValueKey('full-edit-hint')), findsNothing);
      expect(_dialFull(tester), isFalse);
      expect(find.byKey(const ValueKey('create-plan-button')), findsOneWidget);
      expect(find.text('90%'), findsWidgets);
    });
  });

  group('C15 the Cài đặt tab holds what the system page held', () {
    final more = File('lib/features/more/more_screen.dart').readAsStringSync();

    test('the old page and its row are gone', () {
      expect(
        File('lib/features/settings/settings_screen.dart').existsSync(),
        isFalse,
      );
      expect(more, isNot(contains("title: 'Cài đặt hệ thống'")));
      expect(more, isNot(contains('SettingsScreen()')));
    });

    test('its rows sit in the tab', () {
      expect(more, contains('system.aboutRow'));
      expect(more, contains('system.dataRow'));
      expect(more, contains('...system.systemRows'));
    });

    test('the version line is the 48 dp seven-tap target', () {
      expect(more, contains("key: const ValueKey('settings-version')"));
      expect(more, contains('onTap: onVersionTap'));
      expect(more, contains('BoxConstraints(minHeight: 48)'));
    });
  });

  group('C2 clearance under the Pinova Bot button', () {
    int bottomOf(String path, RegExp pattern) {
      final match = pattern.firstMatch(File(path).readAsStringSync());
      expect(match, isNotNull, reason: path);
      return int.parse(match!.group(1)!);
    }

    test('every tab ends with at least the clearance', () {
      final need = FloatingBatteryBot.clearance;
      expect(
        bottomOf(
          'lib/features/home/home_screen.dart',
          RegExp(r'SliverToBoxAdapter\(child: SizedBox\(height: (\d+)\)\)'),
        ),
        greaterThanOrEqualTo(need),
      );
      expect(
        bottomOf(
          'lib/features/ai/smart_charging_control_screen.dart',
          RegExp(r'EdgeInsets\.fromLTRB\(16, 10, 16, (\d+)\)'),
        ),
        greaterThanOrEqualTo(need),
      );
      expect(
        bottomOf(
          'lib/features/more/more_screen.dart',
          RegExp(r'EdgeInsets\.fromLTRB\(16, 14, 16, (\d+)\)'),
        ),
        greaterThanOrEqualTo(need),
      );
      expect(
        File('lib/features/utilities/utilities_screen.dart').readAsStringSync(),
        contains('FloatingBatteryBot.clearance'),
      );
      // The Lịch sử section of the Sạc pin tab (embedded history).
      expect(
        File(
          'lib/features/ai/smart_charge_history_screen.dart',
        ).readAsStringSync(),
        contains('SizedBox(height: FloatingBatteryBot.clearance)'),
      );
    });
  });

  group('C3 sample preview where a plug is needed', () {
    Future<void> pumpHabits(WidgetTester tester, double scale, double w) async {
      await tester.binding.setSurfaceSize(Size(w, 3200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chargeAssessmentProvider('v1').overrideWith(
              (ref) async => ChargeAssessment.fromMap({
                'sessions': 0,
                'enough': false,
                'minSessions': 3,
                'full': true,
              }),
            ),
          ],
          child: MaterialApp(
            theme: LuxeTheme.data(),
            builder: (context, page) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: page!,
            ),
            home: const ChargeHabitsScreen(vehicleId: 'v1'),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 1500));
    }

    testWidgets('habits: caption, sample, no semantics, no touch', (
      tester,
    ) async {
      await pumpHabits(tester, 1, 412);
      expect(find.text('VÍ DỤ · không phải số của bạn'), findsOneWidget);
      final sample = find.byKey(const ValueKey('shelly-preview-habits'));
      expect(sample, findsOneWidget);
      expect(
        find.descendant(of: sample, matching: find.byType(ExcludeSemantics)),
        findsWidgets,
      );
      expect(
        find.descendant(of: sample, matching: find.byType(IgnorePointer)),
        findsWidgets,
      );
      expect(find.text('82'), findsOneWidget);
    });

    testWidgets('habits at 320 dp x2 do not overflow', (tester) async {
      await pumpHabits(tester, 2, 320);
      expect(tester.takeException(), isNull);
    });

    testWidgets('with a plug linked the preview is gone', (tester) async {
      final coordinator = ShellyConnectionCoordinator.shared;
      coordinator.activateAccount('u1');
      coordinator.updateServerSnapshot(
        uid: 'u1',
        vehicleId: 'v1',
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
      await tester.pumpWidget(
        MaterialApp(
          theme: LuxeTheme.data(),
          home: const Scaffold(
            body: ShellyNeeded(
              what: 'Thói quen sạc',
              preview: ShellySamplePreview(child: Text('mẫu')),
              child: Text('thật'),
            ),
          ),
        ),
      );
      expect(find.text('thật'), findsOneWidget);
      expect(find.text('mẫu'), findsNothing);
      expect(find.text('VÍ DỤ · không phải số của bạn'), findsNothing);
      coordinator.activateAccount(null);
    });

    testWidgets('monitor: the sample block at 320 dp x2', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 3600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chargeMonitorProvider(
              'v1',
            ).overrideWith((ref) async => ChargeMonitorView.fromMap(const {})),
          ],
          child: MaterialApp(
            theme: LuxeTheme.data(),
            builder: (context, page) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2)),
              child: page!,
            ),
            home: const ChargeMonitorScreen(vehicleId: 'v1'),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 1500));
      expect(
        find.byKey(const ValueKey('shelly-preview-monitor')),
        findsOneWidget,
      );
      expect(find.text('VÍ DỤ · không phải số của bạn'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('C4 live lines kept on the phone', () {
    test('write, read and clear a tile line per vehicle', () async {
      await UtilityTileCache.write(
        'v1',
        UtilityTileCache.habits,
        'Điểm 75 · 15 lần sạc',
      );
      expect(
        await UtilityTileCache.read('v1', UtilityTileCache.habits),
        'Điểm 75 · 15 lần sạc',
      );
      expect(
        await UtilityTileCache.read('v2', UtilityTileCache.habits),
        isNull,
      );
      await UtilityTileCache.clear('v1', UtilityTileCache.habits);
      expect(
        await UtilityTileCache.read('v1', UtilityTileCache.habits),
        isNull,
      );
    });

    test('the grid of Tiện ích is compact', () {
      final source = File(
        'lib/features/utilities/utilities_screen.dart',
      ).readAsStringSync();
      expect('compact: true'.allMatches(source).length, 2);
    });
  });

  group('C4 nine tiles on one screen', () {
    for (final width in [320.0, 360.0, 412.0]) {
      for (final scale in [1.0, 1.3, 2.0]) {
        testWidgets('no overflow at ${width.toInt()} dp x$scale', (
          tester,
        ) async {
          await _pumpUtilities(
            tester,
            width: width,
            height: 3600,
            scale: scale,
            vehicleId: '',
          );
          expect(tester.takeException(), isNull);
          if (scale == 2.0) {
            final a = tester.getTopLeft(
              find.byKey(const ValueKey('utilities-habits')),
            );
            final b = tester.getTopLeft(
              find.byKey(const ValueKey('utilities-charge-monitor')),
            );
            expect(a.dx, b.dx, reason: 'one column at x2');
          }
        });
      }
    }

    testWidgets('cached lines show when allowed, not when locked', (
      tester,
    ) async {
      await UtilityTileCache.write(
        'car',
        UtilityTileCache.habits,
        'Điểm 75 · 15 lần sạc',
      );
      await UtilityTileCache.write(
        'car',
        UtilityTileCache.monitor,
        'Điểm trung bình 86',
      );
      await UtilityTileCache.write(
        'car',
        UtilityTileCache.night,
        'Đã hẹn 06:30 · 85%',
      );
      await _pumpUtilities(tester);
      expect(find.text('Điểm 75 · 15 lần sạc'), findsOneWidget);
      expect(find.text('Điểm trung bình 86'), findsOneWidget);
      expect(find.text('Đã hẹn 06:30 · 85%'), findsNothing, reason: 'locked');
      expect(find.text('Tới 80–90% đúng giờ thức dậy'), findsOneWidget);
    });

    testWidgets('the night line shows on Ultra', (tester) async {
      await UtilityTileCache.write(
        'car',
        UtilityTileCache.night,
        'Đã hẹn 06:30 · 85%',
      );
      await _pumpUtilities(tester, tier: PlanTier.ultra);
      expect(find.text('Đã hẹn 06:30 · 85%'), findsOneWidget);
    });

    testWidgets('an expired night line is not shown', (tester) async {
      await UtilityTileCache.write(
        'car',
        UtilityTileCache.night,
        'Đã hẹn 06:30 · 85%',
        validUntil: DateTime.now().subtract(const Duration(minutes: 1)),
      );
      await _pumpUtilities(tester, tier: PlanTier.ultra);
      expect(find.text('Đã hẹn 06:30 · 85%'), findsNothing);
      expect(find.text('Tới 80–90% đúng giờ thức dậy'), findsOneWidget);
    });

    test('the cache expires and recordNightPlan writes both states', () async {
      await UtilityTileCache.write(
        'v9',
        UtilityTileCache.night,
        'x',
        validUntil: DateTime.now().add(const Duration(hours: 1)),
      );
      expect(await UtilityTileCache.read('v9', UtilityTileCache.night), 'x');
      expect(
        await UtilityTileCache.read(
          'v9',
          UtilityTileCache.night,
          now: DateTime.now().add(const Duration(hours: 2)),
        ),
        isNull,
      );
      expect(await UtilityTileCache.read('v9', UtilityTileCache.night), isNull);
      await UtilityTileCache.recordNightPlan('v9', null);
      expect(
        await UtilityTileCache.read('v9', UtilityTileCache.night),
        'Chưa hẹn',
      );
      await UtilityTileCache.recordNightPlan(
        'v9',
        const NightPlan(state: 'armed', targetSoc: 85, wakeAt: '06:30'),
      );
      expect(
        await UtilityTileCache.read('v9', UtilityTileCache.night),
        'Đã hẹn 06:30 · 85%',
      );
    });
  });

  group('C5 AI cá nhân', () {
    Future<void> pumpAi(WidgetTester tester, {_Learning? service}) async {
      await tester.binding.setSurfaceSize(const Size(411, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            entitlementProvider.overrideWith(() => _Plan(PlanTier.ultra)),
          ],
          child: MaterialApp(
            theme: LuxeTheme.data(tier: PlanTier.ultra),
            home: PersonalAiSettingsScreen(
              vehicleId: 'car',
              service: service ?? _Learning(),
            ),
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    tearDown(() => DevView.instance.debugSet(unlocked: false, on: false));

    testWidgets('ring shows what was learned, one button per card + menu', (
      tester,
    ) async {
      DevView.instance.debugSet(unlocked: false, on: false);
      await pumpAi(tester);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('ring-count-lần sạc')))
            .data,
        '12',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('ring-count-chuyến')))
            .data,
        '77',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('pending-line-lần sạc')))
            .data,
        'Cần 3 lần sạc qua ổ Shelly · đã có 0',
      );
      expect(find.byKey(const ValueKey('train-lần sạc')), findsOneWidget);
      expect(find.byKey(const ValueKey('train-chuyến')), findsOneWidget);
      for (final unit in ['lần sạc', 'chuyến']) {
        final card = find.byKey(
          ValueKey(unit == 'lần sạc' ? 'model-card-charge' : 'model-card-trip'),
        );
        expect(
          find.descendant(of: card, matching: find.byType(FilledButton)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: card, matching: find.byType(OutlinedButton)),
          findsNothing,
        );
        await tester.tap(find.byKey(ValueKey('card-menu-$unit')));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Huấn luyện lại từ đầu'), findsOneWidget);
        await tester.tapAt(const Offset(5, 5));
        await tester.pump(const Duration(milliseconds: 400));
      }
    });

    testWidgets('the first viewport carries under 120 words', (tester) async {
      DevView.instance.debugSet(unlocked: false, on: false);
      await pumpAi(tester);
      final screen =
          const Offset(0, 0) & const Size(411, 914); // first viewport
      var words = 0;
      for (final element in find.byType(Text).evaluate()) {
        final text = element.widget as Text;
        final box = element.renderObject! as RenderBox;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        if (!rect.overlaps(screen)) continue;
        words += (text.data ?? text.textSpan?.toPlainText() ?? '')
            .trim()
            .split(RegExp(r'\s+'))
            .where((w) => w.isNotEmpty)
            .length;
      }
      expect(words, lessThan(120));
    });

    for (final outcome in [
      ('promoted', 'Đã dùng bản mới.'),
      ('rejected_worse', 'Bản mới chưa tốt hơn nên vẫn giữ bản đang dùng.'),
    ]) {
      testWidgets('after training, one plain sentence: ${outcome.$1}', (
        tester,
      ) async {
        DevView.instance.debugSet(unlocked: false, on: false);
        await pumpAi(
          tester,
          service: _Learning(pending: 3, decision: outcome.$1),
        );
        await tester.tap(find.byKey(const ValueKey('train-lần sạc')));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('training-outcome-lần sạc')),
              )
              .data,
          outcome.$2,
        );
        expect(find.textContaining('±'), findsNothing);
        expect(find.text('Xem đánh giá chi tiết'), findsNothing);
        expect(find.byKey(const ValueKey('training-verdict')), findsNothing);
      });
    }

    testWidgets(
      'start-up phase: one requirement line with the start-up threshold',
      (tester) async {
        DevView.instance.debugSet(unlocked: false, on: false);
        await pumpAi(tester, service: _Learning(startUp: true));
        expect(
          find.text('Cần 5 lần sạc qua ổ Shelly · đã có 0'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('model-learning-tag')), findsNothing);
        expect(find.textContaining('Cần '), findsOneWidget);
      },
    );

    testWidgets('after the start-up phase the pending line applies', (
      tester,
    ) async {
      DevView.instance.debugSet(unlocked: false, on: false);
      await pumpAi(tester);
      expect(find.text('Cần 3 lần sạc qua ổ Shelly · đã có 0'), findsOneWidget);
      expect(find.textContaining('Đang học'), findsNothing);
    });

    testWidgets('the technical figures only in develop mode', (tester) async {
      DevView.instance.debugSet(unlocked: false, on: false);
      await pumpAi(tester);
      expect(find.textContaining('Wh'), findsNothing);
      expect(find.textContaining('km cho 1%'), findsNothing);
    });
  });

  group('A7 and C9 details', () {
    testWidgets(
      'the guide starts when the first reading arrives on the Charge tab',
      (tester) async {
        final reading = StateProvider<bool>((ref) => false);
        var triggers = 0;
        final container = ProviderContainer(
          overrides: [
            vehicleContextProvider.overrideWith(
              (ref) => VehicleContext(
                vehicleId: 'v1',
                vehicle: VehicleModel(
                  vehicleId: 'v1',
                  currentOdo: 10,
                  currentBattery: 50,
                  hasBatteryData: ref.watch(reading),
                  stateOfHealth: 100,
                  defaultEfficiency: 0.9,
                  batteryCapacityWh: 2600,
                ),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.read(currentTabProvider.notifier).state = AppTab.charge;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: FirstReadingGuideTrigger(onTrigger: () => triggers++),
            ),
          ),
        );
        expect(triggers, 0);
        container.read(reading.notifier).state = true;
        await tester.pump();
        expect(triggers, 1);
        // Another tab in front: no trigger.
        container.read(reading.notifier).state = false;
        await tester.pump();
        container.read(currentTabProvider.notifier).state = AppTab.overview;
        container.read(reading.notifier).state = true;
        await tester.pump();
        expect(triggers, 1);
      },
    );

    testWidgets('the legend of a full battery has no target knob', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(412, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = harness()..syncCurrentSoc(100);
      await tester.pumpWidget(_screen(controller, 100));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('pin trên xe'), findsOneWidget);
      expect(find.text('mức muốn sạc'), findsNothing);
    });
  });
}
