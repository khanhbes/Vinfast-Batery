import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import '../../core/services/firebase_bootstrap_coordinator.dart';
import '../../core/services/platform_capability_adapter.dart';
import '../models/smart_charger_status.dart';
import '../models/smart_charging_session.dart';
import 'charge_progress_notification.dart';
import 'charge_estimator.dart';
import 'charge_stop_action.dart';
import 'notification_accent.dart';
import 'server_smart_charger_service.dart';
import 'smart_charge_telemetry_foreground_service.dart';

/// Ongoing "charging now" notification for server-owned sessions (Task 126).
///
/// The server and the Shelly timer own the cutoff; this only reads `/live`
/// every [pollInterval] and shows battery %, power and time left, with a
/// plain "Dừng sạc" button (stopping never needs an extra step). A failed
/// read keeps the last values and says so; it never changes the session.
class ServerChargeMonitor {
  ServerChargeMonitor._();

  static const pollInterval = Duration(seconds: 15);
  static const _serviceId = ChargeProgressNotification.monitorId;

  /// The service's notification slot and channel (made by
  /// SmartChargeTelemetryForegroundService.initialize).
  static const notificationId = ChargeProgressNotification.monitorId;
  static const channelId = ChargeProgressNotification.monitorChannelId;
  static const channelName = ChargeProgressNotification.monitorChannelName;

  /// Manifest meta-data naming the white Pinova glyph: without it the
  /// service showed the full-colour launcher icon as a black square.
  static const iconMetaData = 'com.bes.vinbatery.NOTIFICATION_ICON';

  static NotificationIcon get icon => NotificationIcon(
    metaDataName: iconMetaData,
    backgroundColor: NotificationAccent.current,
  );
  static const sessionIdKey = 'serverChargeSessionId';
  static const vehicleIdKey = 'serverChargeVehicleId';
  static const stopButtonId = 'stop';
  static String? _runningFor;

  static Future<void> start(SmartChargingSession session) async {
    if (!PlatformCapabilityAdapter.supportsContinuousForegroundService) return;
    if (_runningFor == session.sessionId &&
        await FlutterForegroundTask.isRunningService) {
      return;
    }
    SmartChargeTelemetryForegroundService.initialize();
    // The live monitor replaces the push-driven notification (Task 126).
    await ChargeProgressNotification.cancel();
    await FlutterForegroundTask.saveData(
      key: sessionIdKey,
      value: session.sessionId,
    );
    await FlutterForegroundTask.saveData(
      key: vehicleIdKey,
      value: session.vehicleId,
    );
    // "Dừng sạc" on the notification runs ChargeStopAction (works with the
    // app closed); it needs to know which session.
    await ChargeStopAction.remember(session.sessionId, session.vehicleId);
    await NotificationAccent.color();
    final content = ServerChargeNotificationContent.from(
      session: session,
      now: DateTime.now(),
    );
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.restartService();
    } else {
      await FlutterForegroundTask.startService(
        serviceId: _serviceId,
        serviceTypes: const [ForegroundServiceTypes.connectedDevice],
        notificationTitle: content.title,
        notificationText: content.text,
        notificationIcon: icon,
        notificationButtons: const [
          NotificationButton(id: stopButtonId, text: 'Dừng sạc'),
        ],
        notificationInitialRoute: '/',
        callback: serverChargeMonitorStartCallback,
      );
    }
    _runningFor = session.sessionId;
  }

  static Future<void> stop() async {
    _runningFor = null;
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (_) {
      // Unsupported platform or plugin not registered (tests).
    }
  }
}

/// Text of the ongoing notification; pure so it can be unit tested.
@immutable
class ServerChargeNotificationContent {
  const ServerChargeNotificationContent(this.view);

  /// Same wording and layout as the pushed notification.
  final ChargeProgressContent view;

  String get title => view.title;
  String get text => view.body;

  static ServerChargeNotificationContent from({
    required SmartChargingSession session,
    SmartChargerStatus? status,
    required DateTime now,
    int failedReads = 0,
    bool linkLost = false,
  }) {
    final left = remaining(session: session, status: status, now: now);
    return ServerChargeNotificationContent(
      ChargeProgressContent.charging(
        soc: session.estimatedSoc,
        target: session.targetSoc,
        targetMode: session.isTargetMode,
        powerW: status?.powerW,
        endsAt: left == null || left <= Duration.zero ? null : now.add(left),
        ceilingAt: session.effectiveStopAt,
        now: now,
        linkLost: linkLost,
        unreadable: failedReads >= 3,
      ),
    );
  }

  /// Target charge: energy left at the measured power (same model as the
  /// server). Timed charge: the Shelly timer.
  static Duration? remaining({
    required SmartChargingSession session,
    SmartChargerStatus? status,
    required DateTime now,
  }) {
    if (session.isTargetMode) {
      final live = status?.powerW;
      final power = live != null && live >= ChargeEstimator.minChargingPowerW
          ? live
          : session.averagePowerW;
      // Counted from when the % was read, as on the Sạc pin screen.
      final finish = ChargeEstimator.targetFinish(
        soc: session.estimatedSoc,
        target: session.targetSoc,
        whPerPct: session.modelWhPerPct,
        powerW: power,
        readAt: session.updatedAt,
      );
      if (finish != null) {
        final left = finish.difference(now);
        return left.isNegative ? Duration.zero : left;
      }
      final left = session.aiStopAt.difference(now);
      return left.isNegative ? Duration.zero : left;
    }
    return status?.timerRemainingAt(now) ?? session.remaining(now);
  }
}

@pragma('vm:entry-point')
void serverChargeMonitorStartCallback() {
  FlutterForegroundTask.setTaskHandler(_ServerChargeMonitorHandler());
}

class _ServerChargeMonitorHandler extends TaskHandler {
  ServerSmartChargerService? _service;
  SmartChargingSession? _last;
  SmartChargerStatus? _lastStatus;
  int _failedReads = 0;
  bool _linkLost = false;
  bool _polling = false;
  DateTime? _lastPollAt;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    DartPluginRegistrant.ensureInitialized();
    await FirebaseBootstrapCoordinator.ensureInitialized();
    _service = ServerSmartChargerService();
    await _poll();
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    final last = _lastPollAt;
    if (_polling ||
        (last != null &&
            timestamp.difference(last) < ServerChargeMonitor.pollInterval)) {
      return;
    }
    unawaited(_poll());
  }

  Future<void> _poll() async {
    final service = _service;
    if (service == null) return;
    _polling = true;
    _lastPollAt = DateTime.now();
    try {
      final vehicleId = await FlutterForegroundTask.getData<String>(
        key: ServerChargeMonitor.vehicleIdKey,
      );
      final data = await service.getLive(vehicleId: vehicleId);
      final rawSession = data['session'];
      final rawStatus = data['status'];
      final session = rawSession is Map
          ? SmartChargingSession.fromJson(Map<String, dynamic>.from(rawSession))
          : null;
      if (session == null || session.state.isTerminal) {
        // The server push carries the final result; nothing left to show.
        await FlutterForegroundTask.stopService();
        return;
      }
      _last = session;
      final link = data['link'];
      _linkLost = link is Map && link['state'] == 'lost';
      if (_linkLost) {
        _failedReads = 0;
        await _render();
        return;
      }
      _lastStatus = rawStatus is Map
          ? SmartChargerStatus.fromJson(Map<String, dynamic>.from(rawStatus))
          : null;
      _failedReads = 0;
      await _render();
    } catch (_) {
      _failedReads++;
      await _render();
    } finally {
      _polling = false;
    }
  }

  Future<void> _render() async {
    final session = _last;
    if (session == null) return;
    final content = ServerChargeNotificationContent.from(
      session: session,
      status: _lastStatus,
      now: DateTime.now(),
      failedReads: _failedReads,
      linkLost: _linkLost,
    );
    try {
      // The service's own notification has only a title and a line; this
      // posts the full one (bar, countdown, Dừng sạc) into its slot.
      await ChargeProgressNotification.show(
        content.view,
        notificationId: ServerChargeMonitor.notificationId,
        channel: ServerChargeMonitor.channelId,
        channelTitle: ServerChargeMonitor.channelName,
        expires: false,
      );
    } on Object {
      await FlutterForegroundTask.updateService(
        notificationTitle: content.title,
        notificationText: content.text,
        notificationIcon: ServerChargeMonitor.icon,
      );
    }
  }

  @override
  void onNotificationButtonPressed(String id) {
    if (id != ServerChargeMonitor.stopButtonId) return;
    unawaited(_stop());
  }

  Future<void> _stop() async {
    final service = _service;
    final session = _last;
    if (service == null) return;
    await FlutterForegroundTask.updateService(
      notificationText: 'Đang gửi lệnh dừng và chờ Shelly xác nhận…',
    );
    try {
      // The server verifies OFF (readback) exactly as the in-app button.
      await service.off(
        sessionId: session?.sessionId,
        vehicleId: session?.vehicleId,
      );
      _lastPollAt = null;
      await _poll();
    } catch (_) {
      await FlutterForegroundTask.updateService(
        notificationText:
            'Chưa dừng được. Mở app để dừng sạc; Shelly vẫn tự tắt theo giới hạn an toàn.',
      );
    }
  }

  @override
  void onNotificationPressed() {
    FlutterForegroundTask.launchApp('/');
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    _service?.close();
  }
}
