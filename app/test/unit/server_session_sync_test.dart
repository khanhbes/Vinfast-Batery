import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/services/active_charging_session_coordinator.dart';
import 'package:vinfast_battery/data/models/smart_charging_session.dart';

/// 29/11/2026: Tổng quan said "Sạc ngay" during a server-run charge. The
/// coordinator read only ChargeLogs (100 documents in random-id order, and
/// the server writes no session map there); it now also reads the server's
/// own `users/{uid}/smartChargingSessions` record, which carries the %.
void main() {
  final now = DateTime.utc(2026, 11, 27, 14, 35);

  Map<String, dynamic> serverDoc({String state = 'active', double? soc = 11}) {
    final session = SmartChargingSession(
      sessionId: 's-new',
      vehicleId: 'feliz',
      state: ChargingSessionState.active,
      strategy: ChargingStrategy.targetSoc,
      startSoc: 11,
      targetSoc: 100,
      predictedMinutes: 333,
      predictionSource: 'personal_physics',
      createdAt: now,
      updatedAt: now,
      aiStopAt: now.add(const Duration(minutes: 333)),
      hardDeadlineAt: now.add(const Duration(hours: 7)),
      effectiveStopAt: now.add(const Duration(hours: 7)),
      absoluteSafetyStopAt: now.add(const Duration(hours: 7)),
      shadowMode: false,
      version: 3,
      estimatedSoc: soc,
      stopMode: 'target',
    );
    // As the server stores it: the session's snake_case map plus owner.
    // The app's enum has no "unknown"; the server's record can.
    return {...session.toJson(), 'state': state, 'owner_uid': 'u1'};
  }

  test('a running server session gives the vehicle and its estimate', () {
    final snap = ActiveChargingSessionSnapshot.fromServerSession(
      'u1',
      's-new',
      serverDoc(soc: 11.4),
    )!;
    expect(snap.vehicleId, 'feliz');
    expect(snap.isActive, isTrue);
    expect(snap.targetSoc, 100);
    expect(snap.session?.estimatedSoc, 11.4);
  });

  test('ended or unknown sessions do not show as charging %', () {
    expect(
      ActiveChargingSessionSnapshot.fromServerSession(
        'u1',
        's-new',
        serverDoc(state: 'completed'),
      ),
      isNull,
    );
    final unknown = ActiveChargingSessionSnapshot.fromServerSession(
      'u1',
      's-new',
      serverDoc(state: 'unknown'),
    )!;
    expect(unknown.isActive, isTrue);
    expect(unknown.session, isNull);
  });

  test('the server record wins over the ChargeLogs copy of a session', () {
    final server = ActiveChargingSessionSnapshot.fromServerSession(
      'u1',
      's-new',
      serverDoc(),
    )!;
    final log = ActiveChargingSessionSnapshot(
      uid: 'u1',
      sessionId: 's-new',
      vehicleId: 'feliz',
      state: 'active',
      relay: true,
      targetSoc: 100,
      updatedAt: now,
      source: 'shelly_smart_charging',
    );
    final other = ActiveChargingSessionSnapshot(
      uid: 'u1',
      sessionId: 's-old',
      vehicleId: 'evo',
      state: 'active',
      relay: true,
      targetSoc: 80,
      updatedAt: now.subtract(const Duration(minutes: 1)),
      source: 'shelly_smart_charging',
    );
    final merged = ActiveChargingSessionSnapshot.merge([server], [log, other]);
    expect(merged.map((s) => s.sessionId), ['s-new', 's-old']);
    expect(merged.first.session, isNotNull);
  });

  test('idle_since means the plug is on but the scooter takes no power', () {
    final idle = ActiveChargingSessionSnapshot.fromServerSession('u1', 's', {
      ...serverDoc(),
      'idle_since': now.toIso8601String(),
    })!;
    expect(idle.notDrawing, isTrue);
    expect(idle.isStarting, isFalse);
    final drawing = ActiveChargingSessionSnapshot.fromServerSession(
      'u1',
      's',
      serverDoc(),
    )!;
    expect(drawing.notDrawing, isFalse);
    final arming = ActiveChargingSessionSnapshot.fromServerSession(
      'u1',
      's',
      serverDoc(state: 'arming'),
    )!;
    expect(arming.isStarting, isTrue);
    expect(arming.notDrawing, isFalse);
  });
}
