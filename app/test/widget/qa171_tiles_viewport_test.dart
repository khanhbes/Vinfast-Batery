import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/providers/app_providers.dart';
import 'package:vinfast_battery/core/providers/entitlement_provider.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/features/utilities/utilities_screen.dart';

/// Loads the real Roboto, which stays loaded for the rest of the file: kept
/// apart from the other QA 171 tests so their text metrics do not change.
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
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // Device (Xiaomi, 411x914): a 91 dp top bar and an 82 dp bottom bar leave
  // 741 dp for the list.
  testWidgets(
    'C4: the last tile is fully visible in the 741 dp the phone gives',
    (tester) async {
      if (!await _loadRoboto(tester)) {
        markTestSkipped('Roboto is not in the Flutter SDK cache');
        return;
      }
      const available = 914.0 - 91 - 82;
      await _pumpUtilities(tester, height: available);
      final bottom = tester
          .getRect(find.byKey(const ValueKey('utilities-tips')))
          .bottom;
    expect(bottom, lessThanOrEqualTo(available - 8));
    },
  );
}
