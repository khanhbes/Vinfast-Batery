import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../smart_charging/shelly_needed.dart';
import '../smart_charging/night_nudge.dart';
import '../utilities/utility_tile_cache.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/pinova_api.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/utils/number_text.dart';
import '../../core/theme/plan_style.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/widgets/luxe_skeleton.dart';
import '../../core/widgets/luxe_settings.dart';
import '../../data/models/entitlement.dart';
import '../../data/services/charge_estimator.dart';
import '../../data/services/notification_service.dart';
import '../premium/premium_gate.dart';
import '../smart_charging/night_charging_screen.dart';

/// The server's "Đánh giá tổng quát" (QA 140): charging habits of the last
/// 60 days, a score with comments built only from those numbers, charts
/// and a suggested schedule.
@immutable
class ChargeAssessment {
  const ChargeAssessment({
    required this.sessions,
    required this.enough,
    required this.minSessions,
    required this.full,
    this.score,
    this.grade,
    this.stats = const {},
    this.comments = const [],
    this.suggestions = const [],
    this.weekdayHour,
    this.startPct = const [],
    this.endPct = const [],
    this.weeklyKWh = const [],
    this.schedule,
  });

  final int sessions;
  final bool enough;
  final int minSessions;

  /// Charts, every comment and the schedule (Pro and Ultra).
  final bool full;
  final int? score;
  final String? grade;
  final Map<String, dynamic> stats;

  /// [stat] names the figure a comment is about (QA 170), when it is one.
  final List<({String level, String text, String? stat})> comments;
  final List<String> suggestions;
  final List<List<int>>? weekdayHour;
  final List<int> startPct;
  final List<int> endPct;
  final List<({String week, double kWh})> weeklyKWh;
  final ChargeSchedule? schedule;

  factory ChargeAssessment.fromMap(Map<String, dynamic> m) {
    List<int> ints(Object? v) => [
      for (final x in (v as List? ?? const [])) (x as num).toInt(),
    ];
    final charts = m['charts'] is Map
        ? Map<String, dynamic>.from(m['charts'] as Map)
        : null;
    final heat = charts?['weekdayHour'];
    return ChargeAssessment(
      sessions: (m['sessions'] as num?)?.toInt() ?? 0,
      enough: m['enough'] == true,
      minSessions: (m['minSessions'] as num?)?.toInt() ?? 3,
      full: m['full'] != false,
      score: (m['score'] as num?)?.toInt(),
      grade: m['grade'] as String?,
      stats: m['stats'] is Map
          ? Map<String, dynamic>.from(m['stats'] as Map)
          : const {},
      comments: [
        for (final c in (m['comments'] as List? ?? const []))
          if (c is Map)
            (
              level: c['level']?.toString() ?? 'info',
              text: c['text']?.toString() ?? '',
              stat: c['stat']?.toString(),
            ),
      ],
      suggestions: [
        for (final s in (m['suggestions'] as List? ?? const [])) s.toString(),
      ],
      weekdayHour: heat is List ? [for (final row in heat) ints(row)] : null,
      startPct: ints(charts?['startPct']),
      endPct: ints(charts?['endPct']),
      weeklyKWh: [
        for (final w in (charts?['weeklyKWh'] as List? ?? const []))
          if (w is Map)
            (
              week: w['week']?.toString() ?? '',
              kWh: (w['kWh'] as num?)?.toDouble() ?? 0,
            ),
      ],
      schedule: m['schedule'] is Map
          ? ChargeSchedule.fromMap(Map<String, dynamic>.from(m['schedule']))
          : null,
    );
  }
}

@immutable
class ChargeSchedule {
  const ChargeSchedule({
    required this.startHour,
    required this.weekdays,
    required this.typicalStartPct,
    required this.targetPct,
    this.estimatedMinutes,
  });

  final int startHour;

  /// 0 = Monday … 6 = Sunday.
  final List<int> weekdays;
  final int typicalStartPct;
  final int targetPct;
  final int? estimatedMinutes;

  factory ChargeSchedule.fromMap(Map<String, dynamic> m) => ChargeSchedule(
    startHour: (m['startHour'] as num?)?.toInt() ?? 21,
    weekdays: [
      for (final d in (m['weekdays'] as List? ?? const [])) (d as num).toInt(),
    ],
    typicalStartPct: (m['typicalStartPct'] as num?)?.toInt() ?? 30,
    targetPct: (m['targetPct'] as num?)?.toInt() ?? 85,
    estimatedMinutes: (m['estimatedMinutes'] as num?)?.toInt(),
  );
}

final chargeAssessmentProvider = FutureProvider.autoDispose
    .family<ChargeAssessment, String>((ref, vehicleId) async {
      final data = await PinovaApi().get(
        '/api/learning/${Uri.encodeComponent(vehicleId)}/assessment',
      );
      final assessment = ChargeAssessment.fromMap(data);
      // QA 171 C4: the Tiện ích tile's line, from what this load found.
      try {
        await UtilityTileCache.write(
          vehicleId,
          UtilityTileCache.habits,
          assessment.score == null
              ? null
              : 'Điểm ${assessment.score} · ${assessment.sessions} lần sạc',
        );
      } on Object {
        // The line is a courtesy.
      }
      return assessment;
    });

const _weekdayShort = ['T2', 'T3', 'T4', 'T5', 'T6', 'T7', 'CN'];

/// Thói quen sạc (QA 140): every plan sees the score and the main comment;
/// Pro and Ultra also get the charts, every comment and the schedule.
class ChargeHabitsScreen extends ConsumerWidget {
  const ChargeHabitsScreen({super.key, required this.vehicleId});
  final String vehicleId;

  static Future<void> open(BuildContext context, String vehicleId) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ChargeHabitsScreen(vehicleId: vehicleId),
        ),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(chargeAssessmentProvider(vehicleId));
    return LuxeScaffold(
      title: 'Thói quen sạc',
      body: RefreshIndicator(
        color: context.planAccent,
        onRefresh: () =>
            ref.refresh(chargeAssessmentProvider(vehicleId).future),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
          children: [
            // QA 170 R-03: one list item held the whole page, so
            // TalkBack read it as one block; each line and button
            // is its own stop now.
            Semantics(
              container: true,
              explicitChildNodes: true,
              child: async.when(
                loading: () =>
                    const LuxeSkeleton.list(label: 'Đang tải thói quen sạc'),
                error: (error, _) => LuxeNotice(
                  icon: Icons.cloud_off_rounded,
                  color: LuxeColors.champagne,
                  message: error is PinovaApiException && error.notDeployed
                      ? 'Máy chủ chưa cập nhật tính năng này.'
                      : error is PinovaApiException && error.message != null
                      ? error.message!
                      : 'Chưa tải được đánh giá. Kéo xuống để thử lại.',
                ),
                data: (a) => _Body(assessment: a, vehicleId: vehicleId),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Body extends StatelessWidget {
  const _Body({required this.assessment, required this.vehicleId});
  final ChargeAssessment assessment;
  final String vehicleId;

  @override
  Widget build(BuildContext context) {
    final body = _content(context);
    // Device check 26/11: with no plug and no charge the page stacked an
    // empty score, "cần ít nhất 3 lần sạc" and the plug line; the plug is
    // what is missing, so that line alone (like Giám sát sạc).
    if (assessment.sessions == 0) {
      return ShellyNeeded(
        what: 'Thói quen sạc',
        preview: ShellySamplePreview(
          key: const ValueKey('shelly-preview-habits'),
          child: _habitsSample(),
        ),
        child: body,
      );
    }
    return body;
  }

  /// Fixed sample figures for the preview (QA 171 C3); no network.
  static Widget _habitsSample() {
    final sample = ChargeAssessment.fromMap({
      'sessions': 12,
      'enough': true,
      'minSessions': 3,
      'full': true,
      'score': 82,
      'grade': 'good',
    });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ScoreCard(assessment: sample),
        const LuxeSectionLabel('GIỜ CẮM SẠC THEO THỨ'),
        _Heatmap(
          rows: [
            for (var d = 0; d < 7; d++)
              [
                for (var h = 0; h < 24; h++)
                  (h == 21 || h == 22) && d != 5 ? 2 : 0,
              ],
          ],
        ),
      ],
    );
  }

  Widget _content(BuildContext context) {
    final a = assessment;
    final stats = a.stats;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LuxeReveal(child: _ScoreCard(assessment: a)),
        if (!a.enough) ...[
          const SizedBox(height: 12),
          LuxeNotice(
            message:
                '${chargesNeeded(a.minSessions, a.sessions)}. Sau mỗi lần sạc, '
                'nhập % trên đồng hồ xe để kết quả chính xác hơn.',
          ),
          // QA 170 R-12: the charges come through the Shelly plug.
          if (a.sessions > 0) ...[
            const SizedBox(height: 10),
            const ShellyNeeded(what: 'Thói quen sạc'),
          ],
        ],
        if (a.comments.isNotEmpty) ...[
          const LuxeSectionLabel('NHẬN XÉT'),
          for (final c in a.comments) _Comment(level: c.level, text: c.text),
        ],
        if (a.suggestions.isNotEmpty) ...[
          const LuxeSectionLabel('NÊN ĐỔI'),
          for (final s in a.suggestions) _Comment(level: 'tip', text: s),
        ],
        if (stats.isNotEmpty) ...[
          const LuxeSectionLabel('60 NGÀY QUA'),
          _StatsGrid(
            stats: stats,
            // QA 170: the figures the server warns about stand out; the
            // rest step back (8 tiles of one weight hid the worrying one).
            flagged: {
              for (final c in a.comments)
                if (c.level == 'warn' && c.stat != null) c.stat!,
            },
          ),
        ],
        if (!a.full && a.enough) ...[
          const SizedBox(height: 16),
          PremiumLocked(
            feature: PremiumFeature.batteryHealth,
            child: const LuxeNotice(
              icon: Icons.insights_rounded,
              message:
                  'Biểu đồ giờ sạc, mọi nhận xét và lịch sạc gợi ý theo thói '
                  'quen của bạn.',
            ),
          ),
        ],
        if (a.full && a.weekdayHour != null) ...[
          const LuxeSectionLabel('GIỜ CẮM SẠC THEO THỨ'),
          _Heatmap(rows: a.weekdayHour!),
          const LuxeSectionLabel('% LÚC CẮM VÀ LÚC RÚT'),
          _Histogram(start: a.startPct, end: a.endPct),
          if (a.weeklyKWh.isNotEmpty) ...[
            const LuxeSectionLabel('ĐIỆN NẠP MỖI TUẦN (kWh)'),
            _WeeklyBars(weeks: a.weeklyKWh),
          ],
        ],
        if (a.full && a.schedule != null) ...[
          const LuxeSectionLabel('LỊCH SẠC GỢI Ý'),
          _ScheduleCard(schedule: a.schedule!, vehicleId: vehicleId),
        ],
      ],
    );
  }
}

class _ScoreCard extends StatelessWidget {
  const _ScoreCard({required this.assessment});
  final ChargeAssessment assessment;

  @override
  Widget build(BuildContext context) {
    final score = assessment.score;
    final (label, color) = switch (assessment.grade) {
      'good' => ('Tốt cho pin', context.planAccent),
      'fair' => ('Khá, còn cải thiện được', LuxeColors.champagne),
      'poor' => ('Cần thay đổi', LuxeColors.danger),
      _ => ('Chưa đủ dữ liệu', LuxeColors.muted),
    };
    return LuxeGlass(
      child: Row(
        children: [
          LuxeRing(
            value: (score ?? 0) / 100,
            size: 92,
            stroke: 7,
            color: color,
            semanticLabel: score == null ? null : 'Điểm $score trên 100',
            child: Text(
              score == null ? '—' : '$score',
              style: const TextStyle(
                color: LuxeColors.text,
                fontSize: 28,
                fontWeight: FontWeight.w300,
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('ĐÁNH GIÁ TỔNG QUÁT', style: LuxeText.eyebrow),
                const SizedBox(height: 6),
                Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  assessment.sessions == 0
                      ? 'Chưa có lần sạc nào trong 60 ngày'
                      : '${assessment.sessions} lần sạc trong 60 ngày · ước tính',
                  style: LuxeText.caption,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Comment extends StatelessWidget {
  const _Comment({required this.level, required this.text});
  final String level;
  final String text;

  @override
  Widget build(BuildContext context) {
    final (icon, color) = switch (level) {
      'good' => (Icons.thumb_up_alt_rounded, context.planAccent),
      'warn' => (Icons.warning_amber_rounded, LuxeColors.champagne),
      'tip' => (Icons.tips_and_updates_rounded, context.planAccent),
      _ => (Icons.info_rounded, LuxeColors.steel),
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 19, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: LuxeColors.text,
                fontSize: 14,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatsGrid extends StatelessWidget {
  const _StatsGrid({required this.stats, this.flagged = const {}});
  final Map<String, dynamic> stats;

  /// Keys of [stats] a warning is about.
  final Set<String> flagged;

  String _pct(Object? share) =>
      share is num ? '${(share * 100).round()}%' : '—';

  @override
  Widget build(BuildContext context) {
    final all = <(String, String, String)>[
      (
        'perWeek',
        'Lần mỗi tuần (từ lần sạc đầu)',
        '${stats['perWeek'] ?? '—'}',
      ),
      (
        'avgStartPct',
        '% lúc cắm (trung bình)',
        '${stats['avgStartPct'] ?? '—'}%',
      ),
      ('avgEndPct', '% lúc rút (trung bình)', '${stats['avgEndPct'] ?? '—'}%'),
      ('fullShare', 'Sạc gần đầy', _pct(stats['fullShare'])),
      ('lowStartShare', 'Cắm khi dưới 15%', _pct(stats['lowStartShare'])),
      (
        'equivalentCycles',
        'Chu kỳ tương đương',
        '${stats['equivalentCycles'] ?? '—'}',
      ),
      (
        'kWh',
        'Điện đã nạp',
        stats['kWh'] is num
            ? '${formatKwh((stats['kWh'] as num).toDouble())} kWh'
            : '—',
      ),
      ('nightShare', 'Sạc ban đêm', _pct(stats['nightShare'])),
    ];
    // The flagged ones first, in their order.
    final tiles = [
      for (final t in all)
        if (flagged.contains(t.$1)) t,
      for (final t in all)
        if (!flagged.contains(t.$1)) t,
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final big = MediaQuery.textScalerOf(context).scale(14) > 20;
        final columns = big || box.maxWidth < 300 ? 1 : 2;
        final w = (box.maxWidth - 10 * (columns - 1)) / columns;
        Widget tile((String, String, String) t) {
          final (key, label, value) = t;
          return SizedBox(
            key: ValueKey('habits-stat-$key'),
            width: w,
            child: LuxeGlass(
              quiet: !flagged.contains(key),
              radius: 16,
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // QA 141: two label lines on every tile in two
                  // columns, so a row keeps one height when one wraps.
                  Text(
                    columns > 1 ? '$label\n' : label,
                    maxLines: columns > 1 ? 2 : null,
                    style: LuxeText.caption,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    value,
                    style: TextStyle(
                      color: flagged.contains(key)
                          ? LuxeColors.champagne
                          : LuxeColors.text,
                      fontSize: 19,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (flagged.contains(key))
                    Text(
                      'Cần chú ý',
                      style: LuxeText.caption.copyWith(
                        color: LuxeColors.champagne,
                      ),
                    ),
                ],
              ),
            ),
          );
        }

        // QA 171 C11: the tiles of a row are as tall as the taller one.
        final rows = <Widget>[];
        for (var i = 0; i < tiles.length; i += columns) {
          final row = tiles.sublist(i, math.min(i + columns, tiles.length));
          rows.add(
            columns == 1
                ? tile(row.first)
                : IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var j = 0; j < row.length; j++) ...[
                          if (j > 0) const SizedBox(width: 10),
                          tile(row[j]),
                        ],
                      ],
                    ),
                  ),
          );
        }
        return Column(
          children: [
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              rows[i],
            ],
          ],
        );
      },
    );
  }
}

/// Weekday × hour: how often a charge started there.
class _Heatmap extends StatelessWidget {
  const _Heatmap({required this.rows});
  final List<List<int>> rows;

  @override
  Widget build(BuildContext context) {
    final most = rows
        .expand((r) => r)
        .fold<int>(0, (a, b) => b > a ? b : a)
        .clamp(1, 1 << 30);
    final accent = context.planAccent;
    return Semantics(
      label: 'Biểu đồ giờ bắt đầu sạc theo thứ trong tuần',
      child: LuxeGlass(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
        child: Column(
          children: [
            for (var d = 0; d < 7 && d < rows.length; d++)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Row(
                  children: [
                    SizedBox(
                      width: 26,
                      child: Text(_weekdayShort[d], style: LuxeText.caption),
                    ),
                    for (var h = 0; h < 24 && h < rows[d].length; h++)
                      Expanded(
                        child: Container(
                          height: 14,
                          margin: const EdgeInsets.symmetric(horizontal: 0.5),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(2),
                            color: rows[d][h] == 0
                                ? const Color(0x0DFFFFFF)
                                : accent.withValues(
                                    alpha: 0.25 + 0.75 * rows[d][h] / most,
                                  ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 4),
            const Row(
              children: [
                SizedBox(width: 26),
                Expanded(child: Text('0 h', style: LuxeText.caption)),
                Expanded(
                  child: Text(
                    '12 h',
                    textAlign: TextAlign.center,
                    style: LuxeText.caption,
                  ),
                ),
                Expanded(
                  child: Text(
                    '23 h',
                    textAlign: TextAlign.end,
                    style: LuxeText.caption,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Start % (platinum) and end % (accent) in 10 % bins.
class _Histogram extends StatelessWidget {
  const _Histogram({required this.start, required this.end});
  final List<int> start;
  final List<int> end;

  @override
  Widget build(BuildContext context) {
    final most = [...start, ...end].fold<int>(1, (a, b) => b > a ? b : a);
    final accent = context.planAccent;
    Widget bar(int value, Color color) => Expanded(
      child: Container(
        height: 4 + 76 * value / most,
        margin: const EdgeInsets.symmetric(horizontal: 1),
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    );
    return Semantics(
      label: 'Phân bố mức pin lúc cắm sạc và lúc rút',
      child: LuxeGlass(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
        child: Column(
          children: [
            SizedBox(
              height: 84,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < 10; i++)
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          bar(
                            i < start.length ? start[i] : 0,
                            LuxeColors.platinumMid,
                          ),
                          bar(i < end.length ? end[i] : 0, accent),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                const Expanded(child: Text('0%', style: LuxeText.caption)),
                const Expanded(
                  child: Text(
                    '50%',
                    textAlign: TextAlign.center,
                    style: LuxeText.caption,
                  ),
                ),
                const Expanded(
                  child: Text(
                    '100%',
                    textAlign: TextAlign.end,
                    style: LuxeText.caption,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 16,
              runSpacing: 4,
              children: [
                _Legend(color: LuxeColors.platinumMid, label: 'lúc cắm'),
                _Legend(color: accent, label: 'lúc rút'),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Legend extends StatelessWidget {
  const _Legend({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(2),
        ),
      ),
      const SizedBox(width: 6),
      Text(label, style: LuxeText.caption),
    ],
  );
}

class _WeeklyBars extends StatelessWidget {
  const _WeeklyBars({required this.weeks});
  final List<({String week, double kWh})> weeks;

  /// QA 141: weeks without a charge as 0, so 7/9 → 12/10 does not read as
  /// consecutive weeks. At most the last 9 weeks.
  static List<({String week, double kWh})> filled(
    List<({String week, double kWh})> weeks,
  ) {
    final byDay = <DateTime, double>{};
    for (final w in weeks) {
      final d = DateTime.tryParse(w.week);
      if (d == null) return weeks;
      byDay[DateTime.utc(d.year, d.month, d.day)] = w.kWh;
    }
    if (byDay.isEmpty) return weeks;
    final days = byDay.keys.toList()..sort();
    String iso(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';
    final out = <({String week, double kWh})>[
      for (
        var d = days.first;
        !d.isAfter(days.last);
        d = d.add(const Duration(days: 7))
      )
        (week: iso(d), kWh: byDay[d] ?? 0),
    ];
    return out.length > 9 ? out.sublist(out.length - 9) : out;
  }

  @override
  Widget build(BuildContext context) {
    final weeks = filled(this.weeks);
    final most = weeks.fold<double>(0.01, (a, w) => w.kWh > a ? w.kWh : a);
    final accent = context.planAccent;
    // Two caption lines grow with the text size; the bars keep 76 dp.
    final line = MediaQuery.textScalerOf(context).scale(11) * 1.6;
    return LuxeGlass(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
      child: SizedBox(
        height: 84 + 2 * line + 10,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (final w in weeks)
              Expanded(
                child: Semantics(
                  label:
                      'Tuần từ ${_day(w.week)}: ${w.kWh.toStringAsFixed(2)} kWh',
                  excludeSemantics: true,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      FittedBox(
                        child: Text(
                          w.kWh == 0 ? '0' : formatKwh(w.kWh),
                          style: LuxeText.caption,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Container(
                        height: 6 + 70 * w.kWh / most,
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          color: accent,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                      const SizedBox(height: 4),
                      FittedBox(
                        child: Text(_day(w.week), style: LuxeText.caption),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  static String _day(String iso) {
    final d = DateTime.tryParse(iso);
    return d == null ? iso : '${d.day}/${d.month}';
  }
}

/// When the owner usually plugs in and a battery-friendly plan for it. The
/// owner applies it: a daily reminder, or (Ultra) a night charging plan,
/// which still asks for the ON-style confirmation there.
class _ScheduleCard extends ConsumerStatefulWidget {
  const _ScheduleCard({required this.schedule, required this.vehicleId});
  final ChargeSchedule schedule;
  final String vehicleId;

  @override
  ConsumerState<_ScheduleCard> createState() => _ScheduleCardState();
}

class _ScheduleCardState extends ConsumerState<_ScheduleCard> {
  /// QA 171 A4: the reminder that is on now, null when none.
  ChargeHabitReminder? _active;

  @override
  void initState() {
    super.initState();
    _loadActive();
  }

  Future<void> _loadActive() async {
    ChargeHabitReminder? active;
    try {
      active = await NotificationService().activeChargeHabitReminder();
    } catch (_) {}
    if (mounted) setState(() => _active = active);
  }

  Future<void> _switchOff() async {
    try {
      await NotificationService().cancelChargeHabitReminder();
    } catch (_) {
      AppPopup.showMessage('Chưa tắt được nhắc. Thử lại sau.');
      return;
    }
    if (!mounted) return;
    setState(() => _active = null);
    AppPopup.showMessage('Đã tắt nhắc sạc.');
  }

  @override
  Widget build(BuildContext context) {
    final schedule = widget.schedule;
    final vehicleId = widget.vehicleId;
    final s = schedule;
    final at = TimeOfDay(hour: s.startHour, minute: 0);
    final clock = '${s.startHour.toString().padLeft(2, '0')}:00';
    final everyDay = s.weekdays.length >= 7 || s.weekdays.isEmpty;
    final days = everyDay
        ? 'mọi ngày'
        : s.weekdays.map((d) => _weekdayShort[d]).join(', ');
    // QA 141: the reminder follows the usual days ("hằng ngày" was wrong).
    String whenOf(List<int> weekdays) =>
        weekdays.length >= 7 || weekdays.isEmpty
        ? 'hằng ngày'
        : 'mỗi ${weekdays.map((d) => _weekdayShort[d]).join(', ')}';
    final when = whenOf(s.weekdays);
    final active = _active;
    final length = s.estimatedMinutes == null
        ? null
        : formatChargeDuration(Duration(minutes: s.estimatedMinutes!));
    return LuxeGlass(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Bạn thường cắm sạc khoảng $clock ($days), pin khoảng '
            '${s.typicalStartPct}%.',
            style: const TextStyle(
              color: LuxeColors.text,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Gợi ý: dừng ở ${s.targetPct}%'
            '${length == null ? '' : ', sạc khoảng $length'}. Dừng trước 100% '
            'giúp pin bền hơn.',
            style: LuxeText.caption,
          ),
          const SizedBox(height: 14),
          if (active != null) ...[
            Text(
              'Đang nhắc lúc '
              '${active.hour.toString().padLeft(2, '0')}:'
              '${active.minute.toString().padLeft(2, '0')} '
              '${whenOf(active.weekdays)}',
              key: const ValueKey('habits-remind-active'),
              style: const TextStyle(
                color: LuxeColors.text,
                fontSize: 14,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('habits-remind-off'),
              onPressed: _switchOff,
              child: const _ButtonLabel(
                icon: Icons.alarm_off_rounded,
                text: 'Tắt nhắc',
              ),
            ),
          ] else
            OutlinedButton(
              key: const ValueKey('habits-remind'),
              onPressed: () async {
                final ok = await NotificationService()
                    .scheduleChargeHabitReminder(
                      at,
                      targetPct: s.targetPct,
                      weekdays: s.weekdays,
                    );
                if (ok) await _loadActive();
                AppPopup.showMessage(
                  ok
                      ? 'Sẽ nhắc bạn sạc lúc $clock $when.'
                      : 'Hãy bật quyền thông báo cho Pinova để nhận nhắc.',
                );
              },
              child: _ButtonLabel(
                icon: Icons.alarm_rounded,
                text: 'Nhắc tôi lúc $clock $when',
              ),
            ),
          // QA 150: a daytime habit is not a night plan.
          if (NightNudge.isNightHour(s.startHour)) const SizedBox(height: 8),
          if (NightNudge.isNightHour(s.startHour))
            PremiumLocked(
              feature: PremiumFeature.nightCharging,
              tagAlignment: AlignmentDirectional.centerEnd,
              tagPadding: const EdgeInsetsDirectional.only(end: 8),
              child: FilledButton(
                key: const ValueKey('habits-apply-night'),
                onPressed: () {
                  final minutes = (s.estimatedMinutes ?? 180) + 20;
                  final wake = DateTime(
                    2000,
                    1,
                    1,
                    s.startHour,
                  ).add(Duration(minutes: minutes));
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => NightChargingScreen(
                        vehicleId: vehicleId,
                        initialTarget: s.targetPct.clamp(80, 90),
                        // QA 170 R-64: 23:57 rounds up to 00:00, not 23:00.
                        initialWake: TimeOfDay.fromDateTime(
                          wake.add(
                            Duration(minutes: (5 - wake.minute % 5) % 5),
                          ),
                        ),
                      ),
                    ),
                  );
                },
                child: const _ButtonLabel(
                  icon: Icons.nights_stay_rounded,
                  text: 'Áp dụng vào Sạc đêm',
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Icon and a label that wraps at large text (a button's own icon row
/// overflowed at 320 dp ×2).
class _ButtonLabel extends StatelessWidget {
  const _ButtonLabel({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 18),
        const SizedBox(width: 8),
        Flexible(child: Text(text, textAlign: TextAlign.center)),
      ],
    ),
  );
}
