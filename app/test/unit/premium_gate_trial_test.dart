import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/features/premium/premium_gate.dart';

/// Device check 27/11/2026: the locked-feature sheet promised a 7-day trial
/// to a Pro account the Premium page offers none; it follows the same rule.
void main() {
  Entitlement plan(Map<String, Object?> extra) =>
      Entitlement.fromMap({'tier': 'free', 'status': 'none', ...extra});

  test('no trial left: no trial promised', () {
    final text = PremiumGate.upgradeMessage(
      PremiumFeature.nightCharging,
      plan({'trialAvailable': false}),
    );
    expect(text, 'Tính năng này có trong gói Ultra.');
  });

  test('a trial left: its length comes from the server', () {
    final text = PremiumGate.upgradeMessage(
      PremiumFeature.nightCharging,
      plan({'trialAvailable': true, 'trialDays': 5}),
    );
    expect(text, contains('dùng thử Ultra miễn phí 5 ngày'));
  });

  test('a paid plan: no trial, as on the Premium page', () {
    final text = PremiumGate.upgradeMessage(
      PremiumFeature.nightCharging,
      plan({'tier': 'pro', 'status': 'active', 'trialAvailable': true}),
    );
    expect(text, 'Tính năng này có trong gói Ultra.');
  });

  testWidgets('a locked entry is its own TalkBack button the size of the '
      'tile', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            // A taller labelled parent, as the Utilities grid: the label
            // used to land on it.
            body: Semantics(
              container: true,
              label: 'Lưới',
              child: const SizedBox(
                height: 500,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    PremiumLocked(
                      feature: PremiumFeature.nightCharging,
                      allowed: false,
                      child: SizedBox(width: 200, height: 120),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final node = tester.getSemantics(
      find.bySemanticsLabel('Sạc đêm an toàn, cần gói Ultra'),
    );
    final data = node.getSemanticsData();
    expect(data.hasAction(SemanticsAction.tap), isTrue);
    expect(data.flagsCollection.isButton, isTrue);
    expect(node.rect.height, lessThanOrEqualTo(130));
    handle.dispose();
  });
}
