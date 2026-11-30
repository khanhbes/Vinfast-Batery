import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/data/models/smart_charger_status.dart';
import 'package:vinfast_battery/data/models/smart_charging_session.dart';
import 'package:vinfast_battery/data/services/charging_prediction_adapter.dart';
import 'package:vinfast_battery/data/services/smart_charger_service.dart';
import 'package:vinfast_battery/features/ai/controllers/smart_charging_controller.dart';

import 'smart_charging_controller_test.dart'
    show FakeSmartChargerService, session;

/// QA 171 A2: a failed start says what is true. The plug is read once more;
/// an error with no approved copy no longer ends as the generic line.
const _relayOff = 'Chưa bật được ổ, ổ vẫn đang tắt. Thử lại sau ít phút.';
const _noReadback =
    'Chưa bật được ổ và chưa đọc lại được trạng thái. '
    'Xem thẻ ổ Shelly rồi thử lại.';

class _StartFails extends FakeSmartChargerService {
  _StartFails(this.error);
  final Object error;
  bool failing = false;
  bool readbackFails = false;
  bool relayOn = false;

  @override
  Future<SmartChargerStatus> getStatus() async {
    if (failing && readbackFails) {
      statusCalls++;
      throw const SmartChargerException('Gateway offline');
    }
    final status = await super.getStatus();
    return relayOn
        ? const SmartChargerStatus(
            online: true,
            relay: true,
            powerW: 3,
            voltageV: 230,
            currentA: 0.05,
            frequencyHz: 50,
            temperatureC: null,
            energyWh: 100,
          )
        : status;
  }

  @override
  Future<SmartChargingSession> startAutomaticSession(
    SmartChargingSessionRequest request, {
    required String idempotencyKey,
  }) async => throw error;

  @override
  Future<SmartChargingSession> manualOn(
    Duration duration, {
    required String idempotencyKey,
    required String vehicleId,
    required double currentSoc,
  }) async => throw error;
}

class _StopOffline extends FakeSmartChargerService {
  @override
  Future<SmartChargingSession> stopSession(
    String sessionId, {
    int? expectedVersion,
  }) async => throw const SmartChargerException(
    'Không thể kết nối máy chủ. Kiểm tra mạng rồi thử lại.',
    code: 'connection_failed',
    statusCode: 503,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  final now = DateTime.parse('2030-01-01T03:00:00Z');

  SmartChargingController build(FakeSmartChargerService service) =>
      SmartChargingController(
        vehicleId: 'VF-001',
        currentSoc: 20,
        estimatedCapacityWh: 3000,
        service: service,
        predictionAdapter: ChargingPredictionAdapter(
          localOnly: false,
          predictionCall:
              ({
                required vehicleId,
                required currentBattery,
                required targetBattery,
                ambientTempC,
                bool strictAi = false,
              }) async => {
                'success': true,
                'data': {
                  'predictedDurationMin': 60,
                  'modelSource': 'ai_model',
                  'confidence': 80,
                },
              },
        ),
        clock: () => now,
        autoInitialize: false,
      );

  Future<String?> failStart(_StartFails service, {required bool timed}) async {
    final controller = build(service);
    await controller.initialize();
    if (!timed) await controller.createPreview();
    final before = service.statusCalls;
    service.failing = true;
    final ok = timed
        ? await controller.manualOn(const Duration(minutes: 30))
        : await controller.start(confirmed: true);
    expect(ok, isFalse);
    expect(service.statusCalls - before, 1, reason: 'one fresh status read');
    final message = controller.state.actionError;
    controller.dispose();
    return message;
  }

  for (final timed in [false, true]) {
    final path = timed ? 'timed start' : 'Sạc AI start';

    test('$path: no approved copy and the plug is off says so', () async {
      final service = _StartFails(const SmartChargerException('boom'));
      expect(await failStart(service, timed: timed), _relayOff);
    });

    test('$path: no approved copy and no readback says so', () async {
      final service = _StartFails(const SmartChargerException('boom'))
        ..readbackFails = true;
      expect(await failStart(service, timed: timed), _noReadback);
    });

    test('$path: the plug is on, nothing claims it is off', () async {
      final service = _StartFails(const SmartChargerException('boom'))
        ..relayOn = true;
      final message = await failStart(service, timed: timed);
      expect(message, isNot(_relayOff));
      expect(message, isNot(_noReadback));
    });

    test('$path: an error with approved copy keeps it', () async {
      final service = _StartFails(const FormatException('unexpected body'));
      expect(
        await failStart(service, timed: timed),
        'Không thể bật sạc. Hãy kiểm tra kết nối và thử lại.',
      );
    });
  }

  group('A3 a failed poll or stop while a session runs', () {
    test(
      'the last readback is kept and marked stale, then refreshed',
      () async {
        final service = FakeSmartChargerService()..current = session();
        final controller = build(service);
        await controller.initialize();
        expect(controller.state.chargerStatus?.online, true);
        final syncedAt = controller.state.statusSyncedAt;
        expect(syncedAt, isNotNull);
        expect(controller.state.statusStale, isFalse);
        service.offline = true;
        await controller.refresh();
        expect(controller.state.chargerStatus?.voltageV, 230);
        expect(controller.state.statusStale, isTrue);
        expect(controller.state.statusSyncedAt, syncedAt);
        expect(controller.state.safetyWarning, isNull);
        expect(controller.state.session?.sessionId, 'session-1');
        service.offline = false;
        await controller.refresh();
        expect(controller.state.statusStale, isFalse);
        controller.dispose();
      },
    );

    test(
      'a stop that cannot reach the server is remembered until a poll',
      () async {
        final service = _StopOffline()..current = session();
        final controller = build(service);
        await controller.initialize();
        expect(await controller.stop(), isFalse);
        expect(controller.state.stopUnsent, isTrue);
        expect(controller.state.session?.sessionId, 'session-1');
        await controller.refresh();
        expect(controller.state.stopUnsent, isFalse);
        controller.dispose();
      },
    );
  });
}
