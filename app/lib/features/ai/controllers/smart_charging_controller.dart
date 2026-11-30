import 'dart:async';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../data/models/smart_charger_status.dart';
import '../../../data/models/smart_charge_history.dart';
import '../../../data/models/smart_charge_cost.dart';
import '../../../data/models/smart_charger_capabilities.dart';
import '../../../data/models/smart_charging_session.dart';
import '../../../data/repositories/charge_log_repository.dart';
import '../../../data/services/charge_estimator.dart';
import '../../../data/services/server_charge_monitor.dart';
import '../../../data/services/charging_prediction_adapter.dart';
import '../../../data/services/smart_charger_service.dart';
import '../../../core/services/smart_charge_remote_events.dart';
import '../../../data/services/shelly_connection_coordinator.dart';
import '../../../data/services/smart_charge_telemetry_foreground_service.dart';
import '../../../data/services/smart_charge_energy_accumulator.dart';
import '../../../data/services/smart_charge_preferences_service.dart';
import '../../../data/services/smart_charge_report_service.dart';
import '../../../data/services/shelly_charge_log_service.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/repositories/smart_charger_repository.dart';
import '../../../data/models/vinfast_model_spec.dart';
import '../../../data/repositories/vehicle_spec_repository.dart';
import '../../../core/services/notification_center_service.dart';
import '../../../core/services/app_error_reporter.dart';
import '../../../core/widgets/app_popup.dart';
import '../../achievements/services/achievement_signals.dart';
import '../../../core/services/connection_coordinator.dart';
import '../../../data/services/charging_training_sync_service.dart';

typedef SmartChargingNotificationSink =
    Future<void> Function(SmartChargingSession session);
typedef SmartChargingLogSink =
    Future<void> Function(SmartChargingSession session);
typedef SmartChargingReminderScheduler =
    Future<void> Function(
      DateTime scheduledAt,
      int targetPercent, {
      String? vehicleId,
      String? sessionId,
    });

enum SmartChargingViewPhase {
  loading,
  editing,
  preview,
  starting,
  active,
  stopping,
  error,
}

enum ChargerDisplayState { connecting, charging, off, offline, error }

class SmartChargingUiState {
  const SmartChargingUiState({
    required this.phase,
    required this.draft,
    required this.now,
    this.preview,
    this.session,
    this.chargerStatus,
    this.history = const [],
    this.gatewayError,
    this.sessionError,
    this.historyError,
    this.historyStatus = SmartChargeHistoryStatus.loading,
    this.telemetryStatus = SmartChargeTelemetryStatus.idle,
    this.historySyncedAt,
    this.actionError,
    this.safetyWarning,
    this.refreshing = false,
    this.capabilities = SmartChargerCapabilities.unavailable,
    this.connectionState = const ChargingConnectionState(),
    this.preferences,
    this.livePowerSamples = const [],
    this.statusSyncedAt,
    this.linkLostSince,
    this.statusStale = false,
    this.stopUnsent = false,
  });

  final SmartChargingViewPhase phase;
  final SmartChargingPlanDraft draft;
  final SmartChargingPlanPreview? preview;
  final SmartChargingSession? session;
  final SmartChargerStatus? chargerStatus;
  final List<SmartChargingSession> history;

  /// Hardware/transport error. `gatewayError` is retained as a wire-compatible
  /// legacy alias for older consumers; new UI should use this name.
  String? get chargerError => gatewayError;
  final String? gatewayError;
  final String? sessionError;
  final String? historyError;
  final SmartChargeHistoryStatus historyStatus;
  final SmartChargeTelemetryStatus telemetryStatus;
  final DateTime? historySyncedAt;
  final String? actionError;
  final String? safetyWarning;
  final bool refreshing;
  final SmartChargerCapabilities capabilities;
  final ChargingConnectionState connectionState;
  final SmartChargePreferences? preferences;
  final List<double> livePowerSamples;
  final DateTime? statusSyncedAt;
  final DateTime now;

  /// Task 126: the server lost the Shelly while charging (ride-through). The
  /// charge continues on the device timer; [chargerStatus] keeps the last
  /// verified reading.
  final DateTime? linkLostSince;

  /// QA 171 A3: the last poll failed, so [chargerStatus] is the last good
  /// readback (from [statusSyncedAt]). Display only: it never raises a safety
  /// warning or drives a decision.
  final bool statusStale;

  /// QA 171 A3: a stop could not be sent for lack of a connection; the plug
  /// stays on until its own timer. Cleared by a good poll or a stop.
  final bool stopUnsent;

  /// Pure hardware-derived charger status for UI representation
  ChargerDisplayState get displayState {
    if (phase == SmartChargingViewPhase.loading ||
        phase == SmartChargingViewPhase.starting ||
        phase == SmartChargingViewPhase.stopping ||
        refreshing) {
      return ChargerDisplayState.connecting;
    }
    if (chargerError != null && chargerStatus == null) {
      return ChargerDisplayState.error;
    }
    final status = chargerStatus;
    if (status == null || !status.online) {
      return ChargerDisplayState.offline;
    }
    if (status.relay) {
      return ChargerDisplayState.charging;
    }
    return ChargerDisplayState.off;
  }

  /// "Còn ~X · xong ~HH:mm" for the running session (Task 122): estimated
  /// SOC + capacity + the Shelly power measured right now. Null until real
  /// measurements exist; the device timer remains the actual cutoff.
  /// Below this the scooter charger is not (yet) really charging.
  static const double minMeasuredPowerW = 60;

  /// What "còn lại" means on the card and the floating pill alike: a target
  /// charge counts down to the target (measured power, else the server's
  /// plan) and never past the Shelly ceiling; a timed charge follows the
  /// device timer.
  Duration? get displayRemaining {
    final running = session;
    if (running == null) return null;
    final timer = chargerStatus?.timerRemainingAt(now);
    if (!running.isTargetMode) return timer ?? running.remaining(now);
    final ceiling = running.effectiveStopAt.difference(now);
    // Same finish as the notification (ServerChargeNotificationContent).
    final finish = ChargeEstimator.targetFinish(
      soc: running.estimatedSoc,
      target: running.targetSoc,
      whPerPct: running.modelWhPerPct,
      powerW:
          ChargeEstimator.medianChargingPower(livePowerSamples) ??
          running.averagePowerW,
      readAt: running.updatedAt,
    );
    var left =
        finish?.difference(now) ??
        remainingEstimate?.duration ??
        running.aiStopAt.difference(now);
    if (left > ceiling) left = ceiling;
    return left.isNegative ? Duration.zero : left;
  }

  ChargeEstimate? get remainingEstimate {
    final running = session;
    if (running == null || running.state.isTerminal) return null;
    final soc = running.estimatedSoc;
    if (soc == null) return null;
    final capacity =
        running.effectiveCapacityWh ??
        running.nominalCapacityWh ??
        (draft.estimatedCapacityWh > 0 ? draft.estimatedCapacityWh : null);
    final measured =
        ChargeEstimator.medianChargingPower(livePowerSamples) ??
        // Target charge: the server's power estimate until samples arrive.
        (running.isTargetMode ? running.averagePowerW : null);
    final whPerPct = running.modelWhPerPct;
    // 0 W right after ON (no reading yet) used to give the 600-minute cap,
    // i.e. "09:59:57 · lúc 21:19" for a ~1 h charge (Task 127).
    if ((capacity == null && whPerPct == null) ||
        measured == null ||
        measured < minMeasuredPowerW) {
      return null;
    }
    return ChargeEstimator.estimate(
      currentSoc: soc,
      targetSoc: running.targetSoc,
      capacityWh: capacity ?? whPerPct! * 100 * ChargeEstimator.efficiency,
      powerW: measured,
      powerSource: ChargePowerSource.measuredLive,
      now: now,
      whPerPercent: whPerPct,
    );
  }

  /// Active session determined by physical relay verification
  bool get hasActiveSession {
    if (session != null && !session!.state.isTerminal) {
      return true;
    }
    // Also consider active if relay is physically ON and charger is online
    if (chargerStatus?.online == true && chargerStatus?.relay == true) {
      return true;
    }
    return false;
  }

  SmartChargingUiState copyWith({
    SmartChargingViewPhase? phase,
    SmartChargingPlanDraft? draft,
    Object? preview = _unset,
    Object? session = _unset,
    Object? chargerStatus = _unset,
    List<SmartChargingSession>? history,
    Object? gatewayError = _unset,
    Object? sessionError = _unset,
    Object? historyError = _unset,
    SmartChargeHistoryStatus? historyStatus,
    SmartChargeTelemetryStatus? telemetryStatus,
    Object? historySyncedAt = _unset,
    Object? actionError = _unset,
    Object? safetyWarning = _unset,
    bool? refreshing,
    SmartChargerCapabilities? capabilities,
    ChargingConnectionState? connectionState,
    Object? preferences = _unset,
    List<double>? livePowerSamples,
    Object? statusSyncedAt = _unset,
    DateTime? now,
    Object? linkLostSince = _unset,
    bool? statusStale,
    bool? stopUnsent,
  }) => SmartChargingUiState(
    phase: phase ?? this.phase,
    draft: draft ?? this.draft,
    preview: identical(preview, _unset)
        ? this.preview
        : preview as SmartChargingPlanPreview?,
    session: identical(session, _unset)
        ? this.session
        : session as SmartChargingSession?,
    chargerStatus: identical(chargerStatus, _unset)
        ? this.chargerStatus
        : chargerStatus as SmartChargerStatus?,
    history: history ?? this.history,
    gatewayError: identical(gatewayError, _unset)
        ? this.gatewayError
        : gatewayError as String?,
    sessionError: identical(sessionError, _unset)
        ? this.sessionError
        : sessionError as String?,
    historyError: identical(historyError, _unset)
        ? this.historyError
        : historyError as String?,
    historyStatus: historyStatus ?? this.historyStatus,
    telemetryStatus: telemetryStatus ?? this.telemetryStatus,
    historySyncedAt: identical(historySyncedAt, _unset)
        ? this.historySyncedAt
        : historySyncedAt as DateTime?,
    actionError: identical(actionError, _unset)
        ? this.actionError
        : actionError as String?,
    safetyWarning: identical(safetyWarning, _unset)
        ? this.safetyWarning
        : safetyWarning as String?,
    refreshing: refreshing ?? this.refreshing,
    capabilities: capabilities ?? this.capabilities,
    connectionState: connectionState ?? this.connectionState,
    preferences: identical(preferences, _unset)
        ? this.preferences
        : preferences as SmartChargePreferences?,
    livePowerSamples: livePowerSamples ?? this.livePowerSamples,
    statusSyncedAt: identical(statusSyncedAt, _unset)
        ? this.statusSyncedAt
        : statusSyncedAt as DateTime?,
    now: now ?? this.now,
    linkLostSince: identical(linkLostSince, _unset)
        ? this.linkLostSince
        : linkLostSince as DateTime?,
    statusStale: statusStale ?? this.statusStale,
    stopUnsent: stopUnsent ?? this.stopUnsent,
  );
}

const _unset = Object();

class SmartChargingController extends StateNotifier<SmartChargingUiState> {
  /// A session that just started gets a fresh clock: `now` only ticks while
  /// one runs, so the first frame computed "còn lại" from a minutes-old
  /// `now` (QA 130: 00:33:22 shown for a 30-minute charge).
  @override
  set state(SmartChargingUiState value) {
    final started = value.hasActiveSession && !super.state.hasActiveSession;
    super.state = started ? value.copyWith(now: _clock()) : value;
  }

  static const String lastTargetSocKeyPrefix = 'smart_charge_last_target_soc_';
  static const String legacyLastTargetSocKey = 'smart_charge_last_target_soc';

  String get _lastTargetSocKey =>
      '$lastTargetSocKeyPrefix${state.draft.vehicleId}';

  SmartChargingController({
    required String vehicleId,
    required double currentSoc,
    double estimatedCapacityWh = 0,
    SmartChargerService? service,
    SmartChargerRepository? repository,
    ChargingPredictionAdapter? predictionAdapter,
    DateTime Function()? clock,
    SmartChargingNotificationSink? notificationSink,
    SmartChargingLogSink? logSink,
    SmartChargingReminderScheduler? reminderScheduler,
    Future<void> Function()? reminderCanceller,
    ConnectionCoordinator? connectionCoordinator,
    ChargingTrainingSyncService? trainingSyncService,
    SmartChargePreferencesService? preferencesService,
    SmartChargeReportService? reportService,
    bool autoInitialize = true,
  }) : _repository =
           repository ??
           (service == null && predictionAdapter == null
               ? null
               : DirectSmartChargerRepository(
                   service ?? SmartChargerService(),
                   predictionAdapter ?? ChargingPredictionAdapter(),
                 )),
       _clock = clock ?? DateTime.now,
       _notificationSink = notificationSink,
       _logSink = logSink,
       _reminderScheduler = reminderScheduler,
       _reminderCanceller = reminderCanceller,
       _connectionCoordinator =
           connectionCoordinator ?? ConnectionCoordinator(),
       _trainingSyncService =
           trainingSyncService ?? ChargingTrainingSyncService(),
       _preferencesService =
           preferencesService ?? SmartChargePreferencesService(),
       _reportService = reportService ?? SmartChargeReportService(),
       super(
         SmartChargingUiState(
           phase: SmartChargingViewPhase.loading,
           draft: SmartChargingPlanDraft(
             vehicleId: vehicleId,
             currentSoc: currentSoc,
             targetSoc: _defaultTargetSoc(currentSoc),
             hardDeadlineAt: (clock ?? DateTime.now)().add(
               SmartChargerService.maxSessionDuration,
             ),
             strategy: ChargingStrategy.targetSoc,
             estimatedCapacityWh: estimatedCapacityWh,
           ),
           now: (clock ?? DateTime.now)(),
         ),
       ) {
    if (autoInitialize) unawaited(initialize());
  }

  SmartChargerRepository? _repository;
  final DateTime Function() _clock;
  final SmartChargingNotificationSink? _notificationSink;
  final SmartChargingLogSink? _logSink;
  final SmartChargingReminderScheduler? _reminderScheduler;
  final Future<void> Function()? _reminderCanceller;
  final ConnectionCoordinator _connectionCoordinator;
  final ChargingTrainingSyncService _trainingSyncService;
  final SmartChargePreferencesService _preferencesService;
  final SmartChargeReportService _reportService;

  /// Read-only snapshot for screens that are not mounted through Provider.
  SmartChargingUiState get currentUiState => state;
  Timer? _statusTimer;
  Timer? _sessionTimer;
  Timer? _countdownTimer;
  bool _statusRequestRunning = false;
  DateTime? _lastScheduledStatusPollAt;
  bool _sessionRequestRunning = false;
  bool _disposed = false;
  String? _idempotencyKey;
  bool _pendingRelayCommand = false;
  bool get isPendingRelayCommand => _pendingRelayCommand;
  String? _lastNotifiedTerminalId;
  String? _lastLoggedTerminalId;
  final List<double> _stablePowerSamples = [];
  DateTime? _powerSamplingStartedAt;
  DateTime? _lastCalibrationAt;
  StreamSubscription<SmartChargerStatus>? _foregroundStatusSubscription;
  bool _foregroundPolling = false;
  DateTime? _lastForegroundStatusAt;
  StreamSubscription<ChargingConnectionState>? _connectionSubscription;
  StreamSubscription<ShellyConnectionSnapshot>? _shellySubscription;
  StreamSubscription<SmartChargeRemoteEvent>? _remoteSubscription;

  // Task 122: short confirmation burst after a relay command (fresh reads at
  // +1/+2/+4/+7 s) so every screen converges in seconds, then back to the
  // normal 5 s charging / 60 s idle cadence.
  static const _burstOffsetsSeconds = [1, 2, 4, 7];
  Timer? _burstTimer;

  /// Consecutive failed `/live` reads. A failure still clears the reading
  /// and blocks control at once (never show stale data as verified), but
  /// the first one retries in 5 s instead of waiting the 60 s idle cadence:
  /// production saw single 503s that blocked control for a minute (QA 129).
  int _statusFailures = 0;
  Timer? _statusRetryTimer;
  static const _statusRetryDelay = Duration(seconds: 5);

  /// The server has no Shelly linked to this vehicle (`/live` 404).
  static bool _notLinked(SmartChargerException error) =>
      error.code == 'notConfigured';

  void _retrySoonAfterFailure() {
    _statusFailures++;
    if (_statusFailures > 1) return;
    _statusRetryTimer?.cancel();
    _statusRetryTimer = Timer(_statusRetryDelay, () {
      if (!_disposed) unawaited(_refreshStatus(fresh: true));
    });
  }

  int _burstStep = 0;
  bool _refreshQueued = false;
  bool _queuedFresh = false;
  String? _pendingStopSessionId;
  double? _specMaxPowerW;

  Future<void> initialize() async {
    try {
      _repository ??= await SmartChargerRepositoryFactory.create();
      if (_repository is ServerSmartChargerRepository) {
        unawaited(
          ShellyConnectionCoordinator.shared.restore(
            vehicleId: state.draft.vehicleId,
          ),
        );
      }
      await _connectionCoordinator.start();
      _connectionSubscription ??= _connectionCoordinator.stream.listen((value) {
        if (!_disposed) state = state.copyWith(connectionState: value);
      });
      unawaited(_trainingSyncService.flush().catchError((_) => 0));
      _shellySubscription ??= ShellyConnectionCoordinator.shared.states.listen(
        _onSharedSnapshot,
      );
      _remoteSubscription ??= SmartChargeRemoteEvents.instance.stream.listen(
        _onRemoteEvent,
      );
      // Independent local reads run together (Task 122: faster first paint).
      await Future.wait([
        _attachForegroundMonitor(),
        _loadPreferences(),
        _loadLastTargetSoc(),
        _loadVehicleCapacity(),
      ]);
      await Future.wait([
        _refreshCapabilities(),
        _refreshStatus(),
        _refreshSession(),
        _refreshHistory(),
      ]).timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          AppErrorReporter.report(
            TimeoutException(
              'SmartChargingController.initialize timed out after 15s',
            ),
            StackTrace.current,
            source: 'SmartChargingController.initialize.timeout',
          );
          return [];
        },
      );
    } on SmartChargerException catch (error) {
      if (!_disposed) {
        state = state.copyWith(
          // QA 143: no Shelly yet is not a server problem.
          gatewayError: _notLinked(error) ? null : error.message,
          chargerStatus: null,
          capabilities: SmartChargerCapabilities.unavailable,
        );
      }
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.initialize',
      );
      if (!_disposed) {
        state = state.copyWith(
          gatewayError: 'Không thể khởi tạo phần sạc. Hãy thử lại.',
        );
      }
    } finally {
      if (!_disposed) {
        state = state.copyWith(
          phase: state.hasActiveSession
              ? SmartChargingViewPhase.active
              : SmartChargingViewPhase.editing,
          refreshing: false,
        );
        _startPolling();
      }
    }
  }

  Future<void> _loadPreferences() async {
    final value = await _preferencesService.load();
    if (_disposed) return;
    state = state.copyWith(preferences: value);
    // The account's target wins over this phone's last value, unless the
    // owner already moved the knob here (QA 130).
    final synced = value.targetSocByVehicle[state.draft.vehicleId];
    if (synced != null && !_targetEditedHere && !state.hasActiveSession) {
      _applySavedTarget(synced);
    }
  }

  /// Set once the owner changes the target on this phone in this run.
  bool _targetEditedHere = false;
  Timer? _targetSyncTimer;

  void _applySavedTarget(double saved) {
    final current = state.draft.currentSoc;
    // QA 150: with the battery above the saved target the default became
    // current + 1 (88% -> 89%); offer the next usual stop instead.
    final target = saved > current
        ? saved.clamp(1, 100).toDouble()
        : const [
            80.0,
            90.0,
            100.0,
          ].firstWhere((stop) => stop > current, orElse: () => 100.0);
    if (target <= current || target == state.draft.targetSoc) return;
    state = state.copyWith(draft: state.draft.copyWith(targetSoc: target));
  }

  Future<void> _loadLastTargetSoc() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedTarget =
          prefs.getDouble(_lastTargetSocKey) ??
          prefs.getDouble(legacyLastTargetSocKey);
      if (savedTarget != null && !_disposed && !_targetEditedHere) {
        // A synced account target (if any) is applied once preferences load.
        final synced =
            state.preferences?.targetSocByVehicle[state.draft.vehicleId];
        _applySavedTarget(synced ?? savedTarget);
      }
    } catch (_) {}
  }

  Future<void> _loadVehicleCapacity() async {
    try {
      final vehicle = await ChargeLogRepository().getVehicle(
        state.draft.vehicleId,
      );
      var capacityWh = vehicle?.batteryCapacityWh ?? 0;
      final modelId = vehicle?.catalogId ?? vehicle?.vinfastModelId;
      VinFastModelSpec? spec;
      if (modelId != null && modelId.isNotEmpty) {
        spec = await VehicleSpecRepository().getSpec(modelId);
        if (capacityWh <= 0) capacityWh = spec?.nominalCapacityWh ?? 0;
      }
      if (capacityWh <= 0 && vehicle != null) {
        final name = (vehicle.vinfastModelName?.isNotEmpty == true)
            ? vehicle.vinfastModelName!
            : vehicle.vehicleName;
        spec ??= await VehicleSpecRepository().matchByVehicleName(name);
        capacityWh = spec?.nominalCapacityWh ?? 0;
      }
      _specMaxPowerW = spec?.maxChargePowerW;

      if (_disposed || capacityWh <= 0) return;
      final old = state.draft;
      state = state.copyWith(
        draft: SmartChargingPlanDraft(
          vehicleId: old.vehicleId,
          currentSoc: old.currentSoc,
          targetSoc: old.targetSoc,
          hardDeadlineAt: old.hardDeadlineAt,
          strategy: old.strategy,
          timeMode: old.timeMode,
          chargingMode: old.chargingMode,
          estimatedCapacityWh: capacityWh,
        ),
      );
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.vehicleCapacity',
      );
      // Missing/offline vehicle metadata must not look like a Shelly failure.
    }
  }

  Future<void> _attachForegroundMonitor() async {
    try {
      SmartChargeTelemetryForegroundService.initialize();
      _foregroundStatusSubscription ??= SmartChargeTelemetryForegroundService
          .statuses
          .listen((status) {
            if (_disposed) return;
            _lastForegroundStatusAt = _clock();
            state = state.copyWith(
              chargerStatus: status,
              session: _sessionWithStatus(state.session, status),
              livePowerSamples: _appendPower(status.powerW),
              statusSyncedAt: _clock(),
              gatewayError: null,
              safetyWarning: _safetyWarning(status),
            );
            if (!status.relay) {
              _foregroundPolling = false;
              state = state.copyWith(
                telemetryStatus: SmartChargeTelemetryStatus.complete,
              );
              unawaited(_refreshSession());
            }
            final session = state.session;
            if (session != null && !session.state.isTerminal) {
              unawaited(_maybeCalibrate(status));
            }
          });
      _foregroundPolling =
          await SmartChargeTelemetryForegroundService.isRunning;
    } catch (error, stack) {
      // Unit tests and unsupported platforms do not register the Android
      // plugin. Shelly's timer remains the independent safety control.
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.attachForegroundTelemetry',
      );
      _foregroundPolling = false;
    }
  }

  Future<void> _startForegroundMonitor(SmartChargingSession session) async {
    if (_repository?.telemetryOwner != SmartChargeTelemetryOwner.clientDirect) {
      // Server Cloud owns its own telemetry. Starting a Direct worker here
      // would disable UI polling while that worker has no local credentials.
      _foregroundPolling = false;
      return;
    }
    try {
      await SmartChargeTelemetryForegroundService.start(session);
      _foregroundPolling = true;
      _lastForegroundStatusAt = _clock();
      state = state.copyWith(
        telemetryStatus: SmartChargeTelemetryStatus.recording,
      );
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.foregroundTelemetry',
      );
      _foregroundPolling = false;
      if (!_disposed) {
        state = state.copyWith(
          telemetryStatus: SmartChargeTelemetryStatus.partial,
        );
      }
    }
  }

  /// Sessions already offered the "type the % on the scooter" sheet.
  final Set<String> _askedActualSoc = {};

  /// A real charge just ended and nobody typed the scooter's % yet (Task 126).
  bool shouldAskActualSoc(SmartChargingSession session) {
    if (!session.state.isTerminal ||
        session.actualEndSoc != null ||
        session.energyUsedWh < 30 ||
        _askedActualSoc.contains(session.sessionId)) {
      return false;
    }
    final ended = session.stoppedAt ?? session.updatedAt;
    return _clock().difference(ended) < const Duration(days: 7);
  }

  void markActualSocAsked(String sessionId) => _askedActualSoc.add(sessionId);

  /// Latest finished real charge (last 24 h) still missing the scooter's %.
  SmartChargingSession? get pendingActualSoc {
    for (final item in state.history.take(3)) {
      if (!item.state.isTerminal) continue;
      final ended = item.stoppedAt ?? item.updatedAt;
      if (_clock().difference(ended) > const Duration(hours: 24)) return null;
      if (item.actualEndSoc == null && item.energyUsedWh >= 30) {
        return _askedActualSoc.contains(item.sessionId) ? null : item;
      }
      return null;
    }
    return null;
  }

  /// Server mode (Task 126): the ongoing "% · W · time left" notification
  /// follows the verified session, whichever phone or BatteryBot started it.
  String? _serverMonitorFor;

  void _syncServerMonitor() {
    if (_repository?.telemetryOwner != SmartChargeTelemetryOwner.server) {
      return;
    }
    final session = state.session;
    final running = session != null && !session.state.isTerminal;
    if (running && _serverMonitorFor != session.sessionId) {
      _serverMonitorFor = session.sessionId;
      unawaited(
        ServerChargeMonitor.start(session).catchError((Object error) {
          _serverMonitorFor = null;
        }),
      );
    } else if (!running && _serverMonitorFor != null) {
      _serverMonitorFor = null;
      unawaited(ServerChargeMonitor.stop());
    }
  }

  Future<void> _stopForegroundMonitor() async {
    _foregroundPolling = false;
    try {
      await SmartChargeTelemetryForegroundService.stop();
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.stopForegroundTelemetry',
      );
    }
  }

  void _startPolling() {
    _statusTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
      _syncServerMonitor();
      final now = _clock();
      final charging =
          state.session != null &&
          !state.session!.state.isTerminal &&
          state.chargerStatus?.relay == true;
      // Idle reads are relaxed to 60s: each server read costs several
      // Firestore reads and idle polling exhausted the daily quota (Task108).
      // Active charging keeps the 5s safety cadence. Never poll while the app
      // is in the background; /live already carries capabilities.
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
      final cadence = charging
          ? const Duration(seconds: 5)
          : const Duration(seconds: 60);
      final last = _lastScheduledStatusPollAt;
      if (last != null && now.difference(last) < cadence) return;
      _lastScheduledStatusPollAt = now;
      unawaited(_refreshStatus());
    });
    _sessionTimer ??= Timer.periodic(
      // The live endpoint already returns status + active session together.
      // Keep this as a slow recovery path for deployments that cannot expose
      // the combined endpoint, instead of issuing a second query every poll.
      const Duration(seconds: 60),
      (_) {
        // Server mode reads the session with every /live poll (Task 122).
        if (_repository is ServerSmartChargerRepository) return;
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
        unawaited(_refreshSession());
      },
    );
    _countdownTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      // Only a running session needs a ticking clock; idle screens no longer
      // rebuild every second (Task 122).
      if (_disposed || !state.hasActiveSession) return;
      state = state.copyWith(now: _clock());
    });
  }

  DateTime? _lastFullRefreshAt;

  /// Full reload (repository, capabilities, live, session, history). Tab
  /// switches and app resumes within 20 s only re-read the shared `/live`
  /// (Task 125): each full refresh cost several API/Firestore reads.
  Future<void> refresh({bool force = false}) async {
    final last = _lastFullRefreshAt;
    final now = _clock();
    if (!force && last != null && now.difference(last).inSeconds < 20) {
      await _refreshStatus();
      return;
    }
    _lastFullRefreshAt = now;
    state = state.copyWith(refreshing: true);
    try {
      _repository = await SmartChargerRepositoryFactory.create();
    } catch (_) {}
    // Server mode: /live already carries capabilities. A separate
    // /api/shelly/capabilities call made a second Shelly Cloud read queue
    // behind the same dispatch gate (p95 9.7 s in production, QA 129); ON is
    // re-verified live by the server anyway.
    final serverMode = _repository is ServerSmartChargerRepository;
    await Future.wait([
      if (!serverMode) _refreshCapabilities(),
      _refreshStatus(),
      _refreshSession(),
      _refreshHistory(),
    ]);
    if (!_disposed) state = state.copyWith(refreshing: false);
  }

  /// Retry only the history stream. A history outage must not interrupt
  /// Shelly status polling or relay actions.
  Future<void> retryHistory() => _refreshHistory();

  /// Retry only active-session reconciliation. This keeps a session problem
  /// separate from charger connectivity and history state.
  Future<void> retrySession() => _refreshSession();

  /// [fresh] skips the shared 4 s `/live` cache (post-command readback).
  Future<void> _refreshStatus({bool fresh = false}) async {
    if (_foregroundPolling && !fresh) {
      final last = _lastForegroundStatusAt;
      if (last != null &&
          _clock().difference(last) <= const Duration(seconds: 15)) {
        return;
      }
      // A foreground task that stopped emitting must never freeze the UI.
      _foregroundPolling = false;
    }
    if (_disposed) return;
    if (_statusRequestRunning) {
      // A command readback must not be dropped behind an older poll.
      if (fresh) {
        _refreshQueued = true;
        _queuedFresh = true;
      }
      return;
    }
    _statusRequestRunning = true;
    final shelly = ShellyConnectionCoordinator.shared;
    final owner = shelly.accountUid;
    final generation = shelly.accountGeneration;
    final vehicleId = state.draft.vehicleId;
    bool currentContext() =>
        !_disposed &&
        shelly.accountUid == owner &&
        shelly.accountGeneration == generation &&
        state.draft.vehicleId == vehicleId;
    try {
      // Display poll: may share a /live result read seconds ago elsewhere.
      final live = await _repository!.live(
        vehicleId: vehicleId,
        shared: !fresh,
      );
      if (!currentContext()) return;
      if (live.linkLostSince != null) {
        // Shelly unreachable mid-charge: keep the last verified reading and
        // the running session; never publish the stale status as verified.
        state = state.copyWith(
          linkLostSince: live.linkLostSince,
          session: live.session ?? state.session,
        );
        return;
      }
      final status = live.status;
      if (live.capabilities == null &&
          _repository is ServerSmartChargerRepository) {
        // This /live could not compute readiness: ask once separately.
        unawaited(_refreshCapabilities());
      }
      _statusFailures = 0;
      _statusRetryTimer?.cancel();
      if (state.linkLostSince != null) {
        state = state.copyWith(linkLostSince: null);
      }
      _connectionCoordinator.markStatusSuccess(shellyReachable: status.online);
      if (!_disposed) {
        if (fresh) {
          shelly.publishVerifiedReadback(
            status,
            uid: owner,
            vehicleId: vehicleId,
            capabilities: live.capabilities,
          );
        } else {
          shelly.updateCodeNotice(
            status,
            uid: owner,
            vehicleId: vehicleId,
            capabilities: live.capabilities,
          );
        }
        final before = state.session;
        state = state.copyWith(
          chargerStatus: status,
          capabilities: live.capabilities ?? state.capabilities,
          // The notice comes from the existing server poll, never an extra
          // Cloud request and never an authorization to energize the relay.
          session: _sessionWithStatus(live.session ?? state.session, status),
          livePowerSamples: _appendPower(status.powerW),
          statusSyncedAt: _clock(),
          gatewayError: null,
          safetyWarning: _safetyWarning(status),
          statusStale: false,
          stopUnsent: false,
        );
        final session = state.session;
        if (session != null && !session.state.isTerminal) {
          unawaited(_recordTelemetry(session, status));
        }
        unawaited(_maybeCalibrate(status));
        _resolvePendingStop(live.session, status);
        // The server ended the session (timer, worker, another phone) and
        // /live no longer carries it: load the terminal row now so the pill,
        // "sạc xong" notice and reminder cancel happen without waiting for a
        // tab switch (Task 125).
        final ended = live.session == null || live.session!.state.isTerminal;
        if (before != null &&
            !before.state.isTerminal &&
            ended &&
            !status.relay &&
            _pendingStopSessionId == null) {
          unawaited(_refreshSession());
        }
      }
    } on SmartChargerException catch (error) {
      if (!currentContext()) return;
      if (_notLinked(error)) {
        // QA 143: an account without Shelly saw "Chưa liên lạc được máy
        // chủ" and endless retries while the server answered fine.
        if (!_disposed) {
          state = state.copyWith(
            gatewayError: null,
            chargerStatus: null,
            capabilities: SmartChargerCapabilities.unavailable,
          );
        }
        return;
      }
      _retrySoonAfterFailure();
      if (owner != null) {
        shelly.markServerUnavailable(uid: owner, vehicleId: vehicleId);
      }
      // The periodic poll is the retry; extra 1/2/4s retries made 429 worse.
      _connectionCoordinator.markFailure(
        api: true,
        gateway: true,
        shelly: error.code == 'deviceOffline',
      );
      if (!_disposed) {
        // Keep the last metrics on screen; control stays blocked until fresh.
        state = state.copyWith(
          gatewayError: error.message,
          chargerStatus: state.chargerStatus,
          statusStale: true,
          capabilities: SmartChargerCapabilities.unavailable,
        );
      }
    } catch (error, stack) {
      if (!currentContext()) return;
      _retrySoonAfterFailure();
      if (owner != null) {
        shelly.markServerUnavailable(uid: owner, vehicleId: vehicleId);
      }
      _connectionCoordinator.markFailure(api: true, gateway: true);
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.status',
      );
      if (!_disposed) {
        state = state.copyWith(
          gatewayError: 'Không thể đọc trạng thái Shelly. Hãy thử lại.',
          chargerStatus: state.chargerStatus,
          statusStale: true,
          capabilities: SmartChargerCapabilities.unavailable,
        );
      }
    } finally {
      _statusRequestRunning = false;
      if (_refreshQueued && !_disposed) {
        final queuedFresh = _queuedFresh;
        _refreshQueued = false;
        _queuedFresh = false;
        unawaited(_refreshStatus(fresh: queuedFresh));
      }
    }
  }

  /// An OFF the server accepted but could not read back yet finishes here:
  /// once `/live` shows the relay OFF and no running session, the stop is
  /// complete (the server records it as a manual cancel). No second OFF.
  void _resolvePendingStop(
    SmartChargingSession? liveSession,
    SmartChargerStatus status,
  ) {
    final pendingId = _pendingStopSessionId;
    if (pendingId == null || _disposed) return;
    final stillRunning =
        liveSession != null &&
        liveSession.sessionId == pendingId &&
        !liveSession.state.isTerminal;
    if (status.relay || stillRunning) return;
    _pendingStopSessionId = null;
    final finished = liveSession != null && liveSession.sessionId == pendingId
        ? _attachCostSnapshot(liveSession)
        : null;
    state = state.copyWith(
      session: finished,
      phase: SmartChargingViewPhase.editing,
      actionError: null,
    );
    unawaited(_stopForegroundMonitor());
    unawaited(_refreshHistory(completedSessionId: pendingId));
  }

  /// Fresh reads at +1/+2/+4/+7 s after a relay command.
  void _startConfirmationBurst() {
    _burstTimer?.cancel();
    _burstStep = 0;
    _scheduleBurst();
  }

  void _scheduleBurst() {
    if (_disposed || _burstStep >= _burstOffsetsSeconds.length) return;
    final previous = _burstStep == 0 ? 0 : _burstOffsetsSeconds[_burstStep - 1];
    final wait = _burstOffsetsSeconds[_burstStep] - previous;
    _burstTimer = Timer(Duration(seconds: wait), () async {
      _burstStep++;
      await _refreshStatus(fresh: true);
      _scheduleBurst();
    });
  }

  /// Another surface (BatteryBot, another phone) changed the relay: follow
  /// the shared snapshot right away instead of waiting for the idle poll.
  void _onSharedSnapshot(ShellyConnectionSnapshot snapshot) {
    if (_disposed || _pendingRelayCommand) return;
    final relay = snapshot.status?.relay;
    final mine = state.chargerStatus?.relay;
    if (relay == null || relay == mine) return;
    final at = snapshot.updatedAt;
    final syncedAt = state.statusSyncedAt;
    if (at != null && syncedAt != null && !at.isAfter(syncedAt)) return;
    // Shared read: reuses the readback the other surface just made.
    unawaited(_refreshStatus());
    unawaited(_refreshSession());
  }

  /// Another phone on this account (or the server) started or ended a
  /// session: read now instead of waiting for the next poll (Task 123).
  void _onRemoteEvent(SmartChargeRemoteEvent event) {
    if (_disposed || _pendingRelayCommand) return;
    if (event.vehicleId.isNotEmpty &&
        event.vehicleId != state.draft.vehicleId) {
      return;
    }
    unawaited(_refreshStatus(fresh: true));
    unawaited(_refreshSession());
    _startConfirmationBurst();
  }

  /// Keep the single per-vehicle controller in step with the vehicle's
  /// battery level (the provider key is the vehicle only, Task 122).
  void syncCurrentSoc(double soc) {
    if (_disposed || !soc.isFinite) return;
    if (state.hasActiveSession ||
        state.phase == SmartChargingViewPhase.starting ||
        state.phase == SmartChargingViewPhase.stopping) {
      return;
    }
    if ((state.draft.currentSoc - soc).abs() < 0.5) return;
    // QA 171 A1: a target the owner did not touch follows the new level
    // exactly as a fresh controller would pick it (default, then saved).
    final current = soc.clamp(0, 100).toDouble();
    _showDraft(
      state.draft.copyWith(
        currentSoc: current,
        targetSoc: _targetEditedHere ? null : _defaultTargetSoc(current),
      ),
    );
    if (_targetEditedHere) return;
    final synced = state.preferences?.targetSocByVehicle[state.draft.vehicleId];
    if (synced != null) {
      _applySavedTarget(synced);
    } else {
      unawaited(_loadLastTargetSoc());
    }
  }

  static double _defaultTargetSoc(double currentSoc) {
    final raw = (currentSoc + 30).clamp(1, 100).toDouble();
    // At least 5% above the level, so the prediction is meaningful.
    return raw < currentSoc + 5
        ? (currentSoc + 5).clamp(1, 100).toDouble()
        : raw;
  }

  /// Present a server-verified relay change on every surface immediately.
  void _publishVerifiedRelay(bool on, {Duration? timerRemaining}) {
    final current = state.chargerStatus;
    if (current == null || _disposed) return;
    final presented = current.withVerifiedRelay(
      on,
      timerRemaining: timerRemaining,
    );
    state = state.copyWith(chargerStatus: presented, statusSyncedAt: _clock());
    ShellyConnectionCoordinator.shared.publishVerifiedReadback(
      presented,
      uid: ShellyConnectionCoordinator.shared.accountUid,
      vehicleId: state.draft.vehicleId,
    );
  }

  String? _safetyWarning(SmartChargerStatus status) {
    if (!status.relay) return null;
    if (status.currentA >= 10.5) {
      return 'Dòng điện đang cao (${status.currentA.toStringAsFixed(1)} A).';
    }
    if (status.powerW >= 2300) {
      return 'Công suất đang gần giới hạn (${status.powerW.toStringAsFixed(0)} W).';
    }
    if (status.shellyTemperatureC != null && status.shellyTemperatureC! >= 65) {
      return 'Nhiệt độ Shelly đang cao (${status.shellyTemperatureC!.toStringAsFixed(1)} °C).';
    }
    if (status.voltageV > 0 &&
        (status.voltageV < 200 || status.voltageV > 250)) {
      return 'Điện áp đang ngoài vùng khuyến nghị (${status.voltageV.toStringAsFixed(1)} V).';
    }
    return null;
  }

  SmartChargingSession? _sessionWithStatus(
    SmartChargingSession? session,
    SmartChargerStatus status,
  ) {
    if (session == null || session.state.isTerminal) return session;
    final meter = SmartChargeEnergyAccumulator.ingest(session, status.energyWh);
    final measured = session.copyWith(
      baselineEnergyWh: meter.baselineEnergyWh,
      lastMeterEnergyWh: meter.lastMeterEnergyWh,
      energyUsedWh: meter.energyUsedWh,
      energyQuality: meter.energyQuality,
    );
    final estimate = SmartChargeEnergyAccumulator.estimate(measured);
    return measured.copyWith(
      estimatedSoc: estimate.soc,
      estimatedStoredEnergyWh: estimate.available
          ? estimate.storedEnergyWh
          : null,
      socEstimateSource: estimate.available ? 'shelly_energy' : 'unavailable',
      socEstimateQuality: estimate.available
          ? (meter.energyQuality == 'good' ? 'live' : 'partial')
          : 'unavailable',
      socEstimationVersion: 2,
      tariffVndPerKwhSnapshot:
          session.tariffVndPerKwhSnapshot ?? state.preferences?.tariffVndPerKwh,
      estimatedCostVnd: _costFor(
        meter.energyUsedWh,
        session.tariffVndPerKwhSnapshot ?? state.preferences?.tariffVndPerKwh,
      ),
      costQuality:
          (session.tariffVndPerKwhSnapshot ??
                  state.preferences?.tariffVndPerKwh) ==
              null
          ? 'unavailable'
          : 'provisional',
    );
  }

  List<double> _appendPower(double powerW) {
    final samples = [...state.livePowerSamples, max(0.0, powerW)];
    if (samples.length > 180) samples.removeRange(0, samples.length - 180);
    return samples;
  }

  double? _costFor(double energyWh, double? tariff) =>
      tariff == null || tariff <= 0 ? null : max(0, energyWh) / 1000 * tariff;

  SmartChargingSession _attachCostSnapshot(SmartChargingSession session) {
    final tariff =
        session.tariffVndPerKwhSnapshot ?? state.preferences?.tariffVndPerKwh;
    return session.copyWith(
      tariffVndPerKwhSnapshot: tariff,
      estimatedCostVnd: _costFor(session.energyUsedWh, tariff),
      costQuality: tariff == null
          ? 'unavailable'
          : session.state.isTerminal
          ? 'final'
          : 'provisional',
    );
  }

  Future<void> _refreshCapabilities() async {
    try {
      final value = await _repository!.capabilities(
        vehicleId: state.draft.vehicleId,
      );
      if (!_disposed) {
        state = state.copyWith(capabilities: value);
        final status = state.chargerStatus;
        if (status != null) {
          ShellyConnectionCoordinator.shared.updateCodeNotice(
            status,
            vehicleId: state.draft.vehicleId,
            capabilities: value,
          );
        }
      }
    } on SmartChargerException {
      if (!_disposed) {
        state = state.copyWith(
          capabilities: SmartChargerCapabilities.unavailable,
        );
      }
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.capabilities',
      );
      if (!_disposed) {
        state = state.copyWith(
          capabilities: SmartChargerCapabilities.unavailable,
        );
      }
    }
  }

  Future<void> _refreshSession() async {
    if (_foregroundPolling &&
        state.session?.state == ChargingSessionState.active) {
      return;
    }
    if (_sessionRequestRunning || _disposed) return;
    _sessionRequestRunning = true;
    try {
      final current = await _repository!.current(
        vehicleId: state.draft.vehicleId,
      );
      _connectionCoordinator.markSessionSuccess();
      if (_disposed) return;
      final previousSession = state.session;
      final previouslyActive = state.hasActiveSession;
      state = state.copyWith(
        session: current,
        history: current == null
            ? state.history
            : [
                current,
                ...state.history.where(
                  (item) => item.sessionId != current.sessionId,
                ),
              ],
        phase: current != null && !current.state.isTerminal
            ? SmartChargingViewPhase.active
            : (state.preview == null
                  ? SmartChargingViewPhase.editing
                  : SmartChargingViewPhase.preview),
        sessionError: null,
      );
      if (current?.state.isTerminal == true) _notify(current!);
      if (current?.state.isTerminal == true) {
        unawaited(_stopForegroundMonitor());
      }
      if (previouslyActive && current == null) {
        unawaited(
          _refreshHistory(completedSessionId: previousSession?.sessionId),
        );
      }
    } on SmartChargerException catch (error) {
      _connectionCoordinator.markFailure(api: true, retry: _refreshSession);
      if (!_disposed) state = state.copyWith(sessionError: error.message);
    } catch (error, stack) {
      _connectionCoordinator.markFailure(api: true, retry: _refreshSession);
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.session',
      );
      if (!_disposed) {
        state = state.copyWith(
          sessionError: 'Không thể đồng bộ phiên sạc. Hãy thử lại.',
        );
      }
    } finally {
      _sessionRequestRunning = false;
    }
  }

  Future<void> _refreshHistory({String? completedSessionId}) async {
    if (!_disposed) {
      state = state.copyWith(historyStatus: SmartChargeHistoryStatus.loading);
    }
    try {
      final history = (await _repository!.getHistoryPage()).items;
      if (!_disposed) {
        SmartChargingSession? completed;
        if (completedSessionId != null) {
          for (final item in history) {
            if (item.sessionId == completedSessionId && item.state.isTerminal) {
              completed = item;
              break;
            }
          }
        }
        final active = state.session;
        final merged = active != null && !active.state.isTerminal
            ? [
                active,
                ...history.where((item) => item.sessionId != active.sessionId),
              ]
            : history;
        state = state.copyWith(
          history: merged,
          session: completed ?? state.session,
          historyError: null,
          historyStatus: merged.isEmpty
              ? SmartChargeHistoryStatus.empty
              : SmartChargeHistoryStatus.ready,
          historySyncedAt: _clock(),
        );
        if (completed != null) _notify(completed);
      }
    } on SmartChargerException catch (error) {
      if (!_disposed) {
        state = state.copyWith(
          historyError: error.message,
          historyStatus: state.history.isEmpty
              ? SmartChargeHistoryStatus.error
              : SmartChargeHistoryStatus.stale,
        );
      }
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.history',
      );
      if (!_disposed) {
        state = state.copyWith(
          historyError: 'Không thể đồng bộ lịch sử sạc.',
          historyStatus: state.history.isEmpty
              ? SmartChargeHistoryStatus.error
              : SmartChargeHistoryStatus.stale,
        );
      }
    }
  }

  Future<void> _recordTelemetry(
    SmartChargingSession session,
    SmartChargerStatus status,
  ) async {
    try {
      if (!_disposed) {
        state = state.copyWith(
          telemetryStatus: SmartChargeTelemetryStatus.recording,
        );
      }
      await _repository!.recordStatusSample(session, status);
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.telemetry',
      );
      if (!_disposed) {
        state = state.copyWith(
          telemetryStatus: SmartChargeTelemetryStatus.partial,
        );
      }
    }
  }

  void updateDraft({
    double? currentSoc,
    double? currentOdoKm,
    double? targetSoc,
    DateTime? hardDeadlineAt,
    ChargingStrategy? strategy,
    ChargingTimeMode? timeMode,
    String? chargingMode,
  }) {
    final draft = state.draft.copyWith(
      currentSoc: currentSoc,
      targetSoc: targetSoc,
      hardDeadlineAt: hardDeadlineAt,
      strategy: strategy,
      timeMode: timeMode,
      chargingMode: chargingMode,
      currentOdoKm: currentOdoKm,
    );
    if (targetSoc != null) {
      _targetEditedHere = true;
      unawaited(
        Future(() async {
          try {
            final p = await SharedPreferences.getInstance();
            await p.setDouble(_lastTargetSocKey, targetSoc);
          } catch (_) {}
        }),
      );
      // Account copy, once the knob settles (one write, not one per tick).
      final vehicleId = draft.vehicleId;
      _targetSyncTimer?.cancel();
      _targetSyncTimer = Timer(const Duration(milliseconds: 1500), () {
        unawaited(
          _preferencesService
              .saveTargetSoc(vehicleId, targetSoc)
              .catchError((Object _) {}),
        );
      });
    }

    _showDraft(draft);
  }

  void _showDraft(SmartChargingPlanDraft draft) {
    _idempotencyKey = null;
    state = state.copyWith(
      draft: draft,
      preview: null,
      phase: SmartChargingViewPhase.editing,
      actionError: null,
    );
  }

  Future<void> createPreview() async {
    final now = _clock();
    var draft = state.draft;
    // A target-SOC prediction has no user-selected wall-clock deadline. Keep
    // its safety ceiling relative to the prediction/start time so a screen
    // left open for hours cannot reduce the device timer unexpectedly.
    if (draft.strategy == ChargingStrategy.targetSoc ||
        draft.strategy == ChargingStrategy.aiTarget) {
      draft = SmartChargingPlanDraft(
        vehicleId: draft.vehicleId,
        currentSoc: draft.currentSoc,
        targetSoc: draft.targetSoc,
        hardDeadlineAt: now.add(SmartChargerService.maxSessionDuration),
        strategy: draft.strategy,
        timeMode: draft.timeMode,
        chargingMode: draft.chargingMode,
        estimatedCapacityWh: draft.estimatedCapacityWh,
      );
      state = state.copyWith(draft: draft);
    }
    final error = draft.validate(now: now);
    final capacityError =
        draft.strategy != ChargingStrategy.manualTimed &&
            draft.estimatedCapacityWh <= 0
        ? 'Xe chưa có dung lượng pin đã được xác minh. Hãy chọn lại mẫu xe trong danh mục hoặc dùng Sạc theo giờ.'
        : null;
    if (error != null || capacityError != null) {
      state = state.copyWith(
        phase: SmartChargingViewPhase.error,
        actionError: error ?? capacityError,
      );
      return;
    }
    state = state.copyWith(
      phase: SmartChargingViewPhase.loading,
      actionError: null,
    );
    try {
      // Forecasting is local and does not refresh/download models or grant
      // relay authorization. Timed control still goes through its repository.
      SmartChargingPlanPreview preview;
      try {
        // Measured power makes the server ETA match this charger (Task 126).
        preview = await _repository!.preview(
          draft.withPower(
            powerHintW: ChargeEstimator.medianChargingPower([
              for (final item in state.history.take(10))
                if (item.averagePowerW != null) item.averagePowerW!,
            ], minSamples: 1),
            livePowerW: state.chargerStatus?.relay == true
                ? ChargeEstimator.medianChargingPower(state.livePowerSamples)
                : null,
          ),
        );
        if (preview.isPhysicsFallback) {
          preview = _measuredEstimatePreview(draft, now) ?? preview;
        }
      } on SmartChargePredictionException catch (error) {
        // No verified on-phone model: a clearly labelled physics estimate
        // from measured power (Task 122), still display-only.
        final estimate = error.debugCode == 'LOCAL_MODEL_UNAVAILABLE'
            ? _measuredEstimatePreview(draft, now)
            : null;
        if (estimate == null) rethrow;
        preview = estimate;
      }
      if (_disposed) return;
      final predictedSeconds =
          preview.predictedDurationSeconds ?? preview.predictedMinutes * 60;
      if (predictedSeconds > SmartChargerService.maxSessionDuration.inSeconds) {
        state = state.copyWith(
          preview: null,
          phase: SmartChargingViewPhase.error,
          actionError:
              'Thời gian sạc vượt giới hạn an toàn 7 giờ. Vui lòng chọn mức pin thấp hơn.',
        );
        return;
      }
      state = state.copyWith(
        preview: preview,
        phase: SmartChargingViewPhase.preview,
        actionError: null,
      );
    } on SmartChargerException catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.previewApi',
      );
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.error,
          actionError: error.message,
        );
      }
    } on SmartChargePredictionException catch (error) {
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.error,
          actionError: error.message,
        );
      }
    } catch (error, stack) {
      AppErrorReporter.report(error, stack, source: 'SmartChargingController');
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.error,
          actionError: 'Không thể tính thời gian sạc. Hãy thử lại.',
        );
      }
    }
  }

  /// Last power source used for a forecast (shown on the prediction card).
  ChargePowerSource? lastEstimatePowerSource;
  double? lastEstimatePowerW;

  SmartChargingPlanPreview? _measuredEstimatePreview(
    SmartChargingPlanDraft draft,
    DateTime now,
  ) {
    final power = ChargeEstimator.pickPower(
      liveSamples: state.chargerStatus?.relay == true
          ? state.livePowerSamples
          : const [],
      recentSessionPowers: [
        for (final item in state.history.take(10))
          if (item.averagePowerW != null) item.averagePowerW!,
      ],
      specMaxPowerW: _specMaxPowerW,
    );
    final estimate = ChargeEstimator.estimate(
      currentSoc: draft.currentSoc,
      targetSoc: draft.targetSoc,
      capacityWh: draft.estimatedCapacityWh,
      powerW: power.watts,
      powerSource: power.source,
      now: now,
    );
    if (estimate == null) return null;
    lastEstimatePowerSource = power.source;
    lastEstimatePowerW = power.watts;
    return SmartChargingPlanPreview.fromPrediction(
      draft: draft,
      predictedMinutes: estimate.minutes,
      source: 'physics_fallback',
      now: now,
      aiChargeEligible: false,
      isDisplayOnly: true,
    );
  }

  void _notify(SmartChargingSession session) {
    final sink = _notificationSink;
    if (session.state.isTerminal) {
      if (_lastNotifiedTerminalId == session.sessionId) return;
      _lastNotifiedTerminalId = session.sessionId;
      unawaited(
        _reminderCanceller?.call().catchError((_) {}) ?? Future.value(),
      );
      if (_lastLoggedTerminalId != session.sessionId) {
        _lastLoggedTerminalId = session.sessionId;
        unawaited(_persistTerminal(session));
      }
    }
    if (sink == null) return;
    unawaited(sink(session).catchError((_) {}));
  }

  Future<void> _persistTerminal(SmartChargingSession session) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'terminal_logged_${session.sessionId}';
      if (prefs.getBool(key) == true) return;
      await prefs.setBool(key, true);

      // Server mode: the API writes the ChargeLog and the vehicle SoC at
      // terminal state; a second writer from the phone merged client-side
      // energy over the server's values (Task 125).
      final serverOwned =
          _repository?.telemetryOwner != SmartChargeTelemetryOwner.clientDirect;
      if (!serverOwned) {
        await _repository?.flushPendingTelemetry(session.sessionId);
        await _logSink?.call(session);
      }
      await _trainingSyncService.enqueue(session.sessionId);
      unawaited(_trainingSyncService.flush());
      await _connectionCoordinator.clearSnapshot(session.sessionId);
    } catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.terminalLog',
      );
      if (!_disposed) {
        state = state.copyWith(
          telemetryStatus: SmartChargeTelemetryStatus.partial,
        );
      }
    }
  }

  Future<void> _maybeCalibrate(SmartChargerStatus status) async {
    if (_repository?.calibrationIsServerOwned == true) return;
    final session = state.session;
    if (session == null ||
        session.state != ChargingSessionState.active ||
        !status.relay ||
        status.powerW <= 0) {
      _stablePowerSamples.clear();
      _powerSamplingStartedAt = null;
      return;
    }
    _powerSamplingStartedAt ??= _clock();
    _stablePowerSamples.add(status.powerW);
    if (_stablePowerSamples.length > 18) _stablePowerSamples.removeAt(0);
    if (_stablePowerSamples.length < 6 ||
        _clock().difference(_powerSamplingStartedAt!) <
            const Duration(seconds: 60) ||
        (_lastCalibrationAt != null &&
            _clock().difference(_lastCalibrationAt!) <
                const Duration(minutes: 5))) {
      return;
    }
    final capacity = session.estimatedCapacityWh ?? 0;
    final estimatedSoc = session.estimatedSoc ?? session.startSoc;
    final remainingWh =
        capacity * ((session.targetSoc - estimatedSoc).clamp(0, 100) / 100);
    final minutes = SmartChargerService.calibratedRemainingMinutes(
      remainingBatteryWh: remainingWh,
      powerSamplesW: _stablePowerSamples,
    );
    final shellyMinutes =
        status.timerRemaining?.inMinutes ??
        session.remaining(_clock()).inMinutes;
    if (minutes <= 0 || (minutes - shellyMinutes).abs() < 3) return;
    final safetyMinutes = session.absoluteSafetyStopAt
        .difference(_clock())
        .inMinutes;
    if (safetyMinutes <= 0) return;
    try {
      final updated = await _repository!.rearm(
        Duration(minutes: minutes.clamp(1, safetyMinutes)),
      );
      _lastCalibrationAt = _clock();
      if (!_disposed) state = state.copyWith(session: updated);
    } on SmartChargerException {
      // The original device timer remains armed; calibration is best effort.
    }
  }

  Future<bool> start({required bool confirmed}) async {
    final preview = state.preview;
    if (!confirmed || preview == null) return false;
    if (preview.isDisplayOnly) {
      state = state.copyWith(
        actionError:
            'Dự đoán chỉ để tham khảo. Hãy dùng Sạc theo giờ để xác nhận thời gian.',
      );
      return false;
    }
    if (_pendingRelayCommand ||
        state.phase == SmartChargingViewPhase.starting ||
        state.phase == SmartChargingViewPhase.stopping) {
      return false;
    }
    if (!preview.aiChargeEligible && !preview.isPhysicsFallback) {
      state = state.copyWith(
        actionError: 'Model AI chưa sẵn sàng. Không thể bắt đầu sạc theo AI.',
      );
      return false;
    }
    if (!state.capabilities.readyForControl) {
      state = state.copyWith(
        actionError: 'Ổ sạc chưa sẵn sàng điều khiển an toàn.',
      );
      return false;
    }
    _pendingRelayCommand = true;
    state = state.copyWith(
      phase: SmartChargingViewPhase.starting,
      actionError: null,
    );
    _idempotencyKey ??=
        '${preview.draft.vehicleId}-${_clock().toUtc().microsecondsSinceEpoch}';
    try {
      final session = _attachCostSnapshot(
        await _repository!.start(preview, _idempotencyKey!),
      );
      if (_disposed) return false;

      // Status readback
      SmartChargerStatus? currentStatus;
      try {
        currentStatus = await _repository!.status(
          vehicleId: state.draft.vehicleId,
        );
      } catch (_) {}

      if (currentStatus != null &&
          !currentStatus.relay &&
          !session.relayVerified) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.preview,
          actionError: 'Không thể bật sạc: Chưa xác nhận được ổ sạc bật.',
        );
        return false;
      }

      state = state.copyWith(
        session: session,
        history: [
          session,
          ...state.history.where((item) => item.sessionId != session.sessionId),
        ],
        chargerStatus: currentStatus ?? state.chargerStatus,
        phase: SmartChargingViewPhase.active,
        gatewayError: null,
      );
      // Same fast cross-screen sync as manualOn (Task 125).
      if (session.relayVerified) {
        _publishVerifiedRelay(
          true,
          timerRemaining: session.effectiveStopAt.difference(_clock()),
        );
      }
      _startConfirmationBurst();
      unawaited(
        _connectionCoordinator
            .saveSnapshot(
              ActiveChargingSnapshot(
                sessionId: session.sessionId,
                vehicleId: session.vehicleId,
                targetSoc: session.targetSoc,
                effectiveStopAt: session.effectiveStopAt,
                lastEstimatedSoc: session.estimatedSoc ?? session.startSoc,
                lastSessionEnergyWh: session.energyUsedWh,
                lastKnownRelay: currentStatus?.relay ?? session.relayVerified,
              ),
            )
            .catchError((_) {}),
      );
      unawaited(_repository!.saveActiveSession(session).catchError((_) {}));
      unawaited(_startForegroundMonitor(session));
      _notify(session);
      final scheduler = _reminderScheduler;
      if (scheduler != null) {
        unawaited(
          scheduler(
            session.effectiveStopAt,
            session.targetSoc.round(),
            vehicleId: session.vehicleId,
            sessionId: session.sessionId,
          ).catchError((_) {}),
        );
      }
      return true;
    } on SmartChargerException catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.start',
      );
      final message = await _failedStartMessage(error.message);
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.preview,
          actionError: message,
        );
      }
      return false;
    } catch (e, stack) {
      AppErrorReporter.report(
        e,
        stack,
        source: 'SmartChargingController.start',
      );
      final message = await _failedStartMessage(
        'Không thể bật sạc. Hãy kiểm tra kết nối và thử lại.',
      );
      if (!_disposed) {
        // Unknown outcome: leave "starting" so Stop stays reachable, and
        // read back at once instead of waiting for the next poll (Task 125).
        state = state.copyWith(
          phase: SmartChargingViewPhase.preview,
          actionError: message,
        );
        _startConfirmationBurst();
      }
      return false;
    } finally {
      _pendingRelayCommand = false;
    }
  }

  Future<bool> stop({UserStopReason reason = UserStopReason.none}) async {
    final session = state.session;
    if (_pendingRelayCommand ||
        state.phase == SmartChargingViewPhase.starting ||
        state.phase == SmartChargingViewPhase.stopping) {
      return false;
    }
    if (session == null) return manualOff();
    // Direct mode: a session restored from another device is display-only
    // until this device has a live, authenticated Shelly readback. Server
    // mode: the API resolves the session's own device and verifies
    // ownership, so OFF is never blocked by one failed poll (AGENTS 3.5.1,
    // Task 125).
    final directMode =
        _repository?.telemetryOwner == SmartChargeTelemetryOwner.clientDirect;
    if (directMode &&
        (state.chargerStatus == null ||
            state.chargerStatus!.online != true ||
            state.statusStale)) {
      if (!_disposed) {
        state = state.copyWith(
          actionError:
              'Chưa xác minh được Shelly trên thiết bị này; chỉ xem trạng thái đồng bộ.',
        );
      }
      return false;
    }
    _pendingRelayCommand = true;
    state = state.copyWith(
      phase: SmartChargingViewPhase.stopping,
      actionError: null,
    );
    try {
      final result = await _repository!.stop(
        session.sessionId,
        expectedVersion: session.version,
        userStopReason: reason,
      );
      if (_disposed) return false;

      if (result.offPendingReadback) {
        // OFF accepted; Shelly Cloud has not shown it yet. Stay "stopping"
        // (never resend OFF) and let the confirmation burst finish it.
        _pendingStopSessionId = session.sessionId;
        state = state.copyWith(
          session: result.session ?? session,
          phase: SmartChargingViewPhase.stopping,
          actionError: null,
          stopUnsent: false,
        );
        _startConfirmationBurst();
        return true;
      }

      final stopped = result.session == null
          ? null
          : _attachCostSnapshot(result.session!);
      if (!result.relayOffVerified) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.active,
          actionError: 'Chưa xác nhận được ổ sạc đã tắt. Hãy kiểm tra ổ sạc.',
        );
        _startConfirmationBurst();
        return false;
      }
      // The server verified OFF with a fresh readback: show it everywhere now
      // and keep durable bookkeeping off the critical path (Task 122).
      _publishVerifiedRelay(false);
      state = state.copyWith(
        session: stopped,
        phase: SmartChargingViewPhase.editing,
        actionError: null,
        stopUnsent: false,
        history: stopped == null
            ? state.history
            : [
                stopped,
                ...state.history.where(
                  (item) => item.sessionId != stopped.sessionId,
                ),
              ],
      );
      if (stopped != null) {
        _lastLoggedTerminalId = stopped.sessionId;
        unawaited(_persistTerminal(stopped).catchError((_) {}));
        _notify(stopped);
      }
      unawaited(_stopForegroundMonitor());
      _startConfirmationBurst();
      unawaited(_refreshHistory(completedSessionId: session.sessionId));
      return true;
    } on SmartChargerException catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.stop',
      );
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.active,
          actionError: error.message,
          stopUnsent:
              error.code == 'connection_failed' || error.code == 'tls_failed',
        );
      }
      return false;
    } catch (e, stack) {
      AppErrorReporter.report(e, stack, source: 'SmartChargingController.stop');
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.active,
          actionError: 'Chưa dừng được sạc. Hãy kiểm tra ổ Shelly.',
        );
      }
      return false;
    } finally {
      _pendingRelayCommand = false;
    }
  }

  /// QA 171 A2: after a failed start, one fresh status read. A failure with
  /// no approved copy says what that read shows instead of the generic line;
  /// with the relay ON nothing is claimed (the confirmation burst follows).
  Future<String> _failedStartMessage(String message) async {
    final repository = _repository;
    SmartChargerStatus? readback;
    if (repository != null) {
      try {
        readback = await repository.status(vehicleId: state.draft.vehicleId);
      } catch (_) {}
    }
    if (_disposed) return message;
    if (readback != null) {
      // The plug card shows the real state at once, as a good poll would.
      state = state.copyWith(
        chargerStatus: readback,
        statusSyncedAt: _clock(),
        statusStale: false,
        gatewayError: null,
        safetyWarning: _safetyWarning(readback),
      );
    }
    if (!AppPopup.showsFallback(message)) return message;
    if (readback == null) {
      return 'Chưa bật được ổ và chưa đọc lại được trạng thái. '
          'Xem thẻ ổ Shelly rồi thử lại.';
    }
    return readback.relay
        ? message
        : 'Chưa bật được ổ, ổ vẫn đang tắt. Thử lại sau ít phút.';
  }

  /// [targetSoc] is the % shown on the timed confirmation (display only;
  /// the Shelly timer owns the cutoff). QA 135: the AI-mode draft target
  /// was sent instead, so history showed a target the user never saw.
  /// [stopAt]: charge until this clock time (QA 140); [duration] is then
  /// only the estimate shown until the server answers.
  Future<bool> manualOn(
    Duration duration, {
    double? targetSoc,
    DateTime? stopAt,
  }) async {
    if (_pendingRelayCommand ||
        state.phase == SmartChargingViewPhase.starting ||
        state.phase == SmartChargingViewPhase.stopping) {
      return false;
    }
    if (!state.capabilities.readyForControl) {
      state = state.copyWith(
        actionError: 'Ổ sạc chưa sẵn sàng điều khiển an toàn.',
      );
      return false;
    }
    _pendingRelayCommand = true;
    state = state.copyWith(
      phase: SmartChargingViewPhase.starting,
      actionError: null,
    );
    final key =
        'manual-${state.draft.vehicleId}-${_clock().toUtc().microsecondsSinceEpoch}';
    try {
      final session = _attachCostSnapshot(
        await _repository!.manualOn(
          duration,
          key,
          vehicleId: state.draft.vehicleId,
          currentSoc: state.draft.currentSoc,
          targetSoc: targetSoc ?? state.draft.targetSoc,
          stopAt: stopAt,
        ),
      );
      if (_disposed) return false;

      // The server reads the relay and timer back before answering
      // (Task 122: no second app-side readback on the critical path).
      if (!session.relayVerified) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.editing,
          actionError: 'Không thể bật sạc: Chưa xác nhận được ổ sạc bật.',
        );
        _startConfirmationBurst();
        return false;
      }
      _publishVerifiedRelay(
        true,
        timerRemaining: stopAt == null
            ? duration
            : session.effectiveStopAt.difference(_clock()),
      );
      final currentStatus = state.chargerStatus;

      state = state.copyWith(
        session: session,
        chargerStatus: currentStatus ?? state.chargerStatus,
        history: [
          session,
          ...state.history.where((item) => item.sessionId != session.sessionId),
        ],
        phase: SmartChargingViewPhase.active,
        actionError: null,
      );
      unawaited(_repository!.saveActiveSession(session).catchError((_) {}));
      unawaited(
        _connectionCoordinator
            .saveSnapshot(
              ActiveChargingSnapshot(
                sessionId: session.sessionId,
                vehicleId: session.vehicleId,
                targetSoc: session.targetSoc,
                effectiveStopAt: session.effectiveStopAt,
                lastEstimatedSoc: session.estimatedSoc ?? session.startSoc,
                lastSessionEnergyWh: session.energyUsedWh,
                lastKnownRelay: currentStatus?.relay ?? session.relayVerified,
              ),
            )
            .catchError((_) {}),
      );
      unawaited(_startForegroundMonitor(session));
      _startConfirmationBurst();
      return true;
    } on SmartChargerException catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.manualOn',
      );
      final message = await _failedStartMessage(error.message);
      if (!_disposed) {
        state = state.copyWith(
          phase: SmartChargingViewPhase.editing,
          actionError: message,
        );
      }
      return false;
    } catch (e, stack) {
      AppErrorReporter.report(
        e,
        stack,
        source: 'SmartChargingController.manualOn',
      );
      final message = await _failedStartMessage(
        'Không thể bật sạc. Hãy kiểm tra kết nối và thử lại.',
      );
      if (!_disposed) {
        // QA 170 R-71: Vietnamese like Sạc AI, and read the plug back at
        // once: the outcome is unknown, the relay may be on.
        state = state.copyWith(
          phase: SmartChargingViewPhase.editing,
          actionError: message,
        );
        _startConfirmationBurst();
      }
      return false;
    } finally {
      _pendingRelayCommand = false;
    }
  }

  Future<bool> manualOff() async {
    if (_pendingRelayCommand ||
        state.phase == SmartChargingViewPhase.starting ||
        state.phase == SmartChargingViewPhase.stopping) {
      return false;
    }
    _pendingRelayCommand = true;
    final previousPhase = state.phase;
    state = state.copyWith(
      phase: SmartChargingViewPhase.stopping,
      actionError: null,
    );
    try {
      await _repository!.manualOff(vehicleId: state.draft.vehicleId);
      _publishVerifiedRelay(false);
      if (!_disposed) {
        state = state.copyWith(
          phase: previousPhase == SmartChargingViewPhase.active
              ? SmartChargingViewPhase.editing
              : previousPhase,
        );
      }
      unawaited(_stopForegroundMonitor());
      unawaited(_refreshSession());
      _startConfirmationBurst();
      return true;
    } on SmartChargerException catch (error, stack) {
      AppErrorReporter.report(
        error,
        stack,
        source: 'SmartChargingController.manualOff',
      );
      if (!_disposed) {
        state = state.copyWith(
          phase: previousPhase,
          actionError: error.message,
        );
      }
      _startConfirmationBurst();
      return false;
    } catch (e, stack) {
      AppErrorReporter.report(
        e,
        stack,
        source: 'SmartChargingController.manualOff',
      );
      if (!_disposed) {
        state = state.copyWith(
          phase: previousPhase,
          actionError: 'Chưa tắt được sạc. Hãy kiểm tra ổ sạc.',
        );
      }
      return false;
    } finally {
      _pendingRelayCommand = false;
    }
  }

  Future<SmartChargeHistoryPage> getHistoryPage({
    int limit = 20,
    String? cursor,
    ChargingStrategy? strategy,
    bool allVehicles = false,
  }) async {
    _repository ??= await SmartChargerRepositoryFactory.create();
    return _repository!.getHistoryPage(
      limit: limit,
      cursor: cursor,
      strategy: strategy,
      vehicleId: allVehicles ? null : state.draft.vehicleId,
    );
  }

  Future<List<SmartChargeTelemetryPoint>> getTelemetry(
    String sessionId, {
    String? after,
    int limit = 120,
  }) async {
    _repository ??= await SmartChargerRepositoryFactory.create();
    return _repository!.getTelemetry(sessionId, after: after, limit: limit);
  }

  Future<void> hideSession(String sessionId) async {
    _repository ??= await SmartChargerRepositoryFactory.create();
    await _repository!.hideSession(sessionId);
    AchievementSignals.instance.sessionHidden(sessionId);
  }

  Future<void> privacyEraseSession(
    String sessionId,
    String confirmation,
  ) async {
    _repository ??= await SmartChargerRepositoryFactory.create();
    await _repository!.privacyEraseSession(sessionId, confirmation);
  }

  /// QA 135: move the target of the running target charge. Returns the
  /// server's message when it refused (the old target stays), else null.
  Future<String?> updateTarget(double targetSoc) async {
    final session = state.session;
    if (session == null || session.state.isTerminal) {
      return 'Phiên sạc đã kết thúc.';
    }
    _repository ??= await SmartChargerRepositoryFactory.create();
    try {
      final updated = await _repository!.updateTarget(session, targetSoc);
      if (!_disposed && state.session?.sessionId == updated.sessionId) {
        state = state.copyWith(session: updated);
      }
      unawaited(
        _connectionCoordinator
            .saveSnapshot(
              ActiveChargingSnapshot(
                sessionId: updated.sessionId,
                vehicleId: updated.vehicleId,
                targetSoc: updated.targetSoc,
                effectiveStopAt: updated.effectiveStopAt,
                lastEstimatedSoc: updated.estimatedSoc ?? updated.startSoc,
                lastSessionEnergyWh: updated.energyUsedWh,
                lastKnownRelay: true,
              ),
            )
            .catchError((_) {}),
      );
      return null;
    } on SmartChargerException catch (error) {
      return error.message;
    } on Object {
      return 'Chưa đổi được mục tiêu. Mục tiêu cũ vẫn giữ nguyên.';
    }
  }

  /// QA 140: move the end of the running timed charge. Returns the
  /// server's message when it refused (the old end stays), else null.
  Future<String?> updateStopAt(DateTime stopAt) async {
    final session = state.session;
    if (session == null || session.state.isTerminal) {
      return 'Phiên sạc đã kết thúc.';
    }
    _repository ??= await SmartChargerRepositoryFactory.create();
    try {
      final updated = await _repository!.updateStopAt(session, stopAt);
      if (!_disposed && state.session?.sessionId == updated.sessionId) {
        state = state.copyWith(session: updated);
        // The countdown follows the re-armed timer at once, not the next
        // /live read.
        _publishVerifiedRelay(
          true,
          timerRemaining: updated.effectiveStopAt.difference(_clock()),
        );
      }
      unawaited(
        _connectionCoordinator
            .saveSnapshot(
              ActiveChargingSnapshot(
                sessionId: updated.sessionId,
                vehicleId: updated.vehicleId,
                targetSoc: updated.targetSoc,
                effectiveStopAt: updated.effectiveStopAt,
                lastEstimatedSoc: updated.estimatedSoc ?? updated.startSoc,
                lastSessionEnergyWh: updated.energyUsedWh,
                lastKnownRelay: true,
              ),
            )
            .catchError((_) {}),
      );
      _startConfirmationBurst();
      return null;
    } on SmartChargerException catch (error) {
      return error.message;
    } on Object {
      return 'Chưa đổi được giờ ngắt. Giờ ngắt cũ vẫn giữ nguyên.';
    }
  }

  Future<SmartChargeEnergySummary> confirmActualEndSoc(
    SmartChargingSession session,
    double soc, {
    double? odoKm,
    bool riddenSinceCharge = false,
  }) async {
    _repository ??= await SmartChargerRepositoryFactory.create();
    final summary = await _repository!.confirmActualEndSoc(
      session,
      soc,
      odoKm: odoKm,
      riddenSinceCharge: riddenSinceCharge,
    );
    _askedActualSoc.add(session.sessionId);
    if (!_disposed) {
      final confirmed = session.copyWith(actualEndSoc: soc, endOdoKm: odoKm);
      state = state.copyWith(
        session: state.session?.sessionId == session.sessionId
            ? confirmed
            : state.session,
        history: [
          for (final item in state.history)
            item.sessionId == session.sessionId ? confirmed : item,
        ],
      );
    }
    await _trainingSyncService.enqueueActualSoc(session.sessionId, soc);
    // A confirmed label can make a previously power-only Direct session
    // eligible for personal ETA training. Keep it durable while offline.
    await _trainingSyncService.enqueue(session.sessionId);
    unawaited(_trainingSyncService.flush());
    return summary;
  }

  Future<SmartChargePreferences> saveTariff(double? tariffVndPerKwh) async {
    final value = await _preferencesService.saveTariff(tariffVndPerKwh);
    if (!_disposed) state = state.copyWith(preferences: value);
    return value;
  }

  Future<ChargeReportResult> exportHistory(ChargeReportRequest request) async {
    _repository ??= await SmartChargerRepositoryFactory.create();
    final sessions = <SmartChargingSession>[];
    String? cursor;
    do {
      final page = await _repository!.getHistoryPage(
        limit: 100,
        cursor: cursor,
        vehicleId: request.allVehicles ? null : request.vehicleId,
      );
      sessions.addAll(page.items);
      cursor = page.nextCursor;
    } while (cursor != null && sessions.length < 2000);
    return _reportService.export(request: request, sessions: sessions);
  }

  @override
  void dispose() {
    _disposed = true;
    _statusTimer?.cancel();
    _sessionTimer?.cancel();
    _countdownTimer?.cancel();
    _burstTimer?.cancel();
    _statusRetryTimer?.cancel();
    _targetSyncTimer?.cancel();
    unawaited(_shellySubscription?.cancel());
    unawaited(_remoteSubscription?.cancel());
    unawaited(_foregroundStatusSubscription?.cancel());
    unawaited(_connectionSubscription?.cancel());
    unawaited(_connectionCoordinator.dispose());
    super.dispose();
  }
}

class SmartChargingControllerArgs {
  const SmartChargingControllerArgs({
    required this.vehicleId,
    required this.currentSoc,
  });

  final String vehicleId;
  final double currentSoc;

  /// One controller per vehicle (Task 122). [currentSoc] only seeds a new
  /// controller; later battery changes go through `syncCurrentSoc`, so the
  /// Charge tab, pill, History and Settings never poll with two instances.
  @override
  bool operator ==(Object other) =>
      other is SmartChargingControllerArgs && other.vehicleId == vehicleId;

  @override
  int get hashCode => vehicleId.hashCode;
}

final smartChargingControllerProvider = StateNotifierProvider.autoDispose
    .family<
      SmartChargingController,
      SmartChargingUiState,
      SmartChargingControllerArgs
    >(
      (ref, args) => SmartChargingController(
        vehicleId: args.vehicleId,
        currentSoc: args.currentSoc,
        notificationSink: (session) async {
          await NotificationCenterService().notifySmartChargingState(
            sessionId: session.sessionId,
            vehicleId: session.vehicleId,
            state: session.state.wireValue,
            targetPercent: session.targetSoc.round(),
          );
          // Found hours later (app was closed): the inbox entry is enough;
          // a fresh "sạc xong" alert now would be misleading (Task 125).
          final stoppedAt = session.stoppedAt;
          if (session.state.isTerminal &&
              stoppedAt != null &&
              DateTime.now().difference(stoppedAt) >
                  const Duration(minutes: 10)) {
            return;
          }
          if (session.state == ChargingSessionState.failed) {
            await NotificationService().notifySmartChargeUnsafe(
              sessionId: session.sessionId,
              vehicleId: session.vehicleId,
              message:
                  session.lastError ??
                  'Không thể xác minh đã tắt sạc. Hãy kiểm tra ổ sạc trực tiếp.',
            );
          } else if (session.state.isTerminal && session.relayVerified) {
            await NotificationService().notifySmartChargeRelayOff(
              sessionId: session.sessionId,
              vehicleId: session.vehicleId,
              // A user stop is "cancelled": it is not an interruption.
              interrupted: session.state == ChargingSessionState.interrupted,
              userStopped: session.state == ChargingSessionState.cancelled,
            );
          }
        },
        logSink: ShellyChargeLogService().saveTerminalSession,
        reminderScheduler:
            (scheduledAt, targetPercent, {vehicleId, sessionId}) async {
              await NotificationService().scheduleChargeReminder(
                scheduledAt,
                targetPercent,
                vehicleId: vehicleId,
                sessionId: sessionId,
              );
            },
        reminderCanceller: () => NotificationService().cancelChargeReminder(
          vehicleId: args.vehicleId,
        ),
      ),
    );
