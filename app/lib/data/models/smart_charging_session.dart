import 'charge_report.dart';
import 'personal_charging_profile.dart';

enum ChargingStrategy {
  targetSoc('target_soc'),
  deadline('deadline'),
  smartCombined('smart_combined'),
  aiTarget('ai_target'),
  manualTimed('manual_timed');

  const ChargingStrategy(this.wireValue);
  final String wireValue;

  static ChargingStrategy fromJson(Object? value) => values.firstWhere(
    (item) => item.wireValue == value,
    orElse: () => throw const FormatException('Invalid charging strategy.'),
  );
}

enum ChargingTimeMode { duration, stopTime }

/// Server marker (Task 122): OFF accepted, waiting for Cloud readback.
const offPendingReadbackCode = 'offPendingReadback';

enum ChargingSessionState {
  arming('arming'),
  starting('starting'),
  active('active'),
  stopping('stopping'),
  completed('completed'),
  cancelled('cancelled'),
  interrupted('interrupted'),
  failed('failed');

  const ChargingSessionState(this.wireValue);
  final String wireValue;

  bool get isTerminal =>
      const {completed, cancelled, interrupted, failed}.contains(this);

  static ChargingSessionState fromJson(Object? value) => values.firstWhere(
    (item) => item.wireValue == value,
    orElse: () => throw const FormatException('Invalid session state.'),
  );
}

enum ChargingStopReason {
  plannedTimer('planned_timer'),
  targetSoc('target_soc'),
  deadline('deadline'),
  smartCombined('smart_combined'),
  absoluteSafety('absolute_safety'),
  manual('manual'),
  relayOff('relay_off'),
  safetyCutoff('safety_cutoff'),
  gatewayRestartExpired('gateway_restart_expired'),
  commandFailed('command_failed'),
  overTemperature('over_temperature'),
  batteryOverTemperature('battery_over_temperature'),
  overVoltage('over_voltage'),
  underVoltage('under_voltage'),
  overCurrent('over_current'),
  overPower('over_power'),
  telemetryStale('telemetry_stale'),
  unexpectedRelayState('unexpected_relay_state'),
  // Task 126 target charging and the server's backup paths.
  targetReached('target_reached'),
  chargerIdle('charger_idle'),
  // Task 127: the charger's near-full tail (~400 W → ~20–30 W).
  batteryFull('battery_full'),
  ceilingTimer('ceiling_timer'),
  deadlineCutoff('deadline_cutoff'),
  recoveryOff('recovery_off'),
  // QA 167: the server saw a dangerous anomaly and switched the charger off.
  anomalyCutoff('anomaly_cutoff');

  const ChargingStopReason(this.wireValue);
  final String wireValue;

  /// Unknown reasons parse as null: a newer server must never make a whole
  /// session (or history page) unreadable.
  static ChargingStopReason? fromJson(Object? value) {
    if (value == null) return null;
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    return null;
  }

  /// Short Vietnamese label for history and notifications.
  String get label => switch (this) {
    targetReached => 'Đã đạt mức pin mục tiêu (ước tính)',
    chargerIdle => 'Xe ngừng nhận điện (có thể pin đã đầy)',
    batteryFull => 'Pin đầy (công suất sạc dưới 40 W suốt 5 phút)',
    ceilingTimer => 'Ngắt theo giới hạn thời gian an toàn',
    plannedTimer => 'Hết thời gian hẹn giờ',
    manual => 'Bạn đã dừng sạc',
    safetyCutoff ||
    overTemperature ||
    batteryOverTemperature ||
    overVoltage ||
    underVoltage ||
    overCurrent ||
    overPower => 'Ngắt vì vượt ngưỡng an toàn',
    anomalyCutoff => 'Ngắt vì bất thường khi sạc',
    deadlineCutoff || absoluteSafety => 'Ngắt dự phòng khi hết giờ',
    relayOff => 'Ổ cắm đã tắt trước kế hoạch',
    commandFailed => 'Lệnh sạc chưa thực hiện được',
    _ => 'Phiên sạc đã kết thúc',
  };
}

enum UserStopReason {
  needVehicle('need_vehicle'),
  enoughCharge('enough_charge'),
  safetyConcern('safety_concern'),
  other('other'),
  none('none');

  const UserStopReason(this.wireValue);
  final String wireValue;

  static UserStopReason fromJson(Object? value) =>
      values.firstWhere((item) => item.wireValue == value, orElse: () => none);
}

class SmartChargingPlanDraft {
  const SmartChargingPlanDraft({
    required this.vehicleId,
    required this.currentSoc,
    required this.targetSoc,
    required this.hardDeadlineAt,
    this.strategy = ChargingStrategy.smartCombined,
    this.timeMode = ChargingTimeMode.duration,
    this.chargingMode = 'standard',
    this.estimatedCapacityWh = 0,
    this.powerHintW,
    this.livePowerW,
    this.currentOdoKm,
  });

  final String vehicleId;
  final double currentSoc;
  final double targetSoc;
  final DateTime hardDeadlineAt;
  final ChargingStrategy strategy;
  final ChargingTimeMode timeMode;
  final String chargingMode;
  final double estimatedCapacityWh;

  /// Median wall power of recent charges (Task 126 server preview hint).
  final double? powerHintW;

  /// Median power measured right now while the relay is ON.
  final double? livePowerW;

  /// QA 158: the odometer the owner read before charging (optional).
  final double? currentOdoKm;

  /// A copy with the given fields changed; every other field is kept.
  SmartChargingPlanDraft copyWith({
    double? currentSoc,
    double? targetSoc,
    DateTime? hardDeadlineAt,
    ChargingStrategy? strategy,
    ChargingTimeMode? timeMode,
    String? chargingMode,
    double? currentOdoKm,
  }) => SmartChargingPlanDraft(
    vehicleId: vehicleId,
    currentSoc: currentSoc ?? this.currentSoc,
    targetSoc: targetSoc ?? this.targetSoc,
    hardDeadlineAt: hardDeadlineAt ?? this.hardDeadlineAt,
    strategy: strategy ?? this.strategy,
    timeMode: timeMode ?? this.timeMode,
    chargingMode: chargingMode ?? this.chargingMode,
    estimatedCapacityWh: estimatedCapacityWh,
    powerHintW: powerHintW,
    livePowerW: livePowerW,
    currentOdoKm: currentOdoKm ?? this.currentOdoKm,
  );

  SmartChargingPlanDraft withPower({double? powerHintW, double? livePowerW}) =>
      SmartChargingPlanDraft(
        vehicleId: vehicleId,
        currentSoc: currentSoc,
        targetSoc: targetSoc,
        hardDeadlineAt: hardDeadlineAt,
        strategy: strategy,
        timeMode: timeMode,
        chargingMode: chargingMode,
        estimatedCapacityWh: estimatedCapacityWh,
        powerHintW: powerHintW,
        livePowerW: livePowerW,
        currentOdoKm: currentOdoKm,
      );

  String? validate({DateTime? now}) {
    final reference = now ?? DateTime.now();
    if (vehicleId.trim().isEmpty) return 'Chưa chọn xe.';
    if (!currentSoc.isFinite || currentSoc < 0 || currentSoc > 100) {
      return 'Mức pin hiện tại phải từ 0–100%.';
    }
    if (!targetSoc.isFinite || targetSoc <= currentSoc || targetSoc > 100) {
      return 'Mức pin muốn sạc phải cao hơn pin hiện tại.';
    }
    if (!hardDeadlineAt.isAfter(reference)) {
      return 'Thời điểm dừng phải ở tương lai.';
    }
    // Capacity is optional for the deployed AI model. Missing capacity only
    // disables Wh/SOC-derived KPIs and physics fallback; it must not block a
    // real server-side AI prediction.
    return null;
  }
}

/// QA 158: the gauge is right after a charge that reached full and drifts
/// with every charge after it. The server says how far it is from that
/// anchor and what error to expect.
class GaugeTrust {
  const GaugeTrust({
    required this.level,
    this.anchored = false,
    this.sessionsSinceFull = 0,
    this.expectedErrorPct,
  });

  /// high | medium | low
  final String level;
  final bool anchored;
  final int sessionsSinceFull;
  final double? expectedErrorPct;

  bool get isHigh => level == 'high';

  static GaugeTrust? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final level = raw['level']?.toString();
    if (level != 'high' && level != 'medium' && level != 'low') return null;
    return GaugeTrust(
      level: level!,
      anchored: raw['anchored'] == true,
      sessionsSinceFull: (raw['sessionsSinceFull'] as num?)?.round() ?? 0,
      expectedErrorPct: (raw['expectedErrorPct'] as num?)?.toDouble(),
    );
  }

  static String _pct(double value) =>
      (value - value.roundToDouble()).abs() < 0.05
      ? '${value.round()}%'
      : '${value.toStringAsFixed(1)}%';

  /// The line under a forecast to a % below full.
  String line(double marginPct) {
    final error = expectedErrorPct;
    final parts = <String>[
      if (!anchored)
        'Chưa có lần sạc đầy nào làm mốc'
      else if (!isHigh)
        'Đã $sessionsSinceFull lần chưa sạc đầy',
      if (error != null) 'sai số dự kiến khoảng ${_pct(error)}',
      if (marginPct > 0) 'app sạc dư ${_pct(marginPct)}',
    ];
    final text = parts.join(' · ');
    return text.isEmpty ? text : text[0].toUpperCase() + text.substring(1);
  }
}

class SmartChargingPlanPreview {
  const SmartChargingPlanPreview({
    required this.draft,
    required this.predictedMinutes,
    required this.aiStopAt,
    required this.effectiveStopAt,
    required this.predictionSource,
    required this.isPhysicsFallback,
    required this.isImpossible,
    this.previewId,
    this.expiresAt,
    this.predictionConfidence,
    this.warning,
    this.predictedDurationSeconds,
    this.modelKey = 'charging_time',
    this.modelVersion = 'unknown',
    this.runtimeHealth = 'unknown',
    this.warnings = const [],
    this.fallbackReason,
    this.analyzedAt,
    this.aiChargeEligible = true,
    this.isDisplayOnly = false,
    this.etaCandidates = const [],
    this.fusionReason = 'global_ai_only',
    this.profileVersion,
    this.adapterVersion,
    this.capacityConfidence,
    this.efficiencyConfidence,
    this.effectiveCapacityWh,
    this.personalizationStage = 'base',
    this.guardrailClamped = false,
    this.guardrailWarnings = const [],
    this.stopMode = 'timer',
    this.estimateLowSeconds,
    this.estimateHighSeconds,
    this.whPerPct,
    this.chargePowerW,
    this.powerSource,
    this.socMae,
    this.learnedSamples = 0,
    this.deviceTimerSeconds,
    this.gaugeTrust,
    this.driftMarginPct = 0,
  });

  final SmartChargingPlanDraft draft;
  final int predictedMinutes;
  final DateTime aiStopAt;
  final DateTime effectiveStopAt;
  final String predictionSource;
  final double? predictionConfidence;
  final bool isPhysicsFallback;
  final bool isImpossible;
  final String? warning;
  final int? predictedDurationSeconds;
  final String modelKey;
  final String modelVersion;
  final String runtimeHealth;
  final List<String> warnings;
  final String? fallbackReason;
  final DateTime? analyzedAt;
  final bool aiChargeEligible;

  /// A forecast is not a backend authorization or a device safety receipt.
  final bool isDisplayOnly;
  final List<EtaCandidate> etaCandidates;
  final String fusionReason;
  final String? profileVersion;
  final String? adapterVersion;
  final double? capacityConfidence;
  final double? efficiencyConfidence;
  final double? effectiveCapacityWh;
  final String personalizationStage;
  final bool guardrailClamped;
  final List<String> guardrailWarnings;

  /// Task 126: "target" = the server switches off at the target %, the Shelly
  /// timer ([deviceTimerSeconds]) is only the safety ceiling.
  final String stopMode;
  final int? estimateLowSeconds;
  final int? estimateHighSeconds;

  /// Wall Wh per 1 % of battery the estimate used (learned or catalog).
  final double? whPerPct;
  final double? chargePowerW;

  /// live | personal | vehicle | default
  final String? powerSource;

  /// Mean absolute SoC error (%) on this vehicle's confirmed charges.
  final double? socMae;
  final int learnedSamples;
  final int? deviceTimerSeconds;

  /// QA 158: how far the gauge is from its last full charge, and the extra
  /// % the server charges for it. Null from an older server.
  final GaugeTrust? gaugeTrust;
  final double driftMarginPct;

  bool get isTargetMode => stopMode == 'target' && !isDisplayOnly;

  /// Latest moment the Shelly timer switches off on its own.
  DateTime? get safetyCeilingAt => deviceTimerSeconds == null
      ? null
      : (analyzedAt ?? DateTime.now()).add(
          Duration(seconds: deviceTimerSeconds!),
        );

  String get personalizationLabel {
    if (isTargetMode) {
      if (learnedSamples <= 0) {
        return 'Ước tính theo dung lượng xe · nhập % sau sạc để app học';
      }
      final error = socMae;
      return error == null || learnedSamples < 2
          ? 'Đã học từ $learnedSamples lần sạc của bạn'
          : 'Học từ $learnedSamples lần sạc · sai số khoảng ±${error.toStringAsFixed(error < 10 ? 1 : 0)}%';
    }
    return switch (personalizationStage) {
      'personalized' => 'Đã cá nhân hóa cho xe này',
      'calibrating' => 'Đang học thói quen sạc',
      _ => 'Đang làm quen với xe của bạn',
    };
  }

  /// Present for server-generated previews. It prevents clients from changing
  /// the prediction between preview and Start.
  final String? previewId;
  final DateTime? expiresAt;

  factory SmartChargingPlanPreview.fromPrediction({
    required SmartChargingPlanDraft draft,
    required int predictedMinutes,
    required String source,
    double? confidence,
    int? predictedDurationSeconds,
    DateTime? now,
    bool? aiChargeEligible,
    bool isDisplayOnly = false,
  }) {
    final reference = now ?? DateTime.now();
    final durationSeconds = predictedDurationSeconds ?? predictedMinutes * 60;
    final aiStop = reference.add(Duration(seconds: durationSeconds));
    final effective = switch (draft.strategy) {
      ChargingStrategy.targetSoc =>
        aiStop.isBefore(draft.hardDeadlineAt) ? aiStop : draft.hardDeadlineAt,
      ChargingStrategy.deadline => draft.hardDeadlineAt,
      ChargingStrategy.smartCombined =>
        aiStop.isBefore(draft.hardDeadlineAt) ? aiStop : draft.hardDeadlineAt,
      ChargingStrategy.aiTarget => aiStop,
      ChargingStrategy.manualTimed => aiStop,
    };
    final impossible = aiStop.isAfter(draft.hardDeadlineAt);
    return SmartChargingPlanPreview(
      draft: draft,
      predictedMinutes: predictedMinutes,
      aiStopAt: aiStop,
      effectiveStopAt: effective,
      predictionSource: source,
      predictionConfidence: confidence,
      isPhysicsFallback: source == 'physics_fallback',
      isImpossible: impossible,
      predictedDurationSeconds: durationSeconds,
      runtimeHealth: source == 'ai_model' ? 'loaded' : 'fallback',
      modelVersion: source == 'ai_model' ? 'unknown' : 'heuristic-v1',
      fallbackReason: source == 'ai_model' ? null : source,
      aiChargeEligible:
          aiChargeEligible ??
          (source == 'ai_model' || source == 'physics_fallback'),
      isDisplayOnly: isDisplayOnly,
      analyzedAt: reference,
      warning: impossible
          ? 'Không đủ thời gian để đạt mức pin muốn sạc trước hạn dừng.'
          : null,
    );
  }
}

class SmartChargingSessionRequest {
  const SmartChargingSessionRequest({
    required this.vehicleId,
    required this.startSoc,
    required this.targetSoc,
    required this.predictedMinutes,
    required this.startedAt,
    required this.predictedFullAt,
    required this.chargingMode,
    this.predictionSource,
    this.predictionConfidence,
    this.strategy = ChargingStrategy.smartCombined,
    this.hardDeadlineAt,
    this.estimatedCapacityWh,
    this.acknowledgeEstimatedSoc = false,
    this.predictedDurationSeconds,
    this.modelKey = 'charging_time',
    this.modelVersion = 'unknown',
    this.runtimeHealth = 'unknown',
    this.predictionWarnings = const [],
    this.fallbackReason,
    this.predictionAnalyzedAt,
    this.etaCandidates = const [],
    this.fusionReason = 'global_ai_only',
    this.profileVersion,
    this.adapterVersion,
  });

  final String vehicleId;
  final double startSoc;
  final double targetSoc;
  final int predictedMinutes;
  final DateTime startedAt;
  final DateTime predictedFullAt;
  final String chargingMode;
  final String? predictionSource;
  final double? predictionConfidence;
  final ChargingStrategy strategy;
  final DateTime? hardDeadlineAt;
  final double? estimatedCapacityWh;
  final bool acknowledgeEstimatedSoc;
  final int? predictedDurationSeconds;
  final String modelKey;
  final String modelVersion;
  final String runtimeHealth;
  final List<String> predictionWarnings;
  final String? fallbackReason;
  final DateTime? predictionAnalyzedAt;
  final List<EtaCandidate> etaCandidates;
  final String fusionReason;
  final String? profileVersion;
  final String? adapterVersion;

  Map<String, dynamic> toJson() => {
    'vehicle_id': vehicleId,
    'start_soc': startSoc,
    'target_soc': targetSoc,
    'predicted_minutes': predictedMinutes,
    'started_at': startedAt.toIso8601String(),
    'predicted_full_at': predictedFullAt.toIso8601String(),
    'charging_mode': chargingMode,
    if (predictionSource != null) 'prediction_source': predictionSource,
    if (predictionConfidence != null)
      'prediction_confidence': predictionConfidence,
    if (predictedDurationSeconds != null)
      'predicted_duration_seconds': predictedDurationSeconds,
    'model_key': modelKey,
    'model_version': modelVersion,
    'runtime_health': runtimeHealth,
    'prediction_warnings': predictionWarnings,
    if (fallbackReason != null) 'fallback_reason': fallbackReason,
    if (predictionAnalyzedAt != null)
      'prediction_analyzed_at': predictionAnalyzedAt!.toIso8601String(),
  };

  Map<String, dynamic> toAutomaticJson() => {
    ...toJson(),
    'strategy': strategy.wireValue,
    'hard_deadline_at': (hardDeadlineAt ?? predictedFullAt)
        .toUtc()
        .toIso8601String(),
    if (estimatedCapacityWh != null)
      'estimated_capacity_wh': estimatedCapacityWh,
    'acknowledge_estimated_soc': acknowledgeEstimatedSoc,
  };
}

class SmartChargingSessionResponse {
  const SmartChargingSessionResponse({
    required this.success,
    required this.sessionId,
    required this.mode,
    required this.receivedAt,
  });

  final bool success;
  final String sessionId;
  final String mode;
  final DateTime receivedAt;

  factory SmartChargingSessionResponse.fromJson(Map<String, dynamic> json) {
    final success = json['success'];
    final sessionId = json['session_id'];
    final mode = json['mode'];
    final receivedAt = DateTime.tryParse(json['received_at']?.toString() ?? '');
    if (success is! bool ||
        sessionId is! String ||
        sessionId.isEmpty ||
        mode != 'monitor_only' ||
        receivedAt == null) {
      throw const FormatException('Invalid monitoring session response.');
    }
    return SmartChargingSessionResponse(
      success: success,
      sessionId: sessionId,
      mode: mode as String,
      receivedAt: receivedAt,
    );
  }
}

class SmartChargingSession {
  const SmartChargingSession({
    required this.sessionId,
    required this.vehicleId,
    required this.state,
    required this.strategy,
    required this.startSoc,
    required this.targetSoc,
    required this.predictedMinutes,
    required this.predictionSource,
    required this.createdAt,
    required this.updatedAt,
    required this.aiStopAt,
    required this.hardDeadlineAt,
    required this.effectiveStopAt,
    required this.absoluteSafetyStopAt,
    required this.shadowMode,
    required this.version,
    this.predictionConfidence,
    this.estimatedCapacityWh,
    this.startedAt,
    this.stoppedAt,
    this.stopReason,
    this.relayVerified = false,
    this.baselineEnergyWh,
    this.lastMeterEnergyWh,
    this.energyUsedWh = 0,
    this.energyQuality = 'good',
    this.estimatedSoc,
    this.estimatedStoredEnergyWh,
    this.chargingEfficiency,
    this.capacitySource,
    this.capacityRevision,
    this.socEstimateSource,
    this.socEstimateQuality = 'unavailable',
    this.socEstimationVersion = 1,
    this.wouldHaveTurnedOffAt,
    this.lastError,
    this.deviceId,
    this.transport,
    this.predictedDurationSeconds,
    this.modelKey = 'charging_time',
    this.modelVersion = 'unknown',
    this.runtimeHealth = 'unknown',
    this.predictionWarnings = const [],
    this.fallbackReason,
    this.predictionAnalyzedAt,
    this.timerVerified = false,
    this.idempotencyKey,
    this.etaCandidates = const [],
    this.fusionReason = 'global_ai_only',
    this.profileVersion,
    this.adapterVersion,
    this.safetyEvents = const [],
    this.anomalyEventsJson = const [],
    this.actualEndSoc,
    this.trainingEligible = false,
    this.telemetryCoverage = 0,
    this.ownerUid,
    this.personalizationStage = 'base',
    this.baseAiMinutes,
    this.physicsMinutes,
    this.personalMinutes,
    this.finalMinutes,
    this.fusionWeights = const {},
    this.effectiveCapacityWh,
    this.nominalCapacityWh,
    this.stateOfHealth,
    this.shellyTemperatureC,
    this.batteryTemperatureC,
    this.averagePowerW,
    this.peakPowerW,
    this.averageVoltageV,
    this.averageCurrentA,
    this.tariffVndPerKwhSnapshot,
    this.estimatedCostVnd,
    this.costQuality = 'unavailable',
    this.userStopReason = UserStopReason.none,
    this.trainingState = 'pending',
    this.trainingReason,
    this.whPerSocPercent,
    this.hardwareTimeoutSeconds,
    this.telemetrySamples = const [],
    this.stopMode = 'timer',
    this.targetEnergyWh,
    this.modelWhPerPct,
    this.socError,
    this.endOdoKm,
  });

  final String sessionId;

  final String vehicleId;
  final ChargingSessionState state;
  final ChargingStrategy strategy;
  final double startSoc;
  final double targetSoc;
  final int predictedMinutes;
  final String predictionSource;
  final double? predictionConfidence;
  final double? estimatedCapacityWh;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? startedAt;
  final DateTime aiStopAt;
  final DateTime hardDeadlineAt;
  final DateTime effectiveStopAt;
  final DateTime absoluteSafetyStopAt;
  final DateTime? stoppedAt;
  final ChargingStopReason? stopReason;
  final bool relayVerified;
  final double? baselineEnergyWh;
  final double? lastMeterEnergyWh;
  final double energyUsedWh;
  final String energyQuality;
  final double? estimatedSoc;
  final double? estimatedStoredEnergyWh;
  final double? chargingEfficiency;
  final String? capacitySource;
  final int? capacityRevision;
  final String? socEstimateSource;
  final String socEstimateQuality;
  final int socEstimationVersion;
  final bool shadowMode;
  final DateTime? wouldHaveTurnedOffAt;
  final int version;
  final String? lastError;
  final String? deviceId;
  final String? transport;
  final int? predictedDurationSeconds;
  final String modelKey;
  final String modelVersion;
  final String runtimeHealth;
  final List<String> predictionWarnings;
  final String? fallbackReason;
  final DateTime? predictionAnalyzedAt;
  final bool timerVerified;
  final String? idempotencyKey;
  final List<EtaCandidate> etaCandidates;
  final String fusionReason;
  final String? profileVersion;
  final String? adapterVersion;
  final List<SmartChargeSafetyEvent> safetyEvents;

  /// QA 167: what the server's anomaly detector saw (raw, see
  /// [anomalyEvents]); shadow events are only for develop mode.
  final List<Map<String, dynamic>> anomalyEventsJson;
  List<ChargeAnomalyEvent> get anomalyEvents =>
      ChargeAnomalyEvent.listFrom(anomalyEventsJson);
  final double? actualEndSoc;
  final bool trainingEligible;
  final double telemetryCoverage;
  final String? ownerUid;
  final String personalizationStage;
  final double? baseAiMinutes;
  final double? physicsMinutes;
  final double? personalMinutes;
  final double? finalMinutes;
  final Map<String, double> fusionWeights;
  final double? effectiveCapacityWh;
  final double? nominalCapacityWh;
  final double? stateOfHealth;
  final double? shellyTemperatureC;
  final double? batteryTemperatureC;
  final double? averagePowerW;
  final double? peakPowerW;
  final double? averageVoltageV;
  final double? averageCurrentA;
  final double? tariffVndPerKwhSnapshot;
  final double? estimatedCostVnd;
  final String costQuality;
  final UserStopReason userStopReason;
  final String trainingState;
  final String? trainingReason;
  final double? whPerSocPercent;
  final int? hardwareTimeoutSeconds;
  final List<Map<String, dynamic>> telemetrySamples;

  /// Task 126: "target" = the server cuts at [targetSoc]; [effectiveStopAt]
  /// is then only the Shelly safety ceiling, [aiStopAt] the estimate.
  final String stopMode;
  final double? targetEnergyWh;
  final double? modelWhPerPct;

  /// Estimated minus user-confirmed end % (positive = estimate was high).
  final double? socError;
  final double? endOdoKm;

  bool get isTargetMode => stopMode == 'target';

  /// Wall Wh still to deliver before the server cuts at the target.
  double? get remainingTargetWh {
    final target = targetEnergyWh;
    if (target == null) return null;
    final left = target - energyUsedWh;
    return left > 0 ? left : 0;
  }

  Duration remaining([DateTime? now]) {
    final value = effectiveStopAt.difference(now ?? DateTime.now());
    return value.isNegative ? Duration.zero : value;
  }

  factory SmartChargingSession.fromJson(Map<String, dynamic> json) {
    DateTime requiredTime(String key) {
      final value = DateTime.tryParse(json[key]?.toString() ?? '');
      if (value == null) throw FormatException('Invalid $key.');
      return value;
    }

    double number(String key, [double fallback = 0]) =>
        (json[key] as num?)?.toDouble() ?? fallback;
    final id = json['session_id'];
    final vehicleId = json['vehicle_id'];
    final version = json['version'];
    if (id is! String ||
        id.isEmpty ||
        vehicleId is! String ||
        version is! int) {
      throw const FormatException('Invalid smart charging session.');
    }
    return SmartChargingSession(
      sessionId: id,
      vehicleId: vehicleId,
      state: ChargingSessionState.fromJson(json['state']),
      strategy: ChargingStrategy.fromJson(json['strategy']),
      startSoc: number('start_soc'),
      targetSoc: number('target_soc'),
      predictedMinutes: (json['predicted_minutes'] as num?)?.round() ?? 0,
      predictionSource: json['prediction_source']?.toString() ?? 'unknown',
      predictionConfidence: (json['prediction_confidence'] as num?)?.toDouble(),
      estimatedCapacityWh: (json['estimated_capacity_wh'] as num?)?.toDouble(),
      createdAt: requiredTime('created_at'),
      updatedAt: requiredTime('updated_at'),
      startedAt: DateTime.tryParse(json['started_at']?.toString() ?? ''),
      aiStopAt: requiredTime('ai_stop_at'),
      hardDeadlineAt: requiredTime('hard_deadline_at'),
      effectiveStopAt: requiredTime('effective_stop_at'),
      absoluteSafetyStopAt: requiredTime('absolute_safety_stop_at'),
      stoppedAt: DateTime.tryParse(json['stopped_at']?.toString() ?? ''),
      stopReason: ChargingStopReason.fromJson(json['stop_reason']),
      relayVerified: json['relay_verified'] == true,
      baselineEnergyWh: (json['baseline_energy_wh'] as num?)?.toDouble(),
      lastMeterEnergyWh: (json['last_meter_energy_wh'] as num?)?.toDouble(),
      energyUsedWh: number('energy_used_wh'),
      energyQuality: json['energy_quality']?.toString() ?? 'good',
      estimatedSoc: (json['estimated_soc'] as num?)?.toDouble(),
      estimatedStoredEnergyWh: (json['estimated_stored_energy_wh'] as num?)
          ?.toDouble(),
      chargingEfficiency: (json['charging_efficiency'] as num?)?.toDouble(),
      capacitySource: json['capacity_source']?.toString(),
      capacityRevision: (json['capacity_revision'] as num?)?.toInt(),
      socEstimateSource: json['soc_estimate_source']?.toString(),
      socEstimateQuality:
          json['soc_estimate_quality']?.toString() ?? 'unavailable',
      socEstimationVersion:
          (json['soc_estimation_version'] as num?)?.toInt() ?? 1,
      shadowMode: json['shadow_mode'] != false,
      wouldHaveTurnedOffAt: DateTime.tryParse(
        json['would_have_turned_off_at']?.toString() ?? '',
      ),
      version: version,
      lastError: json['last_error']?.toString(),
      deviceId: json['device_id']?.toString(),
      transport: json['transport']?.toString(),
      predictedDurationSeconds: (json['predicted_duration_seconds'] as num?)
          ?.round(),
      modelKey: json['model_key']?.toString() ?? 'charging_time',
      modelVersion: json['model_version']?.toString() ?? 'unknown',
      runtimeHealth: json['runtime_health']?.toString() ?? 'unknown',
      predictionWarnings: ((json['prediction_warnings'] as List?) ?? const [])
          .map((item) => item.toString())
          .toList(),
      fallbackReason: json['fallback_reason']?.toString(),
      predictionAnalyzedAt: DateTime.tryParse(
        json['prediction_analyzed_at']?.toString() ?? '',
      ),
      timerVerified: json['timer_verified'] == true,
      idempotencyKey: json['idempotency_key']?.toString(),
      etaCandidates: ((json['eta_candidates'] as List?) ?? const [])
          .whereType<Map>()
          .map((item) => EtaCandidate.fromJson(Map<String, dynamic>.from(item)))
          .toList(),
      fusionReason: json['fusion_reason']?.toString() ?? 'global_ai_only',
      profileVersion: json['profile_version']?.toString(),
      adapterVersion: json['adapter_version']?.toString(),
      safetyEvents: ((json['safety_events'] as List?) ?? const [])
          .whereType<Map>()
          .map(
            (item) => SmartChargeSafetyEvent.fromJson(
              Map<String, dynamic>.from(item),
            ),
          )
          .toList(),
      anomalyEventsJson: ((json['anomaly_events'] as List?) ?? const [])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList(),
      actualEndSoc: (json['actual_end_soc'] as num?)?.toDouble(),
      trainingEligible: json['training_eligible'] == true,
      telemetryCoverage: (json['telemetry_coverage'] as num?)?.toDouble() ?? 0,
      ownerUid: json['owner_uid']?.toString(),
      personalizationStage: json['personalization_stage']?.toString() ?? 'base',
      baseAiMinutes: (json['base_ai_minutes'] as num?)?.toDouble(),
      physicsMinutes: (json['physics_minutes'] as num?)?.toDouble(),
      personalMinutes: (json['personal_minutes'] as num?)?.toDouble(),
      finalMinutes: (json['final_minutes'] as num?)?.toDouble(),
      fusionWeights: json['fusion_weights'] is Map
          ? Map<String, dynamic>.from(
              json['fusion_weights'] as Map,
            ).map((key, value) => MapEntry(key, (value as num).toDouble()))
          : const {},
      effectiveCapacityWh: (json['effective_capacity_wh'] as num?)?.toDouble(),
      nominalCapacityWh: (json['nominal_capacity_wh'] as num?)?.toDouble(),
      stateOfHealth: (json['state_of_health'] as num?)?.toDouble(),
      shellyTemperatureC: (json['shelly_temperature_c'] as num?)?.toDouble(),
      batteryTemperatureC: (json['battery_temperature_c'] as num?)?.toDouble(),
      averagePowerW: (json['average_power_w'] as num?)?.toDouble(),
      peakPowerW: (json['peak_power_w'] as num?)?.toDouble(),
      averageVoltageV: (json['average_voltage_v'] as num?)?.toDouble(),
      averageCurrentA: (json['average_current_a'] as num?)?.toDouble(),
      tariffVndPerKwhSnapshot:
          ((json['tariff_vnd_per_kwh_snapshot'] ??
                      json['tariffVndPerKwhSnapshot'])
                  as num?)
              ?.toDouble(),
      estimatedCostVnd:
          ((json['estimated_cost_vnd'] ?? json['estimatedCostVnd']) as num?)
              ?.toDouble(),
      costQuality:
          (json['cost_quality'] ?? json['costQuality'])?.toString() ??
          'unavailable',
      userStopReason: UserStopReason.fromJson(json['user_stop_reason']),
      trainingState:
          json['personal_ai_training_state']?.toString() ?? 'pending',
      trainingReason: json['personal_ai_training_reason']?.toString(),
      whPerSocPercent:
          ((json['wh_per_soc_percent'] ?? json['whPerSocPercent']) as num?)
              ?.toDouble(),
      hardwareTimeoutSeconds:
          ((json['hardware_timeout_seconds'] ?? json['hardwareTimeoutSeconds'])
                  as num?)
              ?.round(),
      telemetrySamples:
          ((json['telemetry_samples'] ?? json['telemetrySamples']) as List?)
              ?.whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList() ??
          const [],
      stopMode: (json['stop_mode'] ?? json['stopMode'])?.toString() ?? 'timer',
      targetEnergyWh:
          ((json['target_energy_wh'] ?? json['targetEnergyWh']) as num?)
              ?.toDouble(),
      modelWhPerPct:
          ((json['model_wh_per_pct'] ?? json['modelWhPerPct']) as num?)
              ?.toDouble(),
      socError: ((json['soc_error'] ?? json['socError']) as num?)?.toDouble(),
      endOdoKm: ((json['end_odo_km'] ?? json['endOdoKm']) as num?)?.toDouble(),
    );
  }

  Map<String, dynamic> toJson() => {
    'session_id': sessionId,
    'vehicle_id': vehicleId,
    'state': state.wireValue,
    'strategy': strategy.wireValue,
    'start_soc': startSoc,
    'target_soc': targetSoc,
    'predicted_minutes': predictedMinutes,
    'prediction_source': predictionSource,
    if (predictionConfidence != null)
      'prediction_confidence': predictionConfidence,
    if (estimatedCapacityWh != null)
      'estimated_capacity_wh': estimatedCapacityWh,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
    if (startedAt != null) 'started_at': startedAt!.toIso8601String(),
    'ai_stop_at': aiStopAt.toIso8601String(),
    'hard_deadline_at': hardDeadlineAt.toIso8601String(),
    'effective_stop_at': effectiveStopAt.toIso8601String(),
    'absolute_safety_stop_at': absoluteSafetyStopAt.toIso8601String(),
    if (stoppedAt != null) 'stopped_at': stoppedAt!.toIso8601String(),
    if (stopReason != null) 'stop_reason': stopReason!.wireValue,
    'relay_verified': relayVerified,
    if (baselineEnergyWh != null) 'baseline_energy_wh': baselineEnergyWh,
    if (lastMeterEnergyWh != null) 'last_meter_energy_wh': lastMeterEnergyWh,
    'energy_used_wh': energyUsedWh,
    'energy_quality': energyQuality,
    if (estimatedSoc != null) 'estimated_soc': estimatedSoc,
    if (estimatedStoredEnergyWh != null)
      'estimated_stored_energy_wh': estimatedStoredEnergyWh,
    if (chargingEfficiency != null) 'charging_efficiency': chargingEfficiency,
    if (capacitySource != null) 'capacity_source': capacitySource,
    if (capacityRevision != null) 'capacity_revision': capacityRevision,
    if (socEstimateSource != null) 'soc_estimate_source': socEstimateSource,
    'soc_estimate_quality': socEstimateQuality,
    'soc_estimation_version': socEstimationVersion,
    'shadow_mode': shadowMode,
    if (wouldHaveTurnedOffAt != null)
      'would_have_turned_off_at': wouldHaveTurnedOffAt!.toIso8601String(),
    'version': version,
    if (lastError != null) 'last_error': lastError,
    if (deviceId != null) 'device_id': deviceId,
    if (transport != null) 'transport': transport,
    if (predictedDurationSeconds != null)
      'predicted_duration_seconds': predictedDurationSeconds,
    'model_key': modelKey,
    'model_version': modelVersion,
    'runtime_health': runtimeHealth,
    'prediction_warnings': predictionWarnings,
    if (fallbackReason != null) 'fallback_reason': fallbackReason,
    if (predictionAnalyzedAt != null)
      'prediction_analyzed_at': predictionAnalyzedAt!.toIso8601String(),
    'timer_verified': timerVerified,
    if (idempotencyKey != null) 'idempotency_key': idempotencyKey,
    'eta_candidates': etaCandidates
        .map(
          (item) => {
            'source': item.source,
            'durationSeconds': item.durationSeconds,
            'weight': item.weight,
            'confidence': item.confidence,
            'available': item.available,
            if (item.reason != null) 'reason': item.reason,
          },
        )
        .toList(),
    'fusion_reason': fusionReason,
    if (profileVersion != null) 'profile_version': profileVersion,
    if (adapterVersion != null) 'adapter_version': adapterVersion,
    if (anomalyEventsJson.isNotEmpty) 'anomaly_events': anomalyEventsJson,
    'safety_events': safetyEvents
        .map(
          (item) => {
            'kind': item.kind,
            'severity': item.severity,
            'message': item.message,
            if (item.observedValue != null) 'observedValue': item.observedValue,
            if (item.createdAt != null)
              'createdAt': item.createdAt!.toIso8601String(),
          },
        )
        .toList(),
    if (actualEndSoc != null) 'actual_end_soc': actualEndSoc,
    'training_eligible': trainingEligible,
    'telemetry_coverage': telemetryCoverage,
    if (ownerUid != null) 'owner_uid': ownerUid,
    'personalization_stage': personalizationStage,
    if (baseAiMinutes != null) 'base_ai_minutes': baseAiMinutes,
    if (physicsMinutes != null) 'physics_minutes': physicsMinutes,
    if (personalMinutes != null) 'personal_minutes': personalMinutes,
    if (finalMinutes != null) 'final_minutes': finalMinutes,
    'fusion_weights': fusionWeights,
    if (effectiveCapacityWh != null)
      'effective_capacity_wh': effectiveCapacityWh,
    if (nominalCapacityWh != null) 'nominal_capacity_wh': nominalCapacityWh,
    if (stateOfHealth != null) 'state_of_health': stateOfHealth,
    if (shellyTemperatureC != null) 'shelly_temperature_c': shellyTemperatureC,
    if (batteryTemperatureC != null)
      'battery_temperature_c': batteryTemperatureC,
    if (averagePowerW != null) 'average_power_w': averagePowerW,
    if (peakPowerW != null) 'peak_power_w': peakPowerW,
    if (averageVoltageV != null) 'average_voltage_v': averageVoltageV,
    if (averageCurrentA != null) 'average_current_a': averageCurrentA,
    if (tariffVndPerKwhSnapshot != null)
      'tariff_vnd_per_kwh_snapshot': tariffVndPerKwhSnapshot,
    if (estimatedCostVnd != null) 'estimated_cost_vnd': estimatedCostVnd,
    'cost_quality': costQuality,
    'user_stop_reason': userStopReason.wireValue,
    'personal_ai_training_state': trainingState,
    if (trainingReason != null) 'personal_ai_training_reason': trainingReason,
    if (whPerSocPercent != null) 'wh_per_soc_percent': whPerSocPercent,
    if (hardwareTimeoutSeconds != null)
      'hardware_timeout_seconds': hardwareTimeoutSeconds,
    'telemetry_samples': telemetrySamples,
    'stop_mode': stopMode,
    if (targetEnergyWh != null) 'target_energy_wh': targetEnergyWh,
    if (modelWhPerPct != null) 'model_wh_per_pct': modelWhPerPct,
    if (socError != null) 'soc_error': socError,
    if (endOdoKm != null) 'end_odo_km': endOdoKm,
  };

  SmartChargingSession copyWith({
    ChargingSessionState? state,
    DateTime? updatedAt,
    DateTime? startedAt,
    DateTime? stoppedAt,
    DateTime? effectiveStopAt,
    ChargingStopReason? stopReason,
    bool? relayVerified,
    double? baselineEnergyWh,
    double? lastMeterEnergyWh,
    double? energyUsedWh,
    double? estimatedSoc,
    double? estimatedStoredEnergyWh,
    double? chargingEfficiency,
    String? capacitySource,
    int? capacityRevision,
    String? socEstimateSource,
    String? socEstimateQuality,
    int? socEstimationVersion,
    String? energyQuality,
    int? version,
    String? lastError,
    String? transport,
    bool? timerVerified,
    UserStopReason? userStopReason,
    String? trainingState,
    String? trainingReason,
    double? tariffVndPerKwhSnapshot,
    double? estimatedCostVnd,
    String? costQuality,
    double? actualEndSoc,
    double? socError,
    double? endOdoKm,
  }) => SmartChargingSession(
    sessionId: sessionId,
    vehicleId: vehicleId,
    state: state ?? this.state,
    strategy: strategy,
    startSoc: startSoc,
    targetSoc: targetSoc,
    predictedMinutes: predictedMinutes,
    predictionSource: predictionSource,
    predictionConfidence: predictionConfidence,
    estimatedCapacityWh: estimatedCapacityWh,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    startedAt: startedAt ?? this.startedAt,
    aiStopAt: aiStopAt,
    hardDeadlineAt: hardDeadlineAt,
    effectiveStopAt: effectiveStopAt ?? this.effectiveStopAt,
    absoluteSafetyStopAt: absoluteSafetyStopAt,
    stoppedAt: stoppedAt ?? this.stoppedAt,
    stopReason: stopReason ?? this.stopReason,
    relayVerified: relayVerified ?? this.relayVerified,
    baselineEnergyWh: baselineEnergyWh ?? this.baselineEnergyWh,
    lastMeterEnergyWh: lastMeterEnergyWh ?? this.lastMeterEnergyWh,
    energyUsedWh: energyUsedWh ?? this.energyUsedWh,
    energyQuality: energyQuality ?? this.energyQuality,
    estimatedSoc: estimatedSoc ?? this.estimatedSoc,
    estimatedStoredEnergyWh:
        estimatedStoredEnergyWh ?? this.estimatedStoredEnergyWh,
    chargingEfficiency: chargingEfficiency ?? this.chargingEfficiency,
    capacitySource: capacitySource ?? this.capacitySource,
    capacityRevision: capacityRevision ?? this.capacityRevision,
    socEstimateSource: socEstimateSource ?? this.socEstimateSource,
    socEstimateQuality: socEstimateQuality ?? this.socEstimateQuality,
    socEstimationVersion: socEstimationVersion ?? this.socEstimationVersion,
    shadowMode: shadowMode,
    wouldHaveTurnedOffAt: wouldHaveTurnedOffAt,
    version: version ?? this.version,
    lastError: lastError ?? this.lastError,
    deviceId: deviceId,
    transport: transport ?? this.transport,
    predictedDurationSeconds: predictedDurationSeconds,
    modelKey: modelKey,
    modelVersion: modelVersion,
    runtimeHealth: runtimeHealth,
    predictionWarnings: predictionWarnings,
    fallbackReason: fallbackReason,
    predictionAnalyzedAt: predictionAnalyzedAt,
    timerVerified: timerVerified ?? this.timerVerified,
    idempotencyKey: idempotencyKey,
    etaCandidates: etaCandidates,
    fusionReason: fusionReason,
    profileVersion: profileVersion,
    adapterVersion: adapterVersion,
    safetyEvents: safetyEvents,
    anomalyEventsJson: anomalyEventsJson,
    actualEndSoc: actualEndSoc ?? this.actualEndSoc,
    trainingEligible: trainingEligible,
    telemetryCoverage: telemetryCoverage,
    ownerUid: ownerUid,
    personalizationStage: personalizationStage,
    baseAiMinutes: baseAiMinutes,
    physicsMinutes: physicsMinutes,
    personalMinutes: personalMinutes,
    finalMinutes: finalMinutes,
    fusionWeights: fusionWeights,
    effectiveCapacityWh: effectiveCapacityWh,
    nominalCapacityWh: nominalCapacityWh,
    stateOfHealth: stateOfHealth,
    shellyTemperatureC: shellyTemperatureC,
    batteryTemperatureC: batteryTemperatureC,
    averagePowerW: averagePowerW,
    peakPowerW: peakPowerW,
    averageVoltageV: averageVoltageV,
    averageCurrentA: averageCurrentA,
    tariffVndPerKwhSnapshot:
        tariffVndPerKwhSnapshot ?? this.tariffVndPerKwhSnapshot,
    estimatedCostVnd: estimatedCostVnd ?? this.estimatedCostVnd,
    costQuality: costQuality ?? this.costQuality,
    userStopReason: userStopReason ?? this.userStopReason,
    trainingState: trainingState ?? this.trainingState,
    trainingReason: trainingReason ?? this.trainingReason,
    // Kept through copies (these were silently dropped before Task 126).
    whPerSocPercent: whPerSocPercent,
    hardwareTimeoutSeconds: hardwareTimeoutSeconds,
    telemetrySamples: telemetrySamples,
    stopMode: stopMode,
    targetEnergyWh: targetEnergyWh,
    modelWhPerPct: modelWhPerPct,
    socError: socError ?? this.socError,
    endOdoKm: endOdoKm ?? this.endOdoKm,
  );
}
