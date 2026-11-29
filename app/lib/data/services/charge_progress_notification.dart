import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart'
    show FlutterForegroundTask;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:pinova_live_update/pinova_live_update.dart';

import 'charge_estimator.dart';
import 'charge_stop_action.dart';
import 'notification_accent.dart';
import 'notification_service.dart';

/// "Charging now" notification kept alive by server pushes (Task 126).
///
/// When Android has killed the app, the live monitor ([ServerChargeMonitor])
/// is gone; the worker then sends a data-only `smart_charge_progress` push
/// every minute and this shows/refreshes one ongoing notification.
/// Between pushes the system chronometer keeps counting down by itself. The
/// notification expires on its own ([expiry]) if pushes stop, so a lost
/// terminal push can never leave a stale "charging" behind. QA 140: a push
/// a minute, a "Dừng sạc" action (works with the app closed) and a channel
/// that shows on the lock screen. Display only:
/// the server and the Shelly timer own the cutoff.
abstract final class ChargeProgressNotification {
  /// Same id as the legacy ongoing-charge slot in NotificationService.
  static const int id = 1003;
  // QA 140: v2 is not "silent" (Android 12+ hides silent notifications on
  // the lock screen); it still never sounds or vibrates.
  static const String channelId = 'smart_charge_progress_v2';
  static const String channelName = 'Đang sạc (cập nhật từ máy chủ)';
  static const Duration expiry = Duration(minutes: 6);
  static const String payload = 'smart_charge/current';

  static FlutterLocalNotificationsPlugin? _plugin;

  static Future<FlutterLocalNotificationsPlugin> _ready() async {
    // A push handled in the background reads the plan's tint first.
    await NotificationAccent.color();
    final existing = _plugin;
    if (existing != null) return existing;
    final plugin = FlutterLocalNotificationsPlugin();
    // Same callbacks as NotificationService: a second initialize replaces
    // them for the whole app (taps were lost after an in-app push).
    await plugin.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_pinova'),
      ),
      onDidReceiveNotificationResponse: NotificationService.onResponse,
      onDidReceiveBackgroundNotificationResponse: chargeStopFromNotification,
    );
    await plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(
          const AndroidNotificationChannel(
            channelId,
            channelName,
            description: 'Tiến độ phiên sạc khi ứng dụng đang đóng',
            importance: Importance.defaultImportance,
            playSound: false,
            enableVibration: false,
            showBadge: false,
          ),
        );
    return _plugin = plugin;
  }

  /// Entry point for every FCM data message (background isolate included).
  static Future<void> handlePush(Map<String, dynamic> data) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final event = data['event']?.toString();
    try {
      if (event == 'smart_charge_progress') {
        // The app's own live monitor is more current: never show both.
        if (await _monitorRunning()) return;
        final content = ChargeProgressContent.from(data, DateTime.now());
        if (content == null) return;
        await ChargeStopAction.remember(
          data['sessionId']?.toString(),
          data['vehicleId']?.toString(),
        );
        await show(content);
      } else if (event == 'smart_charge_link') {
        if (data['state'] == 'lost') {
          await showLinkAlert(data);
        } else {
          await cancelLinkAlert();
        }
      } else if (event == 'smart_charge' &&
          data['silent'] != '1' &&
          const {
            'completed',
            'cancelled',
            'interrupted',
            'failed',
          }.contains(data['state'])) {
        await cancel();
      }
    } on Object catch (error) {
      debugPrint('[ChargeProgress] skipped (${error.runtimeType})');
    }
  }

  static Future<bool> _monitorRunning() async {
    try {
      return await FlutterForegroundTask.isRunningService;
    } on Object {
      return false;
    }
  }

  /// Shows [content] as the ongoing "charging" notification. The live
  /// monitor passes its foreground-service id and channel so this replaces
  /// the service's own plain notification (29/11/2026): both ways look the
  /// same, with the Pinova glyph, a battery bar and a countdown.
  static Future<void> show(
    ChargeProgressContent content, {
    int notificationId = id,
    String channel = channelId,
    String channelTitle = channelName,
    bool expires = true,
  }) async {
    final plugin = await _ready();
    final finish = content.finishAt;
    // Android 16: a Live Update (status-bar chip, Super Island) updated in
    // place; elsewhere, or the first time, the plain notification below.
    Future<bool> live({required bool fresh}) => PinovaLiveUpdate.update(
      id: notificationId,
      title: content.title,
      text: content.body,
      subText: content.subText,
      progress: content.progress,
      countdownTo: finish,
      shortText: content.progress == null ? null : '${content.progress}%',
      color: NotificationAccent.current.toARGB32(),
      fresh: fresh,
    );
    if (await live(fresh: false)) return;
    await plugin.show(
      notificationId,
      content.title,
      content.body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          channel,
          channelTitle,
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          ongoing: true,
          autoCancel: false,
          onlyAlertOnce: true,
          silent: true,
          visibility: NotificationVisibility.public,
          category: AndroidNotificationCategory.progress,
          // QA 140: stop from the shade or the lock screen, app closed too.
          actions: const [
            AndroidNotificationAction(
              ChargeStopAction.actionId,
              'Dừng sạc',
              cancelNotification: false,
            ),
          ],
          showProgress: content.progress != null,
          maxProgress: 100,
          progress: content.progress ?? 0,
          // The header counts down to the finish by itself between updates.
          showWhen: finish != null,
          when: finish?.millisecondsSinceEpoch,
          usesChronometer: finish != null,
          chronometerCountDown: finish != null,
          subText: content.subText,
          // Full text when expanded; one line on the collapsed card.
          styleInformation: BigTextStyleInformation(content.body),
          timeoutAfter: expires ? expiry.inMilliseconds : null,
          color: NotificationAccent.current,
        ),
      ),
      payload: payload,
    );
    await live(fresh: true);
  }

  /// "Dừng sạc" pressed: the OFF is on its way (no second tap needed).
  /// [inMonitor]: written into the live monitor's notification.
  static Future<void> showStopping({bool inMonitor = false}) => _status(
    'Đang dừng sạc',
    'Đã gửi lệnh tắt, chờ ổ Shelly xác nhận…',
    ongoing: true,
    notificationId: inMonitor ? monitorId : id,
    channel: inMonitor ? monitorChannelId : channelId,
    channelTitle: inMonitor ? monitorChannelName : channelName,
  );

  /// The live monitor's foreground-service slot (ServerChargeMonitor).
  static const int monitorId = 24072;
  static const String monitorChannelId = 'smart_charge_monitoring_v2';
  static const String monitorChannelName = 'Đang sạc';

  static Future<void> showStopped() =>
      _status('Đã dừng sạc', 'Ổ Shelly đã tắt.', ongoing: false);

  static Future<void> showStopFailed() => _status(
    'Chưa dừng được sạc',
    'Mở Pinova để dừng sạc. Ổ Shelly vẫn tự tắt theo hẹn giờ.',
    ongoing: false,
  );

  static Future<void> _status(
    String title,
    String body, {
    required bool ongoing,
    int notificationId = id,
    String channel = channelId,
    String channelTitle = channelName,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final plugin = await _ready();
      await plugin.show(
        notificationId,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            channel,
            channelTitle,
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
            ongoing: ongoing,
            autoCancel: !ongoing,
            onlyAlertOnce: true,
            silent: true,
            visibility: NotificationVisibility.public,
            category: AndroidNotificationCategory.status,
            timeoutAfter: ongoing
                ? const Duration(minutes: 2).inMilliseconds
                : const Duration(minutes: 10).inMilliseconds,
            color: NotificationAccent.current,
          ),
        ),
        payload: payload,
      );
    } on Object {
      // Display only; the server owns the session.
    }
  }

  static const int linkAlertId = 1012;
  static const String alertChannelId = 'smart_charge_link_v1';

  /// The worker could not reach the Shelly for ~5 minutes during a charge.
  static Future<void> showLinkAlert(Map<String, dynamic> data) async {
    final plugin = await _ready();
    final ceiling = DateTime.tryParse(data['ceilingAt']?.toString() ?? '');
    final minutes =
        ((int.tryParse(data['seconds']?.toString() ?? '') ?? 0) / 60).round();
    await plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(
          const AndroidNotificationChannel(
            alertChannelId,
            'Mất kết nối khi đang sạc',
            description: 'Báo khi máy chủ không liên lạc được với ổ Shelly',
            importance: Importance.high,
          ),
        );
    await plugin.show(
      linkAlertId,
      'Mất kết nối với ổ sạc',
      'Đã ${minutes < 1 ? 'vài' : minutes} phút không liên lạc được với ổ Shelly. '
          'Xe vẫn sạc theo hẹn giờ trên ổ'
          '${ceiling == null ? '' : ', tự tắt muộn nhất ${formatClock(ceiling)}'}. '
          'Kiểm tra Wi-Fi nhà và đèn trên ổ.',
      NotificationDetails(
        android: AndroidNotificationDetails(
          alertChannelId,
          'Mất kết nối khi đang sạc',
          importance: Importance.high,
          priority: Priority.high,
          onlyAlertOnce: true,
          category: AndroidNotificationCategory.status,
          color: NotificationAccent.current,
        ),
      ),
      payload: payload,
    );
  }

  static Future<void> cancelLinkAlert() async {
    try {
      await (await _ready()).cancel(linkAlertId);
    } on Object {
      // Nothing to cancel.
    }
  }

  static Future<void> cancel() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await (await _ready()).cancel(id);
    } on Object {
      // Nothing to cancel on an unsupported platform.
    }
  }
}

/// Text of the pushed progress notification; pure for unit tests.
@immutable
class ChargeProgressContent {
  const ChargeProgressContent({
    required this.title,
    required this.body,
    this.progress,
    this.finishAt,
    this.subText,
  });

  final String title;
  final String body;

  /// Next to the app name in the header ("Pin ước tính").
  final String? subText;

  /// Battery % for the progress bar (null when unknown).
  final int? progress;

  /// When the estimate reaches the target (chronometer counts down to it).
  final DateTime? finishAt;

  static ChargeProgressContent? from(Map<String, dynamic> data, DateTime now) {
    if (data['event'] != 'smart_charge_progress') return null;
    double? number(String key) => double.tryParse(data[key]?.toString() ?? '');
    final soc = number('soc');
    final target = number('targetSoc');
    final power = number('powerW');
    final remaining = number('remainingSeconds');
    final sentAt = DateTime.tryParse(data['sentAt']?.toString() ?? '');
    final ceiling = DateTime.tryParse(data['ceilingAt']?.toString() ?? '');
    // A push that waited in a queue: count from when the server sent it.
    final base = sentAt != null && sentAt.isBefore(now) ? sentAt : now;
    final finish = remaining == null
        ? null
        : base.add(Duration(seconds: remaining.round()));
    return charging(
      soc: soc,
      target: target,
      targetMode: data['stopMode'] == 'target' && target != null,
      powerW: power,
      endsAt: finish,
      ceilingAt: ceiling,
      now: now,
      linkLost: data['link'] == 'lost',
      // Pushes can wait in a queue: say how old the numbers are.
      readAt: base,
    );
  }

  /// One wording for every "charging" notification (the live monitor and
  /// the server push). [endsAt]: when the target is reached (Sạc AI) or the
  /// plug's timer ends (Theo giờ); the header counts down to it.
  static ChargeProgressContent charging({
    required double? soc,
    required double? target,
    required bool targetMode,
    double? powerW,
    DateTime? endsAt,
    DateTime? ceilingAt,
    required DateTime now,
    bool linkLost = false,
    bool unreadable = false,
    DateTime? readAt,
  }) {
    final pct = soc?.round().clamp(0, 100);
    final goal = target?.round().clamp(0, 100);
    // 29/11/2026: "Đang sạc · 11% → 100%" (was "Đang sạc khoảng 11% →
    // 100%"); the % is an estimate (no BMS), which the header says.
    // The scooter takes no power: the plug is on, nothing charges.
    final notDrawing = !linkLost && !unreadable && powerW != null && powerW < 15;
    final title = notDrawing
        ? (pct == null ? 'Ổ bật · xe chưa nhận điện' : 'Ổ bật · $pct%')
        : pct == null
        ? 'Đang sạc'
        : targetMode && goal != null
        ? 'Đang sạc · $pct% → $goal%'
        : 'Đang sạc · $pct%';
    final subText = pct == null ? null : 'Pin ước tính';
    if (linkLost) {
      // The server cannot reach the Shelly; it keeps charging on its timer.
      return ChargeProgressContent(
        title: title,
        body: ceilingAt == null
            ? 'Tạm mất kết nối với ổ · vẫn sạc theo hẹn giờ trên ổ'
            : 'Tạm mất kết nối với ổ · vẫn sạc, ổ tự tắt muộn nhất '
                  '${formatClock(ceilingAt)}',
        progress: pct,
        subText: subText,
      );
    }
    if (unreadable) {
      return ChargeProgressContent(
        title: title,
        body: ceilingAt == null
            ? 'Chưa đọc được trạng thái · ổ Shelly vẫn tự tắt theo hẹn giờ'
            : 'Chưa đọc được trạng thái · ổ Shelly vẫn tự tắt muộn nhất '
                  '${formatClock(ceilingAt)}',
        progress: pct,
        subText: subText,
      );
    }
    final idle = powerW != null && powerW < 15;
    final ends = endsAt != null && endsAt.isAfter(now) ? endsAt : null;
    final String? when;
    if (idle) {
      // The server cuts an idle charge (`_idle_outcome`): Sạc AI after 3
      // minutes, a timed one after 10 (owner, 29/11/2026).
      when = 'máy chủ tự tắt nếu kéo dài ${targetMode ? 3 : 10} phút';
    } else if (targetMode && goal != null) {
      when = goal >= 100 && (pct ?? 0) >= 99
          ? 'chờ bộ sạc báo đầy'
          : ends == null
          ? null
          : goal >= 100
          ? 'đầy khoảng ${formatClock(ends)}'
          : 'đạt $goal% khoảng ${formatClock(ends)}';
    } else {
      final off = ends ?? ceilingAt;
      when = off == null ? null : 'tự ngắt lúc ${formatClock(off)}';
    }
    final parts = <String>[
      if (idle)
        'Xe chưa nhận điện'
      else if (powerW != null)
        '${powerW.round()} W',
      ?when,
      if (readAt != null) 'cập nhật ${formatClock(readAt)}',
    ];
    return ChargeProgressContent(
      title: title,
      body: parts.isEmpty ? 'Đang cập nhật số liệu…' : parts.join(' · '),
      progress: pct,
      finishAt: idle ? null : ends,
      subText: subText,
    );
  }
}
