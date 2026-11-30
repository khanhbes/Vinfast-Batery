import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/models/vehicle_context.dart';
import 'package:vinfast_battery/core/providers/app_providers.dart';
import 'package:vinfast_battery/core/services/guide_registry.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/navigation/app_navigation.dart';

/// QA 171 A7: the first reading saved from the reading sheet, on the Sạc pin
/// tab. The vehicle changes while the sheet is still on top and the dial does
/// not exist yet; the guide must start once both are over.
void main() {
  final reading = StateProvider<bool>((ref) => false);
  final dialBuilt = ValueNotifier<bool>(false);
  late ProviderContainer container;
  var ready = 0;
  List<CoachMarkStep>? seen;

  Future<void> pumpHost(WidgetTester tester) async {
    ready = 0;
    seen = null;
    dialBuilt.value = false;
    container = ProviderContainer(
      overrides: [
        vehicleContextProvider.overrideWith(
          (ref) => VehicleContext(
            vehicleId: 'v1',
            vehicle: VehicleModel(
              vehicleId: 'v1',
              currentOdo: 10,
              currentBattery: 55,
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
          home: Scaffold(
            body: Stack(
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: dialBuilt,
                  builder: (context, built, _) => Column(
                    children: [
                      SizedBox(key: GuideRegistry.keyChargeMode, height: 40),
                      if (built) ...[
                        SizedBox(
                          key: GuideRegistry.keyChargeSocInput,
                          height: 80,
                        ),
                        SizedBox(key: GuideRegistry.keyChargeStart, height: 48),
                      ],
                    ],
                  ),
                ),
                FirstReadingGuideTrigger(
                  onReady: (steps) {
                    ready++;
                    seen = steps;
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> saveReadingFromSheet(WidgetTester tester) async {
    final context = tester.element(find.byType(Scaffold));
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        builder: (_) => const SizedBox(height: 200, child: Text('sheet')),
      ),
    );
    await tester.pumpAndSettle();
    // The vehicle stream emits the reading under the open sheet.
    container.read(reading.notifier).state = true;
    await tester.pump(const Duration(milliseconds: 100));
    expect(ready, 0, reason: 'a sheet is still above the tab');
    Navigator.of(context).pop();
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 150));
    expect(ready, 0, reason: 'the dial is not built yet');
    dialBuilt.value = true;
    await tester.pump();
  }

  testWidgets('the guide starts after the sheet closes and the dial is built', (
    tester,
  ) async {
    await pumpHost(tester);
    await saveReadingFromSheet(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(ready, 1);
    expect(seen, hasLength(3));
    await tester.pump(const Duration(seconds: 5));
    expect(ready, 1, reason: 'once only');
  });

  testWidgets('it does not start when the tab is not current', (tester) async {
    await pumpHost(tester);
    container.read(currentTabProvider.notifier).state = AppTab.overview;
    await saveReadingFromSheet(tester);
    await tester.pump(const Duration(seconds: 4));
    expect(ready, 0);
  });

  testWidgets('it stops waiting after about three seconds', (tester) async {
    await pumpHost(tester);
    container.read(reading.notifier).state = true;
    await tester.pump(const Duration(seconds: 4));
    dialBuilt.value = true;
    await tester.pump(const Duration(seconds: 2));
    expect(ready, 0);
  });

  testWidgets('leaving the tab while waiting stops it', (tester) async {
    await pumpHost(tester);
    container.read(reading.notifier).state = true;
    await tester.pump(const Duration(milliseconds: 500));
    container.read(currentTabProvider.notifier).state = AppTab.utilities;
    dialBuilt.value = true;
    await tester.pump(const Duration(seconds: 2));
    expect(ready, 0);
  });
}
