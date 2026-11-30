import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/models/onboarding_draft.dart';
import 'package:vinfast_battery/core/services/onboarding_service.dart';

import 'dart:io';

/// QA 171: one tap on "Hoàn tất" made two commit requests: the wizard's own
/// and one from the shell's pending-draft sync, which rebuilt meanwhile and
/// read the same finalized draft.
class _NeverCalled extends OnboardingService {
  int calls = 0;

  @override
  Future<OnboardingDraft?> loadDraft(String uid) async {
    calls++;
    return null;
  }
}

void main() {
  test(
    'the pending-draft sync stands aside while the wizard commits',
    () async {
      final service = _NeverCalled();
      final coordinator = OnboardingSyncCoordinator(service: service)
        ..manualCommitInFlight = true;
      expect(await coordinator.syncIfPending('u1', force: true), isNull);
      expect(service.calls, 0);
    },
  );

  test('the wizard sets the guard around its whole commit', () {
    final source = File(
      'lib/features/auth/onboarding_chat_screen.dart',
    ).readAsStringSync();
    expect(
      source,
      contains('OnboardingSyncCoordinator.shared.manualCommitInFlight = true;'),
    );
    expect(
      source,
      contains(
        'OnboardingSyncCoordinator.shared.manualCommitInFlight = false;',
      ),
    );
  });
}
