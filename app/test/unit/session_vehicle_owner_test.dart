import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/services/session_service.dart';

/// Device check 27/11/2026: after signing out and creating a new account,
/// the app read learning status and health once with the previous account's
/// vehicle (two 403 `vehicleForbidden`). The saved vehicle belongs to the
/// account that chose it.
void main() {
  String? uid;
  final original = SessionService.currentUid;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SessionService.currentUid = () => uid;
  });
  tearDown(() => SessionService.currentUid = original);

  test('the account that chose the vehicle gets it back', () async {
    uid = 'owner-a';
    await SessionService().setSelectedVehicleId('veh-a');
    expect(await SessionService().getSelectedVehicleId(), 'veh-a');
  });

  test('another account does not get it', () async {
    uid = 'owner-a';
    await SessionService().setSelectedVehicleId('veh-a');
    uid = 'owner-b';
    expect(await SessionService().getSelectedVehicleId(), isNull);
  });

  test('a pick made after sign-out is not saved', () async {
    uid = 'owner-a';
    await SessionService().setSelectedVehicleId('veh-a');
    await SessionService().clearSession();
    uid = null;
    await SessionService().setSelectedVehicleId('veh-a');
    uid = 'owner-b';
    expect(await SessionService().getSelectedVehicleId(), isNull);
  });

  test('a value saved before the tag existed is still returned', () async {
    FlutterSecureStorage.setMockInitialValues({
      'session.selected_vehicle_id': 'veh-old',
    });
    uid = 'owner-a';
    expect(await SessionService().getSelectedVehicleId(), 'veh-old');
  });
}
