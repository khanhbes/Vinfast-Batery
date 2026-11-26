import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/smart_charger_binding.dart';
import '../models/smart_charger_capabilities.dart';
import '../models/smart_charger_status.dart';
import '../models/smart_charge_history.dart';
import '../models/smart_charging_session.dart';
import '../services/charging_prediction_adapter.dart';
import '../services/server_smart_charger_service.dart';
import '../services/smart_charger_credentials_service.dart';
import '../services/smart_charger_service.dart';
import '../services/shelly_charge_log_service.dart';

abstract interface class SmartChargerRepository {
  bool get calibrationIsServerOwned;
  SmartChargeTelemetryOwner get telemetryOwner;
  Future<SmartChargerBinding?> binding({String? vehicleId});
  Future<SmartChargerCapabilities> capabilities({String? vehicleId});
  Future<SmartChargerStatus> status({String? vehicleId});
  Future<SmartChargerLiveSnapshot> live({
    String? vehicleId,
    bool shared = false,
  });
  Future<SmartChargingPlanPreview> preview(SmartChargingPlanDraft draft);
  Future<SmartChargingSession> start(
    SmartChargingPlanPreview preview,
    String idempotencyKey,
  );
  Future<SmartChargingSession?> current({String? vehicleId});
  Future<SmartChargeHistoryPage> getHistoryPage({
    int limit = 20,
    String? cursor,
    ChargingStrategy? strategy,
    String? vehicleId,
  });
  Future<List<SmartChargeTelemetryPoint>> getTelemetry(
    String sessionId, {
    String? after,
    int limit = 120,
  });

  /// [odoKm] (Task 126) is the optional odometer read with the battery %.
  /// [riddenSinceCharge] (QA 148): kept in the history, not learned from.
  Future<SmartChargeEnergySummary> confirmActualEndSoc(
    SmartChargingSession session,
    double soc, {
    double? odoKm,
    bool riddenSinceCharge = false,
  });
  Future<void> recordStatusSample(
    SmartChargingSession session,
    SmartChargerStatus status,
  );

  /// QA 135: a new target for the running target charge (server mode).
  Future<SmartChargingSession> updateTarget(
    SmartChargingSession session,
    double targetSoc,
  );

  /// QA 140: a new end time for the running timed charge (server mode).
  Future<SmartChargingSession> updateStopAt(
    SmartChargingSession session,
    DateTime stopAt,
  );
  Future<void> saveActiveSession(SmartChargingSession session);
  Future<void> flushPendingTelemetry(String sessionId);
  Future<void> hideSession(String sessionId);
  Future<void> privacyEraseSession(String sessionId, String confirmation);
  Future<SmartChargeStopResult> stop(
    String? sessionId, {
    int? expectedVersion,
    UserStopReason userStopReason = UserStopReason.none,
  });
  Future<SmartChargingSession> rearm(Duration duration);
  Future<void> manualOff({String? vehicleId});

  /// [targetSoc] is display/estimate context only; the device timer alone
  /// switches the relay off. [stopAt]: the clock time it ends (QA 140).
  Future<SmartChargingSession> manualOn(
    Duration duration,
    String idempotencyKey, {
    required String vehicleId,
    required double currentSoc,
    double? targetSoc,
    DateTime? stopAt,
  });
}

class SmartChargerLiveSnapshot {
  const SmartChargerLiveSnapshot({
    required this.status,
    this.session,
    this.capabilities,
    this.linkLostSince,
  });
  final SmartChargerStatus status;
  final SmartChargingSession? session;

  /// Task 126: the server could not reach the Shelly while the charge is
  /// running; [status] is then its last verified reading, not a live one.
  final DateTime? linkLostSince;

  /// Readiness returned with /live (server-cached); null on older servers.
  final SmartChargerCapabilities? capabilities;
}

enum SmartChargeTelemetryOwner { clientDirect, server }

class DirectSmartChargerRepository implements SmartChargerRepository {
  DirectSmartChargerRepository(
    this.service,
    this.predictor, {
    ServerSmartChargerService? previewService,
    ShellyChargeLogService? chargeLogs,
  }) : _previewService = previewService,
       _chargeLogs = chargeLogs;
  final SmartChargerService service;
  final ChargingPredictionAdapter predictor;
  final ServerSmartChargerService? _previewService;
  final ShellyChargeLogService? _chargeLogs;

  String _normalizeDeviceId(String value) =>
      value.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '').toLowerCase();
  @override
  bool get calibrationIsServerOwned => false;
  @override
  SmartChargeTelemetryOwner get telemetryOwner =>
      SmartChargeTelemetryOwner.clientDirect;

  @override
  Future<SmartChargerBinding?> binding({String? vehicleId}) async {
    final profile = await SmartChargerCredentialsService().readProfile(
      vehicleId: vehicleId,
    );
    if (profile == null) return null;
    final verification = await SmartChargerCredentialsService()
        .readVerification();
    return SmartChargerBinding(
      deviceId: profile.deviceId,
      displayName: profile.deviceName,
      model: profile.model,
      provider: 'direct',
      mode: SmartChargerConnectionMode.advancedDirect,
      powerMeterVerified: verification.powerMeterVerified,
      safeBootVerified: verification.safeBootVerified,
      noLoadTestVerified: verification.noLoadTestVerified,
      lastVerifiedAt: verification.lastVerifiedAt,
    );
  }

  @override
  Future<SmartChargerCapabilities> capabilities({String? vehicleId}) =>
      service.capabilities();

  @override
  Future<SmartChargerStatus> status({String? vehicleId}) => service.getStatus();
  @override
  Future<SmartChargerLiveSnapshot> live({
    String? vehicleId,
    bool shared = false,
  }) async {
    final status = await service.getStatus();
    return SmartChargerLiveSnapshot(status: status);
  }

  @override
  Future<SmartChargingPlanPreview> preview(SmartChargingPlanDraft draft) async {
    if (_previewService != null && !predictor.localOnly) {
      try {
        return await _previewService.createPreview(draft);
      } catch (_) {
        // Remote server preview failed; fall back to local predictor
      }
    }
    return predictor.predict(draft);
  }

  @override
  Future<SmartChargingSession> start(
    SmartChargingPlanPreview preview,
    String key,
  ) async {
    if (preview.isDisplayOnly) {
      throw const SmartChargerException(
        'Dự đoán chỉ để tham khảo. Hãy dùng Sạc theo giờ để xác nhận thời gian.',
        code: 'forecastDisplayOnly',
      );
    }
    return service.startAutomaticSession(
      SmartChargingSessionRequest(
        vehicleId: preview.draft.vehicleId,
        startSoc: preview.draft.currentSoc,
        targetSoc: preview.draft.targetSoc,
        predictedMinutes: preview.predictedMinutes,
        startedAt: DateTime.now(),
        predictedFullAt: preview.aiStopAt,
        chargingMode: preview.draft.chargingMode,
        predictionSource: preview.predictionSource,
        predictionConfidence: preview.predictionConfidence,
        strategy: preview.draft.strategy,
        // targetSoc/aiTarget use a relative ten-hour safety window created by
        // SmartChargerService at the moment the relay is armed. Forwarding the
        // draft's initialization-time deadline could silently shorten a fresh
        // a long ETA to only the time left since the screen was first opened.
        hardDeadlineAt:
            preview.draft.strategy == ChargingStrategy.deadline ||
                preview.draft.strategy == ChargingStrategy.smartCombined
            ? preview.draft.hardDeadlineAt
            : null,
        estimatedCapacityWh: preview.draft.estimatedCapacityWh,
        acknowledgeEstimatedSoc: true,
        predictedDurationSeconds: preview.predictedDurationSeconds,
        modelKey: preview.modelKey,
        modelVersion: preview.modelVersion,
        runtimeHealth: preview.runtimeHealth,
        predictionWarnings: preview.warnings,
        fallbackReason: preview.fallbackReason,
        predictionAnalyzedAt: preview.analyzedAt,
        etaCandidates: preview.etaCandidates,
        fusionReason: preview.fusionReason,
        profileVersion: preview.profileVersion,
        adapterVersion: preview.adapterVersion,
      ),
      idempotencyKey: key,
    );
  }

  @override
  Future<SmartChargingSession?> current({String? vehicleId}) async {
    // Check identity before reconciliation so merely browsing another
    // vehicle cannot terminalize or clear the active session.
    final local = await service.getCurrentSessionForVehicle(vehicleId);
    if (local != null) return local;
    // A second device has no local session. Restore the durable account
    // record, but do not treat it as permission to issue ON/rearm commands.
    return _chargeLogs?.getActiveSession(vehicleId: vehicleId);
  }

  @override
  Future<SmartChargeHistoryPage> getHistoryPage({
    int limit = 20,
    String? cursor,
    ChargingStrategy? strategy,
    String? vehicleId,
  }) async =>
      _chargeLogs?.getHistoryPage(
        limit: limit,
        cursor: cursor,
        strategy: strategy,
        vehicleId: vehicleId,
      ) ??
      _filteredLocalHistory(
        limit: limit,
        strategy: strategy,
        vehicleId: vehicleId,
      );

  Future<SmartChargeHistoryPage> _filteredLocalHistory({
    required int limit,
    ChargingStrategy? strategy,
    String? vehicleId,
  }) async {
    final all = await service.getSessionHistory(limit: 100);
    final filtered = all
        .where((item) {
          if (vehicleId != null &&
              vehicleId.isNotEmpty &&
              item.vehicleId != vehicleId) {
            return false;
          }
          if (strategy != null && item.strategy != strategy) return false;
          return true;
        })
        .take(limit)
        .toList();
    return SmartChargeHistoryPage(items: filtered);
  }

  @override
  Future<List<SmartChargeTelemetryPoint>> getTelemetry(
    String sessionId, {
    String? after,
    int limit = 120,
  }) => _chargeLogs?.getTelemetry(sessionId) ?? Future.value(const []);

  /// Direct (LAN) mode has no server cut-off to move.
  @override
  Future<SmartChargingSession> updateTarget(
    SmartChargingSession session,
    double targetSoc,
  ) => Future.error(
    const SmartChargerException(
      'Chỉ sửa được mục tiêu khi sạc qua máy chủ Pinova.',
      code: 'targetEditUnsupported',
    ),
  );

  @override
  Future<SmartChargingSession> updateStopAt(
    SmartChargingSession session,
    DateTime stopAt,
  ) => Future.error(
    const SmartChargerException(
      'Chỉ đổi được giờ ngắt khi sạc qua máy chủ Pinova.',
      code: 'stopAtUnsupported',
    ),
  );

  @override
  Future<SmartChargeEnergySummary> confirmActualEndSoc(
    SmartChargingSession session,
    double soc, {
    double? odoKm,
    bool riddenSinceCharge = false,
  }) {
    final logs = _chargeLogs;
    if (logs == null) throw StateError('Charge log service is unavailable.');
    return logs.confirmActualEndSoc(session, soc);
  }

  @override
  Future<void> recordStatusSample(
    SmartChargingSession session,
    SmartChargerStatus status,
  ) => _chargeLogs?.recordStatusSample(session, status) ?? Future.value();

  @override
  Future<void> saveActiveSession(SmartChargingSession session) =>
      _chargeLogs?.saveActiveSession(session) ?? Future.value();

  @override
  Future<void> flushPendingTelemetry(String sessionId) =>
      _chargeLogs?.flushPendingTelemetry(sessionId) ?? Future.value();
  @override
  Future<void> hideSession(String sessionId) =>
      _chargeLogs?.hideSession(sessionId) ??
      Future.error(StateError('Charge log service is unavailable.'));
  @override
  Future<void> privacyEraseSession(
    String sessionId,
    String confirmation,
  ) async {
    // Privacy erase is authoritative on the authenticated backend. Admin SDK
    // can remove terminal legacy documents and every nested collection without
    // exposing broad Firestore delete permissions to the mobile client.
    final remote = _previewService;
    if (remote != null) {
      try {
        await remote.privacyEraseSession(sessionId, confirmation);
        return;
      } on SmartChargerException catch (error) {
        final mayUseDirectFallback =
            error.retryable ||
            error.statusCode == 404 ||
            error.code == 'sessionNotFound';
        if (!mayUseDirectFallback) rethrow;
      } on Object {
        // Offline Direct mode may still use owner-scoped Firestore rules.
      }
    }
    final logs = _chargeLogs;
    if (logs == null) {
      throw StateError('Charge log service is unavailable.');
    }
    await logs.privacyEraseSession(sessionId, confirmation);
  }

  @override
  Future<SmartChargeStopResult> stop(
    String? id, {
    int? expectedVersion,
    UserStopReason userStopReason = UserStopReason.none,
  }) async {
    final remoteSessions = id == null
        ? const <SmartChargingSession>[]
        : await _chargeLogs?.getActiveSessions() ?? const [];
    SmartChargingSession? remoteActive;
    for (final item in remoteSessions) {
      if (item.sessionId == id) {
        remoteActive = item;
        break;
      }
    }
    if (remoteActive != null) {
      // A session restored on another device is controllable only when this
      // device has the same account-scoped profile and a live Cloud snapshot
      // confirms the exact Shelly identity/model. Metadata alone is never a
      // permission to send OFF to an arbitrary relay.
      final expectedDeviceId = remoteActive.deviceId;
      if (expectedDeviceId == null || expectedDeviceId.trim().isEmpty) {
        throw const SmartChargerException(
          'Phiên đồng bộ thiếu Device ID Shelly để xác minh an toàn.',
          code: 'deviceMismatch',
        );
      }
      final profile = await SmartChargerCredentialsService().readProfile(
        vehicleId: remoteActive.vehicleId,
      );
      if (profile == null) {
        throw const SmartChargerException(
          'Chưa khôi phục được cấu hình Shelly của tài khoản này.',
          code: 'notConfigured',
          retryable: true,
        );
      }
      final snapshot = await service.getCloudSnapshot(profile: profile);
      if (_normalizeDeviceId(snapshot.deviceId) !=
          _normalizeDeviceId(expectedDeviceId)) {
        throw const SmartChargerException(
          'Shelly hiện tại không khớp thiết bị của phiên đang sạc.',
          code: 'deviceMismatch',
        );
      }
    }
    final stopped = id == null
        ? await service.turnOffAndVerify()
        : await service.stopSession(id, expectedVersion: expectedVersion);
    final recovered =
        stopped ??
        remoteActive?.copyWith(
          state: ChargingSessionState.cancelled,
          stoppedAt: DateTime.now(),
          updatedAt: DateTime.now(),
          stopReason: ChargingStopReason.manual,
          userStopReason: userStopReason,
          relayVerified: true,
          version: remoteActive.version + 1,
        );
    if (stopped == null && recovered != null) {
      await _chargeLogs?.saveTerminalSession(recovered);
    }
    final withReason = recovered?.copyWith(userStopReason: userStopReason);
    return SmartChargeStopResult(
      // SmartChargerService only returns after an OFF readback. Preserve that
      // invariant in the public result instead of claiming success merely
      // because the command request completed.
      relayOffVerified: withReason == null || withReason.relayVerified,
      session: withReason,
      alreadyStopped: withReason == null,
      historySyncPending: withReason != null && _chargeLogs == null,
    );
  }

  @override
  Future<SmartChargingSession> rearm(Duration duration) =>
      service.rearmTimer(duration);
  @override
  Future<void> manualOff({String? vehicleId}) async {
    await service.turnOff();
  }

  @override
  Future<SmartChargingSession> manualOn(
    Duration duration,
    String idempotencyKey, {
    required String vehicleId,
    required double currentSoc,
    double? targetSoc,
    DateTime? stopAt,
  }) => service.manualOn(
    stopAt == null ? duration : stopAt.difference(DateTime.now()),
    idempotencyKey: idempotencyKey,
    vehicleId: vehicleId,
    currentSoc: currentSoc,
  );
}

class ServerSmartChargerRepository implements SmartChargerRepository {
  ServerSmartChargerRepository(
    this.service, {
    ShellyChargeLogService? chargeLogs,
    ChargingPredictionAdapter? predictor,
  }) : _chargeLogs = chargeLogs,
       _predictor = predictor ?? ChargingPredictionAdapter();
  final ServerSmartChargerService service;
  final ChargingPredictionAdapter _predictor;
  final ShellyChargeLogService? _chargeLogs;
  @override
  bool get calibrationIsServerOwned => true;
  @override
  SmartChargeTelemetryOwner get telemetryOwner =>
      SmartChargeTelemetryOwner.server;
  @override
  Future<SmartChargerBinding?> binding({String? vehicleId}) =>
      service.getBinding(vehicleId: vehicleId);
  @override
  Future<SmartChargerCapabilities> capabilities({String? vehicleId}) =>
      service.getCapabilities(vehicleId: vehicleId);
  @override
  Future<SmartChargerStatus> status({String? vehicleId}) =>
      service.getStatus(vehicleId: vehicleId);
  @override
  Future<SmartChargerLiveSnapshot> live({
    String? vehicleId,
    bool shared = false,
  }) async {
    final data = await service.getLive(vehicleId: vehicleId, shared: shared);
    final status = SmartChargerStatus.fromJson(
      Map<String, dynamic>.from(data['status'] as Map? ?? const {}),
    );
    final rawSession = data['session'];
    final rawCapabilities = data['capabilities'];
    final link = data['link'];
    return SmartChargerLiveSnapshot(
      linkLostSince: link is Map && link['state'] == 'lost'
          ? DateTime.tryParse(link['since']?.toString() ?? '') ?? DateTime.now()
          : null,
      status: status,
      session: rawSession is Map
          ? SmartChargingSession.fromJson(Map<String, dynamic>.from(rawSession))
          : null,
      capabilities: rawCapabilities is Map
          ? SmartChargerCapabilities.fromJson(
              Map<String, dynamic>.from(rawCapabilities),
            )
          : null,
    );
  }

  /// Task 126: the server prediction (physics + what this vehicle learned)
  /// arms a target charge that the server switches off. Without the server
  /// the local estimate is display-only and offers a timed charge instead.
  @override
  Future<SmartChargingPlanPreview> preview(SmartChargingPlanDraft draft) async {
    try {
      return await service.createPreview(draft);
    } on SmartChargerException catch (error) {
      if (error.code == 'capacityUnavailable' ||
          error.code == 'invalidSoc' ||
          error.code == 'unsafeDuration' ||
          error.code == 'vehicleForbidden') {
        rethrow;
      }
      return _predictor.predict(draft);
    }
  }

  @override
  Future<SmartChargingSession> start(
    SmartChargingPlanPreview preview,
    String key,
  ) => service.start(preview, key);
  @override
  Future<SmartChargingSession?> current({String? vehicleId}) =>
      service.current(vehicleId: vehicleId);
  @override
  Future<SmartChargeHistoryPage> getHistoryPage({
    int limit = 20,
    String? cursor,
    ChargingStrategy? strategy,
    String? vehicleId,
  }) async {
    final chargeLogs = _chargeLogs;
    if (chargeLogs != null) {
      try {
        // ChargeLogs is the shared canonical history for Direct and Easy.
        // It also preserves restored partial sessions that predate the API.
        return await chargeLogs.getHistoryPage(
          limit: limit,
          cursor: cursor,
          strategy: strategy,
          vehicleId: vehicleId,
        );
      } on Object {
        // A temporary Firestore issue must not remove server-owned history.
      }
    }
    return service.historyPage(
      limit: limit,
      cursor: cursor,
      strategy: strategy,
      vehicleId: vehicleId,
    );
  }

  @override
  Future<List<SmartChargeTelemetryPoint>> getTelemetry(
    String sessionId, {
    String? after,
    int limit = 120,
  }) => service.telemetry(sessionId, after: after, limit: limit);

  @override
  Future<SmartChargingSession> updateTarget(
    SmartChargingSession session,
    double targetSoc,
  ) => service.updateTarget(session.sessionId, targetSoc);

  @override
  Future<SmartChargingSession> updateStopAt(
    SmartChargingSession session,
    DateTime stopAt,
  ) => service.updateStopAt(session.sessionId, stopAt);

  @override
  Future<SmartChargeEnergySummary> confirmActualEndSoc(
    SmartChargingSession session,
    double soc, {
    double? odoKm,
    bool riddenSinceCharge = false,
  }) async {
    final updated = await service.confirmActualSoc(
      session.sessionId,
      soc,
      odoKm: odoKm,
      riddenSinceCharge: riddenSinceCharge,
    );
    final points = await service.telemetry(session.sessionId);
    return SmartChargeEnergySummary.calculate(
      session: updated,
      points: points,
      confirmedEndSoc: soc,
    );
  }

  /// Server mode owns telemetry: every `/live` read already ingests the
  /// Shelly meter server-side. Posting each poll again doubled the requests
  /// and cleared the shared `/live` cache (Task 122).
  @override
  Future<void> recordStatusSample(
    SmartChargingSession session,
    SmartChargerStatus status,
  ) => Future.value();

  /// The API owns the session row and the ChargeLog in server mode; a phone
  /// copy bumped `revision` on the same document (Task 125).
  @override
  Future<void> saveActiveSession(SmartChargingSession session) =>
      Future.value();

  @override
  Future<void> flushPendingTelemetry(String sessionId) => Future.value();
  @override
  Future<void> hideSession(String sessionId) => service.hideSession(sessionId);
  @override
  Future<void> privacyEraseSession(String sessionId, String confirmation) =>
      service.privacyEraseSession(sessionId, confirmation);
  @override
  Future<SmartChargeStopResult> stop(
    String? id, {
    int? expectedVersion,
    UserStopReason userStopReason = UserStopReason.none,
  }) async {
    final stopped = id == null
        ? await service.off()
        : await service.stop(
            id,
            expectedVersion: expectedVersion ?? 1,
            userStopReason: userStopReason.wireValue,
          );
    return SmartChargeStopResult(
      // The server must persist relay verification on the terminal session;
      // an already-stopped (null) response is safe by definition.
      relayOffVerified: stopped == null || stopped.relayVerified,
      session: stopped,
      alreadyStopped: stopped == null,
      offPendingReadback:
          stopped != null &&
          stopped.state == ChargingSessionState.stopping &&
          stopped.lastError == offPendingReadbackCode,
    );
  }

  @override
  Future<SmartChargingSession> rearm(Duration duration) =>
      throw const SmartChargerException(
        'Server tự hiệu chỉnh timer.',
        code: 'serverOwned',
      );
  @override
  Future<void> manualOff({String? vehicleId}) async {
    await service.off(vehicleId: vehicleId);
  }

  @override
  Future<SmartChargingSession> manualOn(
    Duration duration,
    String idempotencyKey, {
    required String vehicleId,
    required double currentSoc,
    double? targetSoc,
    DateTime? stopAt,
  }) => service.manualOn(
    duration,
    idempotencyKey: idempotencyKey,
    vehicleId: vehicleId,
    currentSoc: currentSoc,
    targetSoc: targetSoc,
    stopAt: stopAt,
  );
}

class SmartChargerRepositoryFactory {
  static const _modeKey = 'smart_charger.connection_mode.v1';
  static String? _scopedModeKey() {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      return uid == null ? null : '$_modeKey.$uid';
    } on Object {
      return _modeKey;
    }
  }

  static Future<SmartChargerConnectionMode> currentMode() async {
    final prefs = await SharedPreferences.getInstance();
    final key = _scopedModeKey();
    if (key == null) return SmartChargerConnectionMode.serverCloud;
    final raw = prefs.getString(key);
    if (raw == 'advanced_direct') {
      final profile = await SmartChargerCredentialsService().readProfile();
      if (_scopedModeKey() != key) {
        return SmartChargerConnectionMode.serverCloud;
      }
      // Cloud credentials retained from older builds do not authorize a
      // mobile Cloud transport to bypass the backend's physical-device lock.
      return profile?.hasLan == true
          ? SmartChargerConnectionMode.advancedDirect
          : SmartChargerConnectionMode.serverCloud;
    }
    final credentials = SmartChargerCredentialsService();
    final profile = raw == null ? await credentials.readProfile() : null;
    if (raw == null &&
        profile?.hasLan == true &&
        (await credentials.readVerification()).readyForControl &&
        _scopedModeKey() == key) {
      await prefs.setString(key, 'advanced_direct');
      return SmartChargerConnectionMode.advancedDirect;
    }
    return SmartChargerConnectionMode.serverCloud;
  }

  static Future<void> setMode(SmartChargerConnectionMode mode) async {
    final key = _scopedModeKey();
    if (key == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (_scopedModeKey() != key) return;
    await prefs.setString(
      key,
      mode == SmartChargerConnectionMode.serverCloud
          ? 'server_cloud'
          : 'advanced_direct',
    );
  }

  /// One HTTP client for server mode: every create() used to open a new
  /// client that nothing closed (Task 125).
  static ServerSmartChargerService? _sharedServer;

  static Future<SmartChargerRepository> create() async {
    final mode = await currentMode();
    if (mode == SmartChargerConnectionMode.serverCloud) {
      final chargeLogs = ShellyChargeLogService();
      // Server mode writes logs server-side; old Direct-mode leftovers are
      // flushed in the background instead of delaying the Charge tab.
      unawaited(chargeLogs.flushAllPending().catchError((_) => false));
      return ServerSmartChargerRepository(
        _sharedServer ??= ServerSmartChargerService(),
        chargeLogs: chargeLogs,
      );
    }
    final chargeLogs = ShellyChargeLogService();
    // Retry durable telemetry/terminal buffers whenever Direct Smart Charge
    // is opened. A previous Firestore rules/index outage must not strand a
    // valid charging session permanently on the device.
    await chargeLogs.flushAllPending();
    return DirectSmartChargerRepository(
      SmartChargerService(),
      ChargingPredictionAdapter(allowPhysicsFallback: true),
      chargeLogs: chargeLogs,
    );
  }
}
