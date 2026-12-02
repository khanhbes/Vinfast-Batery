import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/providers/app_state_providers.dart';
import '../../../core/providers/vehicle_context_provider.dart';
import '../../../core/services/assistant_context_coordinator.dart';
import '../../auth/auth_providers.dart';
import '../../notifications/notification_center_screen.dart';
import '../../utilities/utilities_screen.dart';
import 'event_suggestions.dart';
import 'suggestion_service.dart';

/// QA 172 GĐ4 (owner's choice): Pinova Bot's bubbles about real events.
/// The sources are what the phone already reads: the inbox the server
/// writes (finished charges, Giám sát sạc warnings, `notificationsProvider`)
/// and the selected vehicle's milestones (the Bảo dưỡng query,
/// `utilitiesMaintenanceProvider`). [EventBubbles] decides whether to speak.
/// The floating bot keeps this alive.
final assistantEventsProvider = Provider<void>((ref) {
  // Widget tests and a failed start: no Firebase, no sources, no timers.
  if (Firebase.apps.isEmpty) return;
  final uid = ref.watch(currentUidProvider);
  final vehicleId = ref.watch(
    vehicleContextProvider.select((context) => context.vehicleId),
  );
  if (uid == null || uid.isEmpty) return;
  final bubbles = EventBubbles(
    coordinator: ref.read(assistantContextCoordinatorProvider),
    limiter: ref.read(suggestionServiceProvider),
    log: EventSuggestionLog(uid),
  );

  void evaluate() {
    // Not while the app is in the background: an event told there would
    // count as said.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    final vehicle = ref.read(vehicleContextProvider).vehicle;
    final id = vehicle?.vehicleId;
    unawaited(
      bubbles.tell(
        currentTab: () => ref.read(currentTabProvider),
        charging:
            id != null &&
            ref.read(activeChargingSessionProvider).forVehicle(id) != null,
        vehicleId: id,
        // The Bảo dưỡng screen's rule: 0 km is an ODO nobody entered.
        odoKm: vehicle != null && vehicle.hasOdoData && vehicle.currentOdo > 0
            ? vehicle.currentOdo
            : null,
        inbox: ref.read(notificationsProvider(uid)).valueOrNull ?? const [],
        tasks: id == null
            ? const []
            : ref.read(utilitiesMaintenanceProvider(id)).valueOrNull ??
                  const [],
      ),
    );
  }

  ref.listen(
    notificationsProvider(uid),
    (_, _) => evaluate(),
    fireImmediately: true,
  );
  if (vehicleId.isNotEmpty) {
    ref.listen(
      utilitiesMaintenanceProvider(vehicleId),
      (_, _) => evaluate(),
      fireImmediately: true,
    );
  }
  // Away from the Sạc pin tab the bubble that waited can come.
  ref.listen<int>(currentTabProvider, (_, _) => evaluate());
  // Back from the background: a charge that ended meanwhile is told now,
  // not only after the next tab change.
  final lifecycle = AppLifecycleListener(onResume: evaluate);
  ref.onDispose(lifecycle.dispose);
});
