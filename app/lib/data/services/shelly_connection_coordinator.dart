import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/services/app_connection.dart';
import '../models/shelly_connection.dart';
import '../models/shelly_connection_state.dart';
import '../models/smart_charger_binding.dart';
import '../models/smart_charger_capabilities.dart';
import '../models/smart_charger_status.dart';
import '../repositories/smart_charger_repository.dart';
import 'server_smart_charger_service.dart';
import 'shelly_capability_checker.dart';
import 'shelly_cloud_auth_service.dart';
import 'shelly_discovery_service.dart';
import 'smart_charger_credentials_service.dart';
import 'smart_charger_service.dart';

class ShellyConnectionSnapshot {
  const ShellyConnectionSnapshot({
    required this.state,
    this.devices = const [],
    this.errorMessage,
    this.status,
    this.deviceName,
    this.isPermissionDenied = false,
    this.isWifiUnavailable = false,
    this.isLinked = false,
    this.codeRefreshRequired = false,
    this.serverBinding,
    this.capabilities,
    this.controlUncertain = false,
    this.syncDelayed = false,
    this.fromCache = false,
    this.updatedAt,
  });

  final ShellyConnectionFlowState state;
  final List<DiscoveredShellyDevice> devices;
  final String? errorMessage;
  final SmartChargerStatus? status;
  final String? deviceName;
  final bool isPermissionDenied;
  final bool isWifiUnavailable;
  final bool isLinked;
  final bool codeRefreshRequired;
  final SmartChargerBinding? serverBinding;
  final SmartChargerCapabilities? capabilities;
  final bool controlUncertain;

  /// Server reads are failing but the last good readback is recent (grace);
  /// the UI keeps showing it while control stays blocked (Task108).
  final bool syncDelayed;

  /// Restored from the on-device cache at launch; display only until fresh.
  final bool fromCache;

  /// When [status] was last read from the server.
  final DateTime? updatedAt;

  // Historical evidence and a live connection are not authorization to turn ON.
  bool get readyForControl =>
      state == ShellyConnectionFlowState.connected &&
      !controlUncertain &&
      !syncDelayed &&
      !fromCache &&
      status?.relay == false &&
      capabilities?.readyForControl == true &&
      capabilities?.canManualOn == true;
  String? get controlBlockedMessage => controlUncertain
      ? 'Chưa xác minh được trạng thái ổ cắm. Hãy đọc lại hoặc dừng sạc; không bật lại.'
      : syncDelayed
      ? 'Đang đồng bộ lại với máy chủ. Chờ trạng thái mới trước khi bật sạc.'
      : fromCache && state == ShellyConnectionFlowState.connected
      ? 'Đang cập nhật trạng thái mới nhất của Shelly…'
      : state == ShellyConnectionFlowState.serverConnectionRequired
      ? 'Liên kết cũ chưa cho phép điều khiển qua máy chủ. Hãy nhập mã kết nối do quản trị viên cấp.'
      : status?.relay == true
      ? 'Shelly đang bật. Hãy dừng và xác minh đã tắt trước khi bật phiên mới.'
      : capabilities?.controlBlockedMessage;

  /// Whether the fix for a locked Start button lives in Shelly setup
  /// (admin code, safety test) rather than on the charging screen.
  bool get lockFixedInSetup =>
      state == ShellyConnectionFlowState.serverConnectionRequired ||
      state == ShellyConnectionFlowState.verificationRequired ||
      (!isLinked && serverBinding == null);

  /// BatteryBot answer for "Vì sao nút sạc bị khóa?" built from the same
  /// shared state as the charging screen. A readback OFF is never treated as
  /// permission to turn ON (UX107-02).
  String get chatLockExplanation {
    if (readyForControl) {
      return 'Nút sạc đang mở: Shelly đã kết nối qua máy chủ, đang tắt và đủ điều kiện an toàn. Bạn vẫn phải xác nhận trước khi bật.';
    }
    final reason = controlBlockedMessage;
    if (reason != null && reason.isNotEmpty) {
      return 'Nút sạc bị khóa vì: $reason';
    }
    if (!isLinked && serverBinding == null) {
      return 'Xe này chưa liên kết ổ Shelly. Hãy nhập mã kết nối 6 ký tự do quản trị viên cấp trong thiết lập ổ Shelly.';
    }
    return switch (state) {
      ShellyConnectionFlowState.offline =>
        'Nút sạc bị khóa vì Shelly đang mất kết nối. Kiểm tra nguồn điện và Wi-Fi của ổ cắm.',
      ShellyConnectionFlowState.verificationRequired =>
        'Nút sạc bị khóa vì Shelly cần kiểm tra an toàn không tải. Mở thiết lập ổ Shelly và làm theo hướng dẫn.',
      ShellyConnectionFlowState.verifying =>
        'Đang kiểm tra kết nối ổ Shelly. Mở Sạc pin để làm mới trạng thái.',
      _ =>
        'Chưa đọc được trạng thái Shelly từ máy chủ. Mở Sạc pin để làm mới; mình không tự bật ổ cắm.',
    };
  }

  /// One-line realtime readout shared by Settings, Sạc pin and BatteryBot:
  /// relay · W · V · A · last server read time. Null when nothing was read.
  String? get metricsLine {
    final value = status;
    if (value == null || !isLinked) return null;
    final at = updatedAt?.toLocal();
    final time = at == null
        ? ''
        : ' · ${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    return '${value.relay ? 'Đang bật' : 'Đang tắt'} · '
        '${value.powerW.toStringAsFixed(0)} W · '
        '${value.voltageV.toStringAsFixed(0)} V · '
        '${value.currentA.toStringAsFixed(2)} A$time';
  }

  /// [metricsLine] without the numbers, for a screen that already shows
  /// them: relay and when the server read it.
  String? get readLine {
    final value = status;
    if (value == null || !isLinked) return null;
    final at = updatedAt?.toLocal();
    final relay = value.relay ? 'Ổ đang bật' : 'Ổ đang tắt';
    if (at == null) return relay;
    final hh = at.hour.toString().padLeft(2, '0');
    final mm = at.minute.toString().padLeft(2, '0');
    return '$relay · đọc lúc $hh:$mm';
  }

  String get connectionLabel => controlUncertain
      ? 'Đã liên kết · Chưa xác minh trạng thái'
      : switch (state) {
          ShellyConnectionFlowState.connected =>
            syncDelayed
                ? 'Đã kết nối · Đang đồng bộ lại'
                : 'Đã kết nối ổ Shelly',
          ShellyConnectionFlowState.offline =>
            isLinked ? 'Đã liên kết · Tạm mất kết nối' : 'Tạm mất kết nối',
          ShellyConnectionFlowState.verifying =>
            isLinked
                ? 'Đã liên kết · Đang kiểm tra kết nối'
                : 'Đang kiểm tra kết nối',
          ShellyConnectionFlowState.verificationRequired =>
            'Cần kiểm tra an toàn',
          ShellyConnectionFlowState.serverConnectionRequired =>
            'Đã liên kết · Cần kết nối qua máy chủ',
          _ => isLinked ? 'Đã liên kết ổ Shelly' : 'Chưa kết nối ổ Shelly',
        };

  factory ShellyConnectionSnapshot.fromServerBinding(
    SmartChargerBinding binding, {
    SmartChargerStatus? status,
    SmartChargerCapabilities? capabilities,
    String? errorMessage,
    bool syncDelayed = false,
    bool fromCache = false,
    DateTime? updatedAt,
  }) {
    final evidence =
        binding.model.toUpperCase() == 'S3PL-00112EU' &&
        binding.powerMeterVerified &&
        binding.safeBootVerified &&
        binding.noLoadTestVerified;
    return ShellyConnectionSnapshot(
      state: binding.mode != SmartChargerConnectionMode.serverCloud
          ? ShellyConnectionFlowState.serverConnectionRequired
          : status == null
          ? ShellyConnectionFlowState.verifying
          : !status.online
          ? ShellyConnectionFlowState.offline
          : !sameShellyDevice(status.deviceId, binding.deviceId)
          ? ShellyConnectionFlowState.verificationRequired
          : evidence
          ? ShellyConnectionFlowState.connected
          : ShellyConnectionFlowState.verificationRequired,
      isLinked: true,
      codeRefreshRequired:
          status?.codeRefreshRequired ?? binding.codeRefreshRequired,
      serverBinding: binding,
      capabilities: capabilities,
      controlUncertain: capabilities?.controlBlockedCode == 'relayUnverified',
      errorMessage:
          errorMessage ??
          (status != null &&
                  status.online &&
                  !sameShellyDevice(status.deviceId, binding.deviceId)
              ? 'Chưa xác minh được đúng Shelly đã liên kết.'
              : !evidence
              ? 'Shelly cần được kiểm tra an toàn trước khi điều khiển.'
              : null),
      devices: [
        DiscoveredShellyDevice(
          id: binding.deviceId,
          address: 'Shelly Cloud',
          model: binding.model,
          name: binding.displayName,
          generation: 3,
        ),
      ],
      deviceName: binding.displayName,
      status: status,
      syncDelayed: syncDelayed,
      fromCache: fromCache,
      updatedAt: updatedAt,
    );
  }
}

bool sameShellyDevice(String? a, String? b) {
  String normalize(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toLowerCase();
  return a != null &&
      b != null &&
      normalize(a).isNotEmpty &&
      normalize(a) == normalize(b);
}

/// Shared, LAN-first Normal Mode coordinator. It never accepts Cloud secrets
/// and never actuates the relay until the user explicitly confirms the safety
/// test. Direct control is enabled only after the complete evidence chain.
class ShellyConnectionCoordinator {
  ShellyConnectionCoordinator({
    ShellyDiscoveryService? discovery,
    SmartChargerCredentialsService? credentials,
    SmartChargerService? charger,
    ServerSmartChargerService? serverCharger,
    ShellyCloudAuthService? cloudAuth,
  }) : _discovery = discovery ?? const ShellyDiscoveryService(),
       _credentials = credentials ?? SmartChargerCredentialsService(),
       _charger = charger ?? SmartChargerService(),
       _serverCharger = serverCharger,
       _cloudAuth = cloudAuth;

  static final shared = ShellyConnectionCoordinator();

  final ShellyDiscoveryService _discovery;
  final SmartChargerCredentialsService _credentials;
  final SmartChargerService _charger;
  ServerSmartChargerService? _serverCharger;
  ShellyCloudAuthService? _cloudAuth;

  ServerSmartChargerService get serverCharger =>
      _serverCharger ??= ServerSmartChargerService();
  ShellyCloudAuthService get cloudAuth =>
      _cloudAuth ??= ShellyCloudAuthService();
  final _states = StreamController<ShellyConnectionSnapshot>.broadcast();
  ShellyConnectionSnapshot _current = const ShellyConnectionSnapshot(
    state: ShellyConnectionFlowState.disconnected,
  );
  ShellyConnectionProfile? _pendingProfile;
  DiscoveredShellyDevice? _pendingDevice;
  bool _pendingServerCloud = false;
  bool _busy = false;
  String? _accountUid;
  int _accountGeneration = 0;
  Future<ShellyConnectionSnapshot>? _restoreInFlight;
  String? _vehicleId;
  DateTime? _lastServerOkAt;
  DateTime? _lastRestoreOkAt;

  /// Keep the last good readback this long while server reads fail.
  static const serverGrace = Duration(minutes: 3);

  /// Repeated restore() calls (resume, Settings, More) within this window
  /// reuse the current snapshot instead of re-reading the server.
  static const restoreTtl = Duration(seconds: 60);

  void _recordServerOk(
    SmartChargerStatus status,
    SmartChargerCapabilities? capabilities,
  ) {
    final now = DateTime.now();
    _lastServerOkAt = now;
    // QA 171 A3: a plug readback that came through the server is server
    // contact: the offline banner's time can never be older than "đọc lúc".
    AppConnection.instance.sawServer();
    final vehicleId = _vehicleId;
    if (vehicleId != null && vehicleId.isNotEmpty && status.online) {
      unawaited(
        _credentials.cacheServerSnapshot(
          vehicleId: vehicleId,
          status: status,
          capabilities: capabilities,
          updatedAt: now,
        ),
      );
    }
  }

  bool get _withinServerGrace {
    final last = _lastServerOkAt;
    return last != null && DateTime.now().difference(last) <= serverGrace;
  }

  /// Opening the app after a long pause, the first server read can fail
  /// (token refresh, network wake-up) before any read succeeded. That is
  /// "checking", not "lost connection" (Task 123 OnePlus run: ~35 s of a
  /// misleading "Tạm mất kết nối"). Control stays locked either way.
  final DateTime _createdAt = DateTime.now();
  static const startupGrace = Duration(seconds: 30);

  bool get _inStartupGrace =>
      _lastServerOkAt == null &&
      DateTime.now().difference(_createdAt) <= startupGrace;

  ShellyConnectionSnapshot _startupChecking(
    SmartChargerBinding binding, {
    List<DiscoveredShellyDevice>? devices,
  }) => ShellyConnectionSnapshot(
    state: ShellyConnectionFlowState.verifying,
    isLinked: true,
    deviceName: binding.displayName,
    devices: devices ?? _current.devices,
    codeRefreshRequired: binding.codeRefreshRequired,
    serverBinding: binding,
    controlUncertain: _current.controlUncertain,
  );

  /// Clears UI context, not persisted bindings or hardware state.
  void activateAccount(String? uid) {
    if (_accountUid == uid) return;
    _accountUid = uid;
    _accountGeneration++;
    _vehicleId = null;
    _restoreInFlight = null;
    _busy = false;
    _lastServerOkAt = null;
    _lastRestoreOkAt = null;
    _pendingProfile = null;
    _pendingDevice = null;
    _pendingServerCloud = false;
    _emit(
      const ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.disconnected,
      ),
    );
  }

  ShellyConnectionSnapshot get current => _current;
  String? get accountUid => _accountUid;
  int get accountGeneration => _accountGeneration;
  Stream<ShellyConnectionSnapshot> get states => _states.stream;

  void _emit(ShellyConnectionSnapshot value) {
    _current = value;
    if (!_states.isClosed) _states.add(value);
  }

  Future<ShellyConnectionSnapshot> restore({
    String? vehicleId,
    bool force = false,
  }) {
    if (vehicleId != null && vehicleId != _vehicleId) {
      // Invalidate in-flight reads for the previous vehicle, never actuate.
      if (_busy) return Future.value(_current);
      final switchingVehicle = _vehicleId != null;
      _vehicleId = vehicleId;
      _accountGeneration++;
      _restoreInFlight = null;
      _lastRestoreOkAt = null;
      // A cold start (no vehicle yet) keeps the linked view instead of
      // flashing an unlinked "verifying" state; a real vehicle switch clears.
      if (switchingVehicle) {
        _lastServerOkAt = null;
        _emit(
          const ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.verifying,
          ),
        );
      }
    } else if (!force && _restoreInFlight == null) {
      final last = _lastRestoreOkAt;
      if (last != null &&
          _current.isLinked &&
          DateTime.now().difference(last) <= restoreTtl) {
        return Future.value(_current);
      }
    }
    if (_restoreInFlight != null) return _restoreInFlight!;
    late final Future<ShellyConnectionSnapshot> task;
    task = _restore().whenComplete(() {
      if (identical(_restoreInFlight, task)) _restoreInFlight = null;
    });
    _restoreInFlight = task;
    return task;
  }

  void updateCodeNotice(
    SmartChargerStatus status, {
    String? uid,
    String? vehicleId,
    SmartChargerCapabilities? capabilities,
  }) {
    if ((uid != null && uid != _accountUid) ||
        (vehicleId != null && vehicleId != _vehicleId)) {
      return;
    }
    if (!_current.isLinked ||
        _current.devices.length != 1 ||
        status.deviceId == null ||
        !_sameDevice(status.deviceId!, _current.devices.single.id)) {
      return;
    }
    final old = _current;
    if (old.serverBinding != null) {
      // Relay ON alone cannot resolve an ambiguous command/session.
      if (old.controlUncertain && (status.relay || !status.online)) return;
      final merged = old.controlUncertain
          ? capabilities
          : capabilities ?? old.capabilities;
      _recordServerOk(status, merged);
      _emit(
        ShellyConnectionSnapshot.fromServerBinding(
          old.serverBinding!,
          status: status,
          capabilities: merged,
          updatedAt: DateTime.now(),
        ),
      );
      return;
    }
    _emit(
      ShellyConnectionSnapshot(
        state: !status.online
            ? ShellyConnectionFlowState.offline
            : old.state == ShellyConnectionFlowState.offline
            ? ShellyConnectionFlowState.verifying
            : old.state,
        devices: old.devices,
        errorMessage: old.errorMessage,
        status: status,
        deviceName: old.deviceName,
        isLinked: old.isLinked,
        isPermissionDenied: old.isPermissionDenied,
        isWifiUnavailable: old.isWifiUnavailable,
        codeRefreshRequired:
            status.codeRefreshRequired ?? old.codeRefreshRequired,
      ),
    );
  }

  /// Remove pre-command readback until a fresh response resolves the operation.
  /// This updates presentation only and never issues a hardware command.
  void markControlUnknown({
    required String uid,
    required String vehicleId,
    required String deviceId,
  }) {
    final old = _current;
    if (uid != _accountUid ||
        vehicleId != _vehicleId ||
        !old.isLinked ||
        !sameShellyDevice(old.serverBinding?.deviceId, deviceId)) {
      return;
    }
    _emit(
      ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.verifying,
        isLinked: true,
        devices: old.devices,
        deviceName: old.deviceName,
        codeRefreshRequired: old.codeRefreshRequired,
        serverBinding: old.serverBinding,
        capabilities: old.capabilities,
        controlUncertain: true,
      ),
    );
  }

  /// A failed read does not revoke enrollment or erase historical safety proof.
  /// It must also not leave stale capabilities advertising control readiness.
  void markServerUnavailable({required String uid, required String vehicleId}) {
    final old = _current;
    if (uid != _accountUid ||
        vehicleId != _vehicleId ||
        !old.isLinked ||
        old.serverBinding == null) {
      return;
    }
    // One failed read (429, timeout, network) must not flip a working charger
    // to offline: keep the last good readback during the grace window.
    if (old.status != null && _withinServerGrace) {
      _emit(
        ShellyConnectionSnapshot.fromServerBinding(
          old.serverBinding!,
          status: old.status,
          syncDelayed: true,
          updatedAt: old.updatedAt,
        ),
      );
      return;
    }
    if (_inStartupGrace) {
      _emit(_startupChecking(old.serverBinding!, devices: old.devices));
      return;
    }
    _emit(
      ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.offline,
        isLinked: true,
        devices: old.devices,
        deviceName: old.deviceName,
        codeRefreshRequired: old.codeRefreshRequired,
        serverBinding: old.serverBinding,
        controlUncertain: old.controlUncertain,
        errorMessage: 'Tạm mất kết nối máy chủ. Hãy thử lại.',
      ),
    );
  }

  /// A relay command from any surface (Charge tab, BatteryBot) was verified
  /// by the server: resolve a pending command and refresh every listener
  /// (header, Settings, BatteryBot, pill) at once instead of waiting for the
  /// next idle poll (Task 122). Presentation only; never authorizes ON.
  void publishVerifiedReadback(
    SmartChargerStatus status, {
    required String? uid,
    required String vehicleId,
    SmartChargerCapabilities? capabilities,
  }) {
    final binding = _current.serverBinding;
    if (uid == null || binding == null) {
      updateCodeNotice(
        status,
        uid: uid,
        vehicleId: vehicleId,
        capabilities: capabilities,
      );
      return;
    }
    if (!sameShellyDevice(status.deviceId, binding.deviceId)) return;
    updateServerSnapshot(
      uid: uid,
      vehicleId: vehicleId,
      binding: binding,
      status: status,
      capabilities: capabilities,
      controlResolved: true,
    );
  }

  /// Publish read-only evidence from chat/control to the same account snapshot.
  /// Never accepts a different account or silently changes an existing vehicle.
  void updateServerSnapshot({
    required String uid,
    required String vehicleId,
    required SmartChargerBinding binding,
    required SmartChargerStatus status,
    SmartChargerCapabilities? capabilities,
    bool controlResolved = false,
  }) {
    if (uid != _accountUid || (_vehicleId != null && _vehicleId != vehicleId)) {
      return;
    }
    _vehicleId = vehicleId;
    if (_current.controlUncertain &&
        !controlResolved &&
        (!status.online ||
            status.relay ||
            !sameShellyDevice(status.deviceId, binding.deviceId))) {
      return;
    }
    final merged =
        capabilities ??
        (sameShellyDevice(_current.serverBinding?.deviceId, binding.deviceId)
            ? _current.capabilities
            : null);
    _recordServerOk(status, merged);
    _emit(
      ShellyConnectionSnapshot.fromServerBinding(
        binding,
        status: status,
        capabilities: merged,
        updatedAt: DateTime.now(),
      ),
    );
  }

  Future<ShellyConnectionSnapshot> _restore() async {
    if (_busy) return _current;
    final generation = _accountGeneration;
    final mode = await SmartChargerRepositoryFactory.currentMode();
    if (generation != _accountGeneration) return _current;
    if (mode == SmartChargerConnectionMode.serverCloud) {
      return await _restoreServerCloudBinding() ?? _current;
    }
    final profile = await _credentials.readProfile();
    if (generation != _accountGeneration) return _current;
    if (profile == null) {
      final serverState = await _restoreServerCloudBinding();
      if (serverState != null) return serverState;
      _emit(
        const ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.disconnected,
        ),
      );
      return _current;
    }
    final verification = await _credentials.readVerification();
    if (generation != _accountGeneration) return _current;
    final alreadyVerified =
        verification.readyForControl &&
        verification.verifiedDeviceId == profile.deviceId &&
        verification.verifiedModel == profile.model &&
        (verification.verificationFingerprint?.isNotEmpty ?? false);
    _emit(
      ShellyConnectionSnapshot(
        state: alreadyVerified
            ? ShellyConnectionFlowState.verifying
            : ShellyConnectionFlowState.connecting,
        deviceName: profile.deviceName,
        isLinked: true,
      ),
    );
    _busy = true;
    try {
      final refreshed = await _refreshProfile(profile, generation: generation);
      if (generation != _accountGeneration) return _current;
      final test = await _charger.testConnection(profile: refreshed);
      if (generation != _accountGeneration) return _current;
      final liveFingerprint = SmartChargerCredentialsService.fingerprintFor(
        refreshed,
        initialState: test.initialState,
        autoOn: test.autoOn,
      );
      final identityReady =
          test.deviceVerified &&
          test.model?.toUpperCase() == 'S3PL-00112EU' &&
          refreshed.model.toUpperCase() == 'S3PL-00112EU';
      final safeBootReady =
          test.safeBootVerified &&
          test.initialState?.toLowerCase() == 'off' &&
          test.autoOn == false;
      final ready =
          alreadyVerified &&
          identityReady &&
          safeBootReady &&
          test.powerMeterAvailable &&
          verification.verificationFingerprint == liveFingerprint;
      final liveStatus = test.lanStatus ?? test.cloudStatus;
      if (liveStatus == null || !liveStatus.online) {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.offline,
            deviceName: refreshed.deviceName,
            isLinked: true,
            status: liveStatus,
          ),
        );
      } else if (!test.powerMeterAvailable) {
        _pendingProfile = refreshed;
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.incompatible,
            errorMessage: 'Thiết bị không trả đủ dữ liệu đo điện năng.',
            deviceName: refreshed.deviceName,
            isLinked: true,
          ),
        );
      } else if (!ready) {
        await _credentials.saveVerification(
          SmartChargerVerificationState.unverified,
        );
        _pendingProfile = refreshed;
        _pendingDevice = DiscoveredShellyDevice(
          id: refreshed.deviceId,
          address: refreshed.lanAddress ?? 'Shelly Cloud',
          model: test.model ?? refreshed.model,
          name: refreshed.deviceName,
          generation: 3,
        );
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.verificationRequired,
            status: test.lanStatus ?? test.cloudStatus,
            deviceName: refreshed.deviceName,
            isLinked: true,
          ),
        );
      } else {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.connected,
            status: test.lanStatus ?? test.cloudStatus,
            deviceName: refreshed.deviceName,
            isLinked: true,
          ),
        );
      }
    } on Object {
      if (generation != _accountGeneration) return _current;
      debugPrint('[ShellyCoordinator] live probe unavailable');
      if (!alreadyVerified) {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.offline,
            errorMessage:
                'Shelly đang ngoại tuyến. Hãy kiểm tra nguồn điện và Wi-Fi.',
            deviceName: profile.deviceName,
            isLinked: true,
          ),
        );
      } else {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.offline,
            errorMessage:
                'Shelly đang ngoại tuyến. Kiểm tra nguồn điện và kết nối mạng rồi thử lại.',
            deviceName: profile.deviceName,
            isLinked: true,
          ),
        );
      }
    } finally {
      if (generation == _accountGeneration) _busy = false;
    }
    return _current;
  }

  Future<ShellyConnectionSnapshot?> _restoreServerCloudBinding() async {
    final generation = _accountGeneration;
    SmartChargerBinding? restoredBinding = await _credentials
        .readCachedServerBinding(vehicleId: _vehicleId);
    if (generation != _accountGeneration) return _current;
    if (restoredBinding != null) {
      // Show the last good readback immediately (display-only) so a relaunch
      // does not fall back to "verifying"/"offline" before the network answers.
      final sameLinked =
          _current.isLinked &&
          sameShellyDevice(
            _current.serverBinding?.deviceId,
            restoredBinding.deviceId,
          ) &&
          _current.status != null;
      if (sameLinked) {
        _emit(
          ShellyConnectionSnapshot.fromServerBinding(
            restoredBinding,
            status: _current.status,
            capabilities: _current.capabilities,
            fromCache: _current.fromCache,
            syncDelayed: _current.syncDelayed,
            updatedAt: _current.updatedAt,
          ),
        );
      } else {
        final vehicleId = _vehicleId;
        final cached = vehicleId == null
            ? null
            : await _credentials.readCachedServerSnapshot(vehicleId: vehicleId);
        if (generation != _accountGeneration) return _current;
        _emit(
          ShellyConnectionSnapshot.fromServerBinding(
            restoredBinding,
            status: cached?.status,
            capabilities: cached?.capabilities,
            fromCache: cached != null,
            updatedAt: cached?.updatedAt,
          ),
        );
      }
    }
    try {
      final binding = await serverCharger.getBinding(vehicleId: _vehicleId);
      if (generation != _accountGeneration) return _current;
      if (binding == null) {
        await _credentials.cacheServerBinding(null, vehicleId: _vehicleId);
        if (generation != _accountGeneration) return _current;
        _emit(
          const ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.disconnected,
          ),
        );
        return null;
      }
      restoredBinding = binding;
      await _credentials.cacheServerBinding(binding, vehicleId: _vehicleId);
      if (generation != _accountGeneration) return _current;
      final keep = sameShellyDevice(
        _current.serverBinding?.deviceId,
        binding.deviceId,
      );
      _emit(
        ShellyConnectionSnapshot.fromServerBinding(
          binding,
          status: keep ? _current.status : null,
          capabilities: keep ? _current.capabilities : null,
          fromCache: keep && _current.status != null,
          updatedAt: keep ? _current.updatedAt : null,
        ),
      );
      if (binding.mode != SmartChargerConnectionMode.serverCloud) {
        // Retain authorized legacy metadata without silently changing transport
        // or treating historical evidence as server control permission.
        _pendingProfile = null;
        _pendingDevice = null;
        _pendingServerCloud = false;
        return _current;
      }
      // One shared /live read gives status and capabilities together.
      final live = await serverCharger.getLive(
        vehicleId: _vehicleId,
        shared: true,
      );
      if (generation != _accountGeneration) return _current;
      final status = SmartChargerStatus.fromJson(
        Map<String, dynamic>.from(live['status'] as Map? ?? const {}),
      );
      final device = DiscoveredShellyDevice(
        id: binding.deviceId,
        address: 'Shelly Cloud',
        model: binding.model,
        name: binding.displayName,
        generation: 3,
      );
      SmartChargerCapabilities capabilities;
      final rawCapabilities = live['capabilities'];
      if (rawCapabilities is Map) {
        capabilities = SmartChargerCapabilities.fromJson(
          Map<String, dynamic>.from(rawCapabilities),
        );
      } else {
        try {
          capabilities = await serverCharger.getCapabilities(
            vehicleId: _vehicleId,
          );
        } on SmartChargerException {
          capabilities = SmartChargerCapabilities.unavailable;
        }
      }
      if (generation != _accountGeneration) return _current;
      _recordServerOk(status, capabilities);
      _lastRestoreOkAt = DateTime.now();
      final restored = ShellyConnectionSnapshot.fromServerBinding(
        binding,
        status: status,
        capabilities: capabilities,
        updatedAt: DateTime.now(),
      );
      if (!binding.noLoadTestVerified ||
          !binding.safeBootVerified ||
          !binding.powerMeterVerified) {
        _pendingProfile = ShellyConnectionProfile(
          deviceId: binding.deviceId,
          model: binding.model,
          deviceName: binding.displayName,
        );
        _pendingDevice = device;
        _pendingServerCloud = true;
      } else {
        _pendingProfile = null;
        _pendingDevice = null;
        _pendingServerCloud = false;
      }
      _emit(restored);
      return _current;
    } on SmartChargerException catch (error) {
      if (generation != _accountGeneration) return _current;
      if (_keepLastGoodOnFailure(restoredBinding)) return _current;
      if (restoredBinding != null && _inStartupGrace) {
        _emit(_startupChecking(restoredBinding));
        return _current;
      }
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.offline,
          deviceName: restoredBinding?.displayName,
          devices: _current.devices,
          codeRefreshRequired: restoredBinding?.codeRefreshRequired ?? false,
          isLinked: restoredBinding != null,
          serverBinding: restoredBinding,
          status: _current.status,
          updatedAt: _current.updatedAt,
          errorMessage: error.message,
        ),
      );
      return _current;
    } on Object {
      if (generation != _accountGeneration) return _current;
      if (_keepLastGoodOnFailure(restoredBinding)) return _current;
      if (restoredBinding != null && _inStartupGrace) {
        _emit(_startupChecking(restoredBinding));
        return _current;
      }
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.offline,
          deviceName: restoredBinding?.displayName,
          devices: _current.devices,
          codeRefreshRequired: restoredBinding?.codeRefreshRequired ?? false,
          isLinked: restoredBinding != null,
          serverBinding: restoredBinding,
          errorMessage:
              'Không thể xác minh Shelly với máy chủ lúc này. Hãy thử lại khi có mạng.',
        ),
      );
      return _current;
    }
  }

  /// During the grace window (or with a fresh on-device copy) a failed read
  /// keeps the last good view with control blocked instead of "offline".
  bool _keepLastGoodOnFailure(SmartChargerBinding? binding) {
    final status = _current.status;
    final updatedAt = _current.updatedAt;
    if (binding == null || status == null || !status.online) return false;
    final recent =
        _withinServerGrace ||
        (updatedAt != null &&
            DateTime.now().difference(updatedAt) <= serverGrace);
    if (!recent) return false;
    _emit(
      ShellyConnectionSnapshot.fromServerBinding(
        binding,
        status: status,
        syncDelayed: true,
        updatedAt: updatedAt,
      ),
    );
    return true;
  }

  Future<ShellyConnectionSnapshot> autoConnect() async {
    if (_busy) return _current;
    _busy = true;
    _pendingProfile = null;
    _pendingDevice = null;
    _emit(
      const ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.discovering,
      ),
    );
    try {
      var devices = await _discovery.discoverAndProbe();
      if (devices.isEmpty) {
        devices = await _probeSweepResults(await _discovery.sweepSubnet());
      }
      if (devices.isEmpty) {
        _emit(
          const ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.connectionFailed,
            errorMessage:
                'Không tìm thấy Shelly trong mạng Wi-Fi này. Hãy kiểm tra nguồn điện và thử lại.',
          ),
        );
      } else if (devices.length == 1) {
        // The only compatible candidate is selected internally; the screen
        // proceeds directly to the connection/safety confirmation.
        await _prepareDevice(devices.single);
      } else {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.multipleDevices,
            devices: List.unmodifiable(devices),
          ),
        );
      }
    } on SocketException {
      _emit(
        const ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage:
              'Không tìm thấy mạng Wi-Fi cục bộ. Vui lòng kết nối Wi-Fi cho điện thoại và thử lại.',
          isWifiUnavailable: true,
        ),
      );
    } on TimeoutException {
      _emit(
        const ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage:
              'Shelly không phản hồi. Hãy kiểm tra nguồn điện và thử lại.',
        ),
      );
    } on Object catch (e) {
      final msg = e.toString().toLowerCase();
      final isPermission =
          msg.contains('permission') ||
          msg.contains('denied') ||
          msg.contains('local network');
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage: isPermission
              ? 'Quyền truy cập mạng cục bộ chưa được cấp. Vui lòng cấp quyền trong Cài đặt.'
              : 'Không thể quét mạng Wi-Fi. Hãy kiểm tra kết nối và thử lại.',
          isPermissionDenied: isPermission,
        ),
      );
    } finally {
      _busy = false;
    }
    return _current;
  }

  Future<ShellyConnectionSnapshot> connectDevice(
    DiscoveredShellyDevice device, {
    String? localPassword,
  }) async {
    if (_busy) return _current;
    _busy = true;
    try {
      await _prepareDevice(device, localPassword: localPassword);
    } finally {
      _busy = false;
    }
    return _current;
  }

  Future<void> _prepareDevice(
    DiscoveredShellyDevice device, {
    String? localPassword,
  }) async {
    _emit(
      ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.connecting,
        devices: [device],
      ),
    );
    try {
      final probed = await _discovery.probeDevice(device);
      if (probed.authEnabled &&
          (localPassword == null || localPassword.isEmpty)) {
        _pendingDevice = probed;
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.passwordRequired,
            devices: [probed],
          ),
        );
        return;
      }
      if (!const ShellyCapabilityChecker().isCompatible(probed) &&
          !probed.authEnabled) {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.incompatible,
            devices: [probed],
            errorMessage: 'Thiết bị này không hỗ trợ đầy đủ đo điện năng.',
          ),
        );
        return;
      }
      final profile = ShellyConnectionProfile(
        deviceId: probed.id,
        deviceName: _friendlyName(probed),
        model: probed.model,
        firmware: probed.firmware,
        lanAddress: probed.address,
        localPassword: localPassword,
      );
      final test = await _charger.testConnection(profile: profile);
      if (!test.powerMeterAvailable) {
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.incompatible,
            devices: [probed],
            errorMessage:
                'Shelly không trả đủ công suất, điện áp, dòng và điện năng.',
          ),
        );
        return;
      }
      await serverCharger.claimLanDevice(
        deviceId: profile.deviceId,
        model: profile.model,
      );
      _pendingServerCloud = false;
      _pendingProfile = profile;
      _pendingDevice = probed;
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.verificationRequired,
          devices: [probed],
          status: test.lanStatus ?? test.cloudStatus,
          deviceName: profile.deviceName,
        ),
      );
    } on SmartChargerException catch (error) {
      final isAuth =
          error.code == 'authFailed' ||
          error.code == 'unauthorized' ||
          error.message.toLowerCase().contains('mật khẩu') ||
          error.message.toLowerCase().contains('401') ||
          error.message.toLowerCase().contains('auth');
      if (isAuth) {
        _pendingDevice = device;
        _emit(
          ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.passwordRequired,
            devices: [device],
            deviceName: _friendlyName(device),
            errorMessage: 'Mật khẩu thiết bị không đúng. Vui lòng thử lại.',
          ),
        );
        return;
      }
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          devices: [device],
          errorMessage: error.message,
          deviceName: _friendlyName(device),
        ),
      );
    } on Object {
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          devices: [device],
          errorMessage:
              'Không thể kết nối ổ Shelly. Hãy kiểm tra kết nối và thử lại.',
          deviceName: _friendlyName(device),
        ),
      );
    }
  }

  /// The only Normal Mode path that may toggle the relay. The UI must show
  /// explicit user consent before invoking this method.
  Future<ShellyConnectionSnapshot> runConfirmedSafetyTest() async {
    final generation = _accountGeneration;
    final vehicleId = _vehicleId;
    final previous = _current;
    final profile = _pendingProfile;
    final device = _pendingDevice;
    if (_busy || profile == null || device == null) return _current;
    _busy = true;
    _emit(
      ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.verifying,
        devices: [device],
        deviceName: profile.deviceName,
        isLinked: previous.isLinked,
        serverBinding: previous.serverBinding,
        capabilities: previous.capabilities,
      ),
    );
    try {
      if (_pendingServerCloud) {
        final result = await serverCharger.runSafetyTest(
          deviceId: profile.deviceId,
          operationId:
              'safety-${DateTime.now().toUtc().microsecondsSinceEpoch}',
        );
        if (generation != _accountGeneration) return _current;
        if (result['verified'] != true) {
          throw const SmartChargerException(
            'Shelly chưa vượt qua kiểm tra an toàn.',
            code: 'verificationFailed',
          );
        }
        final status = await serverCharger.getStatus(vehicleId: vehicleId);
        if (generation != _accountGeneration) return _current;
        if (!status.online ||
            status.relay ||
            !sameShellyDevice(status.deviceId, profile.deviceId)) {
          throw const SmartChargerException(
            'Không xác minh được relay OFF sau kiểm tra.',
            code: 'relayUnverified',
          );
        }
        await SmartChargerRepositoryFactory.setMode(
          SmartChargerConnectionMode.serverCloud,
        );
        if (generation != _accountGeneration) return _current;
        _pendingProfile = null;
        _pendingDevice = null;
        _pendingServerCloud = false;
        // Persist the server evidence for restart; a failed read remains linked
        // but offline rather than claiming a connection from historical data.
        await _restoreServerCloudBinding();
        return _current;
      }
      await _charger.configureSafeBoot(profile: profile);
      if (generation != _accountGeneration) return _current;
      final test = await _charger.testConnection(profile: profile);
      if (generation != _accountGeneration) return _current;
      if (!test.deviceVerified ||
          test.model?.toUpperCase() != 'S3PL-00112EU' ||
          !test.powerMeterAvailable ||
          !test.safeBootVerified ||
          test.initialState?.toLowerCase() != 'off' ||
          test.autoOn != false) {
        throw const SmartChargerException(
          'Không xác minh được power meter hoặc Safe Boot trên Shelly.',
          code: 'verificationFailed',
        );
      }
      final safety = await _charger.runNoLoadTest(profile: profile);
      if (generation != _accountGeneration) return _current;
      if (!safety.passed ||
          safety.noLoadPowerW > 5 ||
          safety.noLoadCurrentA > .1 ||
          safety.initialStatus.voltageV < 190 ||
          safety.initialStatus.voltageV > 255) {
        throw const SmartChargerException(
          'Kiểm tra an toàn chưa quan sát đủ ON, timer và OFF.',
          code: 'verificationFailed',
        );
      }
      await _credentials.saveProfile(profile);
      if (generation != _accountGeneration) return _current;
      await _credentials.saveVerification(
        SmartChargerVerificationState(
          cloudVerified: test.cloudStatus != null,
          lanVerified: test.lanStatus != null,
          powerMeterVerified: true,
          safeBootVerified: true,
          noLoadTestVerified: true,
          lastVerifiedAt: DateTime.now(),
          verifiedDeviceId: profile.deviceId,
          verifiedModel: profile.model,
          verificationFingerprint:
              SmartChargerCredentialsService.fingerprintFor(
                profile,
                initialState: test.initialState,
                autoOn: test.autoOn,
              ),
        ),
      );
      if (generation != _accountGeneration) return _current;
      await SmartChargerRepositoryFactory.setMode(
        SmartChargerConnectionMode.advancedDirect,
      );
      if (generation != _accountGeneration) return _current;
      _pendingProfile = null;
      _pendingDevice = null;
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connected,
          isLinked: true,
          devices: [device],
          status: test.lanStatus ?? test.cloudStatus,
          deviceName: profile.deviceName,
        ),
      );
    } on SmartChargerException catch (error) {
      if (generation != _accountGeneration) return _current;
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          devices: [device],
          errorMessage: error.message,
          deviceName: profile.deviceName,
          isLinked: previous.isLinked,
          serverBinding: previous.serverBinding,
          capabilities: previous.capabilities,
        ),
      );
    } on Object {
      if (generation != _accountGeneration) return _current;
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          devices: [device],
          errorMessage:
              'Không hoàn tất được kiểm tra an toàn. Shelly chưa được kích hoạt điều khiển.',
          deviceName: profile.deviceName,
          isLinked: previous.isLinked,
          serverBinding: previous.serverBinding,
          capabilities: previous.capabilities,
        ),
      );
    } finally {
      if (generation == _accountGeneration) _busy = false;
    }
    return _current;
  }

  /// Connects using an admin-generated connection code (Flow 3).
  Future<ShellyConnectionSnapshot> redeemCode(
    String code, {
    String? vehicleId,
    String? operationId,
  }) async {
    if (_busy) return _current;
    if (vehicleId != null && vehicleId != _vehicleId) {
      await restore(vehicleId: vehicleId);
    }
    final generation = _accountGeneration;
    final previous = _current;
    final normalized = code.trim().toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{6}$').hasMatch(normalized)) {
      _emit(
        const ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage: 'Mã kết nối phải có đúng 6 ký tự.',
        ),
      );
      return _current;
    }
    _busy = true;
    _emit(
      const ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.connecting,
      ),
    );
    try {
      final profile = await serverCharger.redeemConnectionCode(
        normalized,
        vehicleId: _vehicleId,
        operationId:
            operationId ??
            'enroll-${DateTime.now().toUtc().microsecondsSinceEpoch}',
      );
      if (generation != _accountGeneration) return _current;
      await SmartChargerRepositoryFactory.setMode(
        SmartChargerConnectionMode.serverCloud,
      );
      if (generation != _accountGeneration) return _current;
      _pendingProfile = profile;
      _pendingServerCloud = true;
      _pendingDevice = DiscoveredShellyDevice(
        id: profile.deviceId,
        address: 'Shelly Cloud',
        model: profile.model,
        name: profile.deviceName,
        generation: 3,
      );
      // Redeeming a rotated code acknowledges it; it must not discard a
      // previously verified enrollment or force another no-load ON test.
      final restored = await _restoreServerCloudBinding();
      if (generation != _accountGeneration) return _current;
      final stillLegacy = _current.serverBinding;
      if (_current.state ==
              ShellyConnectionFlowState.serverConnectionRequired &&
          stillLegacy != null) {
        // The code was accepted but the server kept the legacy link; never
        // report this silently as success (Task108).
        _emit(
          ShellyConnectionSnapshot.fromServerBinding(
            stillLegacy,
            status: _current.status,
            capabilities: _current.capabilities,
            errorMessage:
                'Mã đã được nhận nhưng máy chủ vẫn giữ liên kết cũ. Hãy báo quản trị viên để kiểm tra.',
          ),
        );
        return _current;
      }
      if (restored?.state == ShellyConnectionFlowState.connected) {
        _pendingProfile = null;
        _pendingDevice = null;
        _pendingServerCloud = false;
      }
    } on SmartChargerException catch (error) {
      if (generation != _accountGeneration) return _current;
      if (previous.serverBinding != null) {
        _emit(
          ShellyConnectionSnapshot.fromServerBinding(
            previous.serverBinding!,
            status: previous.status,
            capabilities: previous.capabilities,
            errorMessage: error.message,
          ),
        );
        return _current;
      }
      // QA 143: a wrong or expired code leaves the account's link state as
      // it was (Charge tab, setup); only the code step shows why. Emitting
      // connectionFailed put the Wi-Fi checklist on the code screen.
      _emit(previous);
      return ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.connectionFailed,
        errorMessage: error.message,
      );
    } on Object {
      if (generation != _accountGeneration) return _current;
      if (previous.serverBinding != null) {
        _emit(
          ShellyConnectionSnapshot.fromServerBinding(
            previous.serverBinding!,
            status: previous.status,
            capabilities: previous.capabilities,
            errorMessage:
                'Chưa thể xác minh mã mới. Liên kết hiện tại vẫn được giữ.',
          ),
        );
        return _current;
      }
      _emit(previous);
      return const ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.connectionFailed,
        errorMessage:
            'Chưa thể liên kết ổ Shelly. Kiểm tra kết nối rồi thử lại.',
      );
    } finally {
      if (generation == _accountGeneration) _busy = false;
    }
    return _current;
  }

  /// Connects using Shelly Cloud credentials (Flow 2).
  Future<ShellyConnectionSnapshot> connectCloudKey(
    String authKey, {
    ShellyCloudDevice? selectedDevice,
  }) async {
    if (_busy) return _current;
    final trimmedKey = authKey.trim();
    if (trimmedKey.isEmpty) {
      _emit(
        const ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage: 'Vui lòng nhập mã xác thực Shelly.',
        ),
      );
      return _current;
    }
    _busy = true;
    _emit(
      const ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.connecting,
      ),
    );
    try {
      final devices = await cloudAuth.listDevices(authKey: trimmedKey);
      if (devices.isEmpty) {
        _emit(
          const ShellyConnectionSnapshot(
            state: ShellyConnectionFlowState.connectionFailed,
            errorMessage:
                'Không tìm thấy thiết bị nào trong tài khoản Shelly Cloud này.',
          ),
        );
        return _current;
      }

      final target = selectedDevice ?? devices.first;
      final profile = ShellyConnectionProfile(
        cloudHost: target.serverUri?.isNotEmpty == true
            ? target.serverUri!
            : ShellyCloudAuthService.defaultCloudHosts.first,
        cloudAuthKey: target.cloudAuthKey.isNotEmpty
            ? target.cloudAuthKey
            : trimmedKey,
        deviceId: target.id,
        deviceName: target.name.isNotEmpty ? target.name : 'Shelly Plug S Gen3',
        model: target.type.isNotEmpty ? target.type : 'S3PL-00112EU',
      );
      await serverCharger.registerShellyDevice(profile);
      _pendingProfile = profile;
      _pendingServerCloud = true;
      _pendingDevice = DiscoveredShellyDevice(
        id: profile.deviceId,
        address: 'Shelly Cloud',
        model: 'S3PL-00112EU',
        name: profile.deviceName,
        generation: 3,
      );
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.verificationRequired,
          deviceName: profile.deviceName,
        ),
      );
    } on SmartChargerException catch (error) {
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage: error.message,
        ),
      );
    } catch (e) {
      _emit(
        ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.connectionFailed,
          errorMessage:
              'Chưa thể kết nối Shelly Cloud. Kiểm tra mạng rồi thử lại.',
        ),
      );
    } finally {
      _busy = false;
    }
    return _current;
  }

  Future<void> disconnect() async {
    final profile = await _credentials.readProfile();
    if (profile == null) {
      _emit(
        const ShellyConnectionSnapshot(
          state: ShellyConnectionFlowState.disconnected,
        ),
      );
      return;
    }
    if (await _charger.hasActiveOrUnknownRelay()) {
      throw const SmartChargerException(
        'Không thể ngắt kết nối khi phiên sạc đang hoạt động hoặc relay chưa xác định. Hãy tắt sạc và xác minh OFF trước.',
        code: 'activeSessionConflict',
      );
    }
    final status = await _charger.getStatus();
    if (status.relay) {
      throw const SmartChargerException(
        'Relay vẫn đang ON. Hãy tắt sạc và xác minh OFF trước khi ngắt kết nối.',
        code: 'relayUnverified',
      );
    }
    await _credentials.clearProfile();
    await SmartChargerRepositoryFactory.setMode(
      SmartChargerConnectionMode.serverCloud,
    );
    _pendingProfile = null;
    _pendingDevice = null;
    _emit(
      const ShellyConnectionSnapshot(
        state: ShellyConnectionFlowState.disconnected,
      ),
    );
  }

  Future<ShellyConnectionProfile> _refreshProfile(
    ShellyConnectionProfile profile, {
    int? generation,
  }) async {
    try {
      await _charger.testConnection(profile: profile);
      return profile;
    } on Object {
      if (!profile.hasLan && profile.hasCloud) {
        // Cấu hình Cloud-only không có IP LAN nên không quét dải mạng nội bộ
        rethrow;
      }
      var candidates = await _discovery.discoverAndProbe();
      if (candidates.isEmpty) {
        candidates = await _probeSweepResults(await _discovery.sweepSubnet());
      }
      for (final candidate in candidates) {
        if (_sameDevice(candidate.id, profile.deviceId)) {
          final updated = profile.copyWith(lanAddress: candidate.address);
          final verification = await _credentials.readVerification();
          if (generation != null && generation != _accountGeneration) {
            throw const SmartChargerException(
              'Phiên đăng nhập đã thay đổi.',
              code: 'account_changed',
            );
          }
          await _credentials.saveProfile(updated);
          if (generation != null && generation != _accountGeneration) {
            throw const SmartChargerException(
              'Phiên đăng nhập đã thay đổi.',
              code: 'account_changed',
            );
          }
          await _credentials.saveVerification(verification);
          return updated;
        }
      }
      rethrow;
    }
  }

  Future<List<DiscoveredShellyDevice>> _probeSweepResults(
    List<DiscoveredShellyDevice> candidates,
  ) async {
    final result = <DiscoveredShellyDevice>[];
    for (final candidate in candidates) {
      try {
        final probed = await _discovery.probeDevice(candidate);
        if (const ShellyCapabilityChecker().isCompatible(probed) ||
            const ShellyCapabilityChecker().isPotentiallyCompatible(probed)) {
          result.add(probed);
        }
      } on Object {
        // Continue scanning: one unreachable LAN address is expected.
      }
    }
    return result;
  }

  String _friendlyName(DiscoveredShellyDevice device) {
    final name = device.name?.trim() ?? '';
    if (name.isEmpty ||
        RegExp(r'^[a-f0-9:-]{8,}$', caseSensitive: false).hasMatch(name)) {
      return device.model.toUpperCase().contains('S3PL')
          ? 'Shelly Plug S'
          : 'Shelly';
    }
    return name;
  }

  bool _sameDevice(String a, String b) =>
      a.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toLowerCase() ==
      b.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toLowerCase();

  Future<void> dispose() => _states.close();
}
