import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/providers/app_state_providers.dart';
import '../../../core/services/assistant_context_coordinator.dart';
import '../../../core/utils/number_text.dart';
import '../../../core/widgets/bot_face.dart';
import '../../../data/models/maintenance_task_model.dart';
import '../../../data/models/user_notification.dart';
import 'suggestion_service.dart';

/// A bubble Pinova Bot may say about something that really happened
/// (QA 172 GĐ4, owner's choice): a finished charge, a Giám sát sạc warning,
/// a maintenance milestone that is due. A tap opens [screen], a name of the
/// Bot's `navigate` (`web/tests/fixtures/assistant_screens.json`).
class EventSuggestion {
  const EventSuggestion({
    required this.id,
    required this.text,
    required this.mood,
    required this.screen,
    required this.rank,
    this.sessionId,
  });

  /// Said once: the inbox item's id, or the milestone and its state.
  final String id;
  final String text;
  final BatteryBotMood mood;
  final String screen;
  final String? sessionId;

  /// Lower first: alarm, warning, finished charge, overdue, due soon.
  final int rank;
}

/// Which event to tell now. Pure: [EventBubbles] brings the inbox, the
/// milestones, the clock and what was told already, and gates the bubble.
abstract final class EventSuggestions {
  /// A finished charge or a warning is news for this long.
  static const fresh = Duration(hours: 12);

  /// What a warning is about (`shelly/charge_anomaly.py` kinds, in the
  /// words of the Giám sát sạc screen's groups).
  static const _about = {
    'power_high': 'công suất',
    'power_low': 'công suất',
    'power_alarm': 'công suất',
    'device_overpower': 'công suất',
    'temperature_rise': 'nhiệt độ ổ cắm',
    'temperature_high': 'nhiệt độ ổ cắm',
    'device_overtemp': 'nhiệt độ ổ cắm',
    'voltage': 'điện áp',
    'device_voltage': 'điện áp',
    'unstable': 'sạc chập chờn',
    'idle_midway': 'xe ngừng nhận điện giữa chừng',
    'energy_excess': 'điện năng đã nạp',
  };

  /// A milestone's name longer than this is not repeated in a bubble.
  static const maxTitle = 40;

  /// A charge under this is a test, hidden from Lịch sử and without the
  /// end-of-charge moment (QA 151): no bubble either.
  static const minEnergyWh = 30;

  static EventSuggestion? pick({
    required DateTime now,
    required Set<String> told,
    required bool charging,
    String? vehicleId,
    int? odoKm,
    List<UserNotification> inbox = const [],
    List<MaintenanceTaskModel> tasks = const [],
  }) {
    final candidates = <EventSuggestion>[
      for (final item in inbox)
        ?fromInbox(item, now: now, vehicleId: vehicleId, charging: charging),
      for (final task in tasks) ?fromMilestone(task, odoKm: odoKm, now: now),
    ];
    // Stable: of two events of a rank the inbox's order (newest first) and
    // the milestones' order (by ODO) stay.
    final ranked = [
      for (var rank = 0; rank <= 4; rank++)
        ...candidates.where((candidate) => candidate.rank == rank),
    ];
    for (final candidate in ranked) {
      if (!told.contains(candidate.id)) return candidate;
    }
    return null;
  }

  /// A server's inbox item: a Giám sát sạc warning or alarm
  /// (`<uid>_sc_<session>_anomaly_<kind>`, QA 167), or the outcome of a
  /// charge (`<uid>_sc_<session>_<state>`, QA 129). Read or old items are
  /// not news; a charge the owner stopped needs no word, and while a new one
  /// runs the last one is old news. An item of another vehicle waits until
  /// that vehicle is selected.
  static EventSuggestion? fromInbox(
    UserNotification item, {
    required DateTime now,
    required bool charging,
    String? vehicleId,
  }) {
    if (item.status != NotificationStatus.unread) return null;
    final age = now.difference(item.createdAt);
    if (age > fresh || age < const Duration(minutes: -5)) return null;
    final payload = item.payload ?? const <String, dynamic>{};
    final vehicle = payload['vehicleId']?.toString() ?? '';
    if (vehicle.isNotEmpty && vehicleId != null && vehicle != vehicleId) {
      return null;
    }
    if (item.id.contains('_anomaly_')) {
      final level = payload['level']?.toString();
      if (level != 'warning' && level != 'alarm') return null;
      // Short, so the bubble fits a small phone at large text; the numbers
      // are on the Giám sát sạc screen and in the inbox.
      final about = _about[payload['kind']?.toString()];
      final what = level == 'alarm' ? 'báo động' : 'cảnh báo';
      return EventSuggestion(
        id: item.id,
        text:
            'Giám sát sạc vừa có $what${about == null ? '' : ' về $about'}. '
            'Bạn muốn xem chi tiết không?',
        mood: BatteryBotMood.worried,
        screen: 'charge_monitor',
        rank: level == 'alarm' ? 0 : 1,
      );
    }
    final state = payload['state']?.toString() ?? '';
    final session = payload['sessionId']?.toString() ?? '';
    if (!item.id.contains('_sc_') || state.isEmpty || session.isEmpty) {
      return null;
    }
    if (state == 'cancelled' || charging) return null;
    final energy = payload['energyWh'];
    if (energy is num && energy < minEnergyWh) return null;
    return EventSuggestion(
      id: item.id,
      text: '${_sentence(item.title)} Bạn muốn xem lại phiên sạc này không?',
      mood: state == 'completed'
          ? BatteryBotMood.celebrating
          : BatteryBotMood.worried,
      screen: 'session_detail',
      sessionId: session,
      rank: 2,
    );
  }

  /// A milestone due by km or by its appointment (QA 154: with [now]).
  /// Without an ODO only the appointment counts, like the server's
  /// `care_tools.urgency` (`web/tests/fixtures/maintenance_vectors.json`).
  static EventSuggestion? fromMilestone(
    MaintenanceTaskModel task, {
    required int? odoKm,
    required DateTime now,
  }) {
    final id = task.taskId;
    if (id == null || task.isCompleted) return null;
    final days = task.daysUntilScheduled(now);
    final MaintenanceUrgency urgency;
    if (odoKm != null) {
      urgency = task.urgency(odoKm, now: now);
    } else if (days != null && days < 0) {
      urgency = MaintenanceUrgency.overdue;
    } else if (days != null && days <= MaintenanceTaskModel.dueSoonDays) {
      urgency = MaintenanceUrgency.dueSoon;
    } else {
      urgency = MaintenanceUrgency.upcoming;
    }
    if (urgency != MaintenanceUrgency.overdue &&
        urgency != MaintenanceUrgency.dueSoon) {
      return null;
    }
    final title = task.title.trim();
    final name = title.isEmpty || title.length > maxTitle
        ? 'Một mốc bảo dưỡng'
        : 'Mốc "$title"';
    final left = odoKm == null ? null : task.remainingKm(odoKm);
    final byKm =
        left != null &&
        (urgency == MaintenanceUrgency.overdue
            ? left <= 0
            : left <= MaintenanceTaskModel.dueSoonKm);
    final String detail;
    if (byKm) {
      detail = left <= 0
          ? 'quá ${groupThousands(-left)} km'
          : 'còn ${groupThousands(left)} km';
    } else if (days == 0) {
      detail = 'hẹn hôm nay';
    } else {
      final date = task.scheduledDate!.toLocal();
      detail =
          'hẹn ngày ${date.day.toString().padLeft(2, '0')}/'
          '${date.month.toString().padLeft(2, '0')}';
    }
    final overdue = urgency == MaintenanceUrgency.overdue;
    return EventSuggestion(
      id: 'mt:$id:${urgency.name}',
      text:
          '$name ${overdue ? 'đã quá hạn' : 'sắp đến hạn'} ($detail). '
          'Bạn muốn mở Bảo dưỡng không?',
      mood: overdue ? BatteryBotMood.worried : BatteryBotMood.idle,
      screen: 'maintenance',
      rank: overdue ? 3 : 4,
    );
  }

  static String _sentence(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';
    return RegExp(r'[.!?]$').hasMatch(trimmed) ? trimmed : '$trimmed.';
  }
}

/// The events Pinova Bot already told on this phone, per account: each is
/// said once. Kept on the phone only (like the chat, QA 163).
class EventSuggestionLog {
  EventSuggestionLog(this.uid);

  final String uid;

  /// The newest ids kept; older events are no longer news anyway.
  static const keep = 200;

  String get _key => 'assistant.events.told.v1.${Uri.encodeComponent(uid)}';

  Future<Set<String>> told() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getStringList(_key) ?? const <String>[]).toSet();
    } on Object {
      return const {};
    }
  }

  Future<void> add(String id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ids = [
        ...?prefs.getStringList(_key)?.where((item) => item != id),
        id,
      ];
      await prefs.setStringList(
        _key,
        ids.length > keep ? ids.sublist(ids.length - keep) : ids,
      );
    } on Object {
      // Not saved: at worst the event is told once more.
    }
  }
}

/// Tells one event bubble when Pinova Bot may speak (QA 172 GĐ4): never on
/// the Sạc pin tab (QA 129, 163), never over another bubble, 30 minutes
/// after any bubble, and within the proactive limit of 1 every 30 minutes
/// and 5 a day ([SuggestionService], shared with the chat's suggestion
/// card). No charge-related event while the vehicle charges (QA 149).
class EventBubbles {
  EventBubbles({
    required this.coordinator,
    required this.limiter,
    required this.log,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final AssistantContextCoordinator coordinator;
  final SuggestionService limiter;
  final EventSuggestionLog log;
  final DateTime Function() _clock;

  static const afterOtherBubble = Duration(minutes: 30);
  static const showFor = Duration(seconds: 10);

  bool _busy = false;

  Future<EventSuggestion?> tell({
    required int Function() currentTab,
    required bool charging,
    String? vehicleId,
    int? odoKm,
    List<UserNotification> inbox = const [],
    List<MaintenanceTaskModel> tasks = const [],
  }) async {
    if (_busy) return null;
    _busy = true;
    try {
      bool quiet() {
        final last = coordinator.lastBubbleAt;
        return currentTab() == AppTab.charge ||
            coordinator.isBubbleVisible ||
            (last != null && _clock().difference(last) < afterOtherBubble);
      }

      if (quiet()) return null;
      final event = EventSuggestions.pick(
        now: _clock(),
        told: await log.told(),
        charging: charging,
        vehicleId: vehicleId,
        odoKm: odoKm,
        inbox: inbox,
        tasks: tasks,
      );
      if (event == null || !await limiter.canShowProactiveBubble()) {
        return null;
      }
      if (quiet()) return null; // the tab or a bubble changed meanwhile
      await log.add(event.id);
      await limiter.recordSuggestionShown();
      coordinator.showBubble(
        event.text,
        mood: event.mood,
        duration: showFor,
        screen: event.screen,
        sessionId: event.sessionId,
      );
      return event;
    } finally {
      _busy = false;
    }
  }
}
