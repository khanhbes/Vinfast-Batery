import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/data/models/smart_charger_status.dart';
import 'package:vinfast_battery/data/models/smart_charging_session.dart';
import 'package:vinfast_battery/data/services/charge_estimator.dart';
import 'package:vinfast_battery/data/services/server_charge_monitor.dart';

/// 29/11/2026: the Sạc pin screen said 03:09 and the notification 03:10 for
/// one charge: each counted from its own "now". The finish now counts from
/// when the session's % was read, so every reader names the same minute.
void main() {
  final read = DateTime.utc(2026, 11, 27, 14, 35, 0);
  final session = SmartChargingSession(
    sessionId: 's1',
    vehicleId: 'feliz',
    state: ChargingSessionState.active,
    strategy: ChargingStrategy.targetSoc,
    startSoc: 11,
    targetSoc: 100,
    predictedMinutes: 333,
    predictionSource: 'personal_physics',
    createdAt: read,
    updatedAt: read,
    aiStopAt: read.add(const Duration(minutes: 333)),
    hardDeadlineAt: read.add(const Duration(hours: 7)),
    effectiveStopAt: read.add(const Duration(hours: 7)),
    absoluteSafetyStopAt: read.add(const Duration(hours: 7)),
    shadowMode: false,
    version: 2,
    estimatedSoc: 11,
    stopMode: 'target',
    modelWhPerPct: 24,
    averagePowerW: 432,
  );
  final status = SmartChargerStatus.fromJson(const {
    'online': true,
    'energy_wh': 0,
    'relay': true,
    'power_w': 432,
    'voltage_v': 230,
    'current_a': 2.58,
  });

  test('the finish does not move with the moment it is computed', () {
    final finish = ChargeEstimator.targetFinish(
      soc: 11,
      target: 100,
      whPerPct: 24,
      powerW: 432,
      readAt: read,
    )!;
    for (final seconds in [0, 17, 44, 59]) {
      final now = read.add(Duration(seconds: seconds));
      final left = ServerChargeNotificationContent.remaining(
        session: session,
        status: status,
        now: now,
      )!;
      expect(now.add(left), finish);
    }
  });

  test('no power or no learned Wh/% gives no finish', () {
    expect(
      ChargeEstimator.targetFinish(
        soc: 11,
        target: 100,
        whPerPct: 24,
        powerW: 4,
        readAt: read,
      ),
      isNull,
    );
    expect(
      ChargeEstimator.targetFinish(
        soc: 11,
        target: 100,
        whPerPct: null,
        powerW: 432,
        readAt: read,
      ),
      isNull,
    );
  });
}
