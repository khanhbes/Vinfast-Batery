import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/app_state_providers.dart';
import '../../core/providers/entitlement_provider.dart';
import '../../core/providers/vehicle_providers.dart';
import '../../core/services/app_error_reporter.dart';
import '../../data/models/entitlement.dart';
import '../../data/services/notification_service.dart';
import '../../data/services/shelly_connection_coordinator.dart';
import '../utilities/utility_tile_cache.dart';
import 'night_charging_screen.dart';
import 'night_nudge.dart';

/// What the scheduler needs to know about the selected vehicle.
@immutable
class NightNudgeInputs {
  const NightNudgeInputs({
    required this.vehicleId,
    required this.enabled,
    required this.allowed,
    required this.shellyLinked,
    required this.hasBatteryData,
    required this.soc,
    required this.charging,
  });

  final String vehicleId;
  final bool enabled;
  final bool allowed;
  final bool shellyLinked;
  final bool hasBatteryData;
  final num soc;
  final bool charging;
}

/// QA 171 A5 (owner's decision): a real notification at 21:00. The app keeps
/// at most one pending local notification, for the next 21:00, and only while
/// every condition of the evening card holds (except the time window and
/// "dismissed"). Otherwise it is cancelled. The plan state is asked of the
/// server only when the local conditions already hold; unknown never schedules.
class NightNudgeScheduler {
  NightNudgeScheduler({
    required this.inputs,
    required this.planFree,
    NotificationService? notifications,
    DateTime Function()? clock,
  }) : _notifications = notifications ?? NotificationService(),
       _clock = clock ?? DateTime.now;

  /// Null: no vehicle to speak of (nothing is scheduled).
  final Future<NightNudgeInputs?> Function() inputs;

  /// True: no plan is armed or started. Null: the server did not say.
  final Future<bool?> Function(String vehicleId) planFree;

  final NotificationService _notifications;
  final DateTime Function() _clock;

  /// At most one run per 30 s unless forced (the switch, a plan change).
  static const minGap = Duration(seconds: 30);

  DateTime? _lastRunAt;
  Timer? _trailing;
  bool _running = false;
  bool _runAgain = false;
  String? _signature;
  bool _disposed = false;

  Future<void> request({bool force = false}) async {
    if (_disposed) return;
    final last = _lastRunAt;
    final now = _clock();
    if (!force && last != null && now.difference(last) < minGap) {
      _trailing ??= Timer(minGap - now.difference(last), () {
        _trailing = null;
        unawaited(request());
      });
      return;
    }
    _trailing?.cancel();
    _trailing = null;
    if (_running) {
      _runAgain = true;
      return;
    }
    _running = true;
    _lastRunAt = now;
    try {
      await _run(force: force);
    } on Object catch (error, stack) {
      AppErrorReporter.report(error, stack, source: 'NightNudgeScheduler');
    } finally {
      _running = false;
    }
    if (_runAgain && !_disposed) {
      _runAgain = false;
      unawaited(request(force: true));
    }
  }

  Future<void> _run({required bool force}) async {
    final now = _clock();
    final input = await inputs();
    if (input == null) return _cancel();
    DateTime? at(bool? free) => NightNudge.nextNotification(
      now: now,
      enabled: input.enabled,
      allowed: input.allowed,
      shellyLinked: input.shellyLinked,
      hasBatteryData: input.hasBatteryData,
      soc: input.soc,
      charging: input.charging,
      planFree: free,
    );
    // The plan is read only once everything local already holds.
    if (at(true) == null) return _cancel();
    final when = at(await planFree(input.vehicleId));
    if (when == null) return _cancel();
    final soc = input.soc.round();
    final signature = '${input.vehicleId}|$soc|${when.toIso8601String()}';
    if (!force && signature == _signature) return;
    final ok = await _notifications.scheduleNightNudge(
      vehicleId: input.vehicleId,
      soc: soc,
      at: when,
    );
    _signature = ok ? signature : null;
  }

  Future<void> _cancel() async {
    _signature = null;
    await _notifications.cancelNightNudge();
  }

  void dispose() {
    _disposed = true;
    _trailing?.cancel();
  }
}

final nightNudgeSchedulerProvider = Provider<NightNudgeScheduler>((ref) {
  final scheduler = NightNudgeScheduler(
    inputs: () async {
      if (Firebase.apps.isEmpty) return null;
      final id = ref.read(selectedVehicleIdProvider);
      if (id.isEmpty) return null;
      final vehicle = ref.read(vehicleProvider(id)).valueOrNull;
      if (vehicle == null) return null;
      final link = ShellyConnectionCoordinator.shared.current;
      return NightNudgeInputs(
        vehicleId: id,
        enabled: await NightNudge.isEnabled(),
        allowed: ref
            .read(entitlementProvider)
            .allows(PremiumFeature.nightCharging),
        shellyLinked: link.isLinked || link.serverBinding != null,
        hasBatteryData: vehicle.hasBatteryData,
        soc: vehicle.currentBattery,
        charging: ref.read(chargingEstimateProvider(id)) != null,
      );
    },
    planFree: (vehicleId) async {
      try {
        final plan = await ref.read(nightChargingApiProvider).get(vehicleId);
        await UtilityTileCache.recordNightPlan(vehicleId, plan);
        return !(plan?.armed == true || plan?.state == 'started');
      } on Object {
        return null;
      }
    },
  );
  ref.onDispose(scheduler.dispose);
  return scheduler;
});

/// Re-runs the scheduler when the vehicle, its reading or charging state, the
/// plan allowance changes, and when the app comes back to the foreground.
/// Draws nothing.
class NightNudgeHost extends ConsumerStatefulWidget {
  const NightNudgeHost({super.key});

  @override
  ConsumerState<NightNudgeHost> createState() => _NightNudgeHostState();
}

class _NightNudgeHostState extends ConsumerState<NightNudgeHost>
    with WidgetsBindingObserver {
  String? _vehicleId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _request());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _request();
  }

  void _request() {
    if (mounted) unawaited(ref.read(nightNudgeSchedulerProvider).request());
  }

  @override
  Widget build(BuildContext context) {
    final id = ref.watch(selectedVehicleIdProvider);
    if (id != _vehicleId) {
      _vehicleId = id;
      WidgetsBinding.instance.addPostFrameCallback((_) => _request());
    }
    ref.listen(
      entitlementProvider.select(
        (plan) => plan.allows(PremiumFeature.nightCharging),
      ),
      (previous, next) => _request(),
    );
    // No selected vehicle: nothing vehicle-scoped to watch.
    if (id.isEmpty) return const SizedBox.shrink();
    ref.listen(
      vehicleProvider(id).select(
        (v) => (v.valueOrNull?.currentBattery, v.valueOrNull?.hasBatteryData),
      ),
      (previous, next) => _request(),
    );
    ref.listen(
      chargingEstimateProvider(id).select((estimate) => estimate != null),
      (previous, next) => _request(),
    );
    return const SizedBox.shrink();
  }
}
