import '../../core/services/pinova_api.dart';

/// QA 167: one anomaly the server saw while charging (charge_anomaly.py).
/// The message is built on the server from measured numbers only.
class ChargeAnomalyEvent {
  const ChargeAnomalyEvent({
    required this.kind,
    required this.level,
    required this.message,
    this.observed,
    this.expected,
    this.shadow = false,
    this.action = 'none',
    this.startedAt,
  });

  final String kind;

  /// info | warning | alarm.
  final String level;
  final String message;
  final double? observed;
  final double? expected;

  /// Recorded while the method is still being checked: never shown as a
  /// warning to owners (develop mode lists it).
  final bool shadow;

  /// none | notified | cut.
  final String action;
  final DateTime? startedAt;

  bool get isAlarm => level == 'alarm';
  bool get isLive => !shadow && (level == 'warning' || level == 'alarm');
  bool get cut => action == 'cut';

  /// A cut for power or energy can mean a new charger or a second battery.
  bool get offersRelearn =>
      cut && (kind == 'power_high' || kind == 'energy_excess');

  factory ChargeAnomalyEvent.fromJson(Map<String, dynamic> json) {
    final started = (json['startedAt'] as num?)?.toDouble();
    return ChargeAnomalyEvent(
      kind: json['kind']?.toString() ?? '',
      level: json['level']?.toString() ?? 'info',
      message: json['message']?.toString() ?? '',
      observed: (json['observed'] as num?)?.toDouble(),
      expected: (json['expected'] as num?)?.toDouble(),
      shadow: json['shadow'] == true,
      action: json['action']?.toString() ?? 'none',
      startedAt: started == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((started * 1000).round()),
    );
  }

  static List<ChargeAnomalyEvent> listFrom(Object? value) =>
      ((value as List?) ?? const [])
          .whereType<Map>()
          .map((e) => ChargeAnomalyEvent.fromJson(Map<String, dynamic>.from(e)))
          .toList();

  /// Worst live event, alarms first; null when nothing to tell the owner.
  static ChargeAnomalyEvent? worst(Iterable<ChargeAnomalyEvent> events) {
    ChargeAnomalyEvent? best;
    for (final event in events.where((e) => e.isLive)) {
      if (best == null || (event.isAlarm && !best.isAlarm)) best = event;
    }
    return best;
  }
}

class ChargePhase {
  const ChargePhase({
    required this.phase,
    required this.start,
    required this.minutes,
    this.energyWh,
  });

  final String phase;
  final DateTime start;
  final double minutes;
  final double? energyWh;

  String get label => switch (phase) {
    'startup' => 'Khởi động',
    'steady' => 'Sạc ổn định',
    'taper' => 'Sạc chậm dần',
    'standby' => 'Đầy, bộ sạc chờ',
    'idle' => 'Xe ngừng nhận điện',
    'gap' => 'Mất số đo',
    _ => 'Khác',
  };

  factory ChargePhase.fromJson(Map<String, dynamic> json) => ChargePhase(
    phase: json['phase']?.toString() ?? '',
    start: DateTime.fromMillisecondsSinceEpoch(
      (((json['start'] as num?) ?? 0) * 1000).round(),
    ),
    minutes: (json['minutes'] as num?)?.toDouble() ?? 0,
    energyWh: (json['energyWh'] as num?)?.toDouble(),
  );
}

/// GET `/api/smart-charging/sessions/{id}/report`. Events for every plan;
/// phases and the score only when [full] (Pro/Ultra).
class ChargeReport {
  const ChargeReport({
    required this.level,
    required this.events,
    required this.full,
    this.phases = const [],
    this.components = const {},
    this.score,
    this.label,
    this.shadow = false,
  });

  final String level;
  final List<ChargeAnomalyEvent> events;
  final bool full;
  final List<ChargePhase> phases;

  /// normal, habits, efficiency, monitoring: 0–100 or null (no number).
  final Map<String, double?> components;
  final int? score;
  final String? label;
  final bool shadow;

  static const componentLabels = {
    'normal': 'Bình thường, an toàn',
    'habits': 'Thói quen tốt cho pin',
    'efficiency': 'Hiệu suất điện',
    'monitoring': 'Chất lượng giám sát',
  };

  factory ChargeReport.fromMap(Map<String, dynamic> json) {
    final score = json['score'] is Map
        ? Map<String, dynamic>.from(json['score'] as Map)
        : const <String, dynamic>{};
    final parts = json['components'] is Map
        ? Map<String, dynamic>.from(json['components'] as Map)
        : const <String, dynamic>{};
    return ChargeReport(
      level: json['level']?.toString() ?? 'normal',
      events: ChargeAnomalyEvent.listFrom(json['events']),
      full: json['full'] == true,
      phases: ((json['phases'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => ChargePhase.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      components: {
        for (final key in componentLabels.keys)
          key: (parts[key] as num?)?.toDouble(),
      },
      score: (score['score'] as num?)?.round(),
      label: score['label']?.toString(),
      shadow: json['shadow'] == true,
    );
  }

  static Future<ChargeReport> fetch(
    String sessionId,
  ) async => ChargeReport.fromMap(
    await PinovaApi().get(
      '/api/smart-charging/sessions/${Uri.encodeComponent(sessionId)}/report',
    ),
  );

  /// "Tôi đã đổi bộ sạc / thêm pin": the vehicle learns its normal again.
  static Future<void> relearn(
    String vehicleId,
    String reason,
  ) => PinovaApi().post(
    '/api/learning/${Uri.encodeComponent(vehicleId)}/charge-reference/reset',
    {'reason': reason},
  );
}
