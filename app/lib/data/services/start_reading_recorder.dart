import 'package:firebase_core/firebase_core.dart';

import 'server_smart_charger_service.dart';

/// The % (and ODO) the owner confirms on the scooter right before a charge
/// is a real reading (owner, 29/11/2026): it is saved like any other, so
/// Tổng quan shows it as just read and the next charge does not ask again.
/// The server keeps it as `charge_start`; a failure never blocks the charge.
class StartReadingRecorder {
  StartReadingRecorder._();

  /// Tests replace the network call.
  static Future<void> Function(String vehicleId, double soc, double? odoKm)?
  debugOverride;

  static Future<void> record(
    String vehicleId,
    double soc, {
    double? odoKm,
  }) async {
    final override = debugOverride;
    if (override != null) return override(vehicleId, soc, odoKm);
    if (Firebase.apps.isEmpty) return;
    ServerSmartChargerService? api;
    try {
      api = ServerSmartChargerService();
      try {
        await api.addBatteryReading(
          vehicleId,
          soc: soc,
          odoKm: odoKm,
          source: 'charge_start',
        );
      } on Object {
        // An ODO the server refuses (lower than the saved one) must not
        // lose the %.
        if (odoKm == null) rethrow;
        await api.addBatteryReading(
          vehicleId,
          soc: soc,
          source: 'charge_start',
        );
      }
    } on Object {
      // The charge still starts with this % in its draft.
    } finally {
      api?.close();
    }
  }
}
