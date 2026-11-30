import 'package:flutter/material.dart';
import '../smart_charging/shelly_needed.dart';
import '../utilities/utility_tile_cache.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/dev_view.dart';
import '../../core/services/pinova_api.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/theme/plan_style.dart';
import '../../core/utils/number_text.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/widgets/luxe_settings.dart';
import '../../core/widgets/luxe_skeleton.dart';
import '../../core/widgets/luxe_time_picker.dart';
import '../../data/models/charge_report.dart';
import '../../data/models/entitlement.dart';
import '../ai/widgets/active_charging_card_v2.dart' show ChargeAnomalyLine;
import '../ai/widgets/charge_process_section.dart';
import '../premium/premium_gate.dart';

/// QA 168 (owner's choice): Giám sát sạc. What the server watches while the
/// scooter charges: protection status, the vehicle's normal, recent events,
/// scores of recent charges (Pro/Ultra) and the owner's warning settings.
/// Alarms that cut and the hard limits are never adjustable.
class ChargeMonitorSettings {
  const ChargeMonitorSettings({
    this.warnings = true,
    this.sensitivity = 'balanced',
    this.kinds = const {},
    this.quietStart,
    this.quietEnd,
  });

  final bool warnings;
  final String sensitivity;
  final Map<String, bool> kinds;
  final String? quietStart;
  final String? quietEnd;

  static const kindLabels = {
    'power': 'Công suất lệch mức thường',
    'temperature': 'Ổ cắm nóng bất thường',
    'voltage': 'Điện áp ngoài vùng khuyến nghị',
    'unstable': 'Sạc chập chờn',
    'idle': 'Xe ngừng nhận điện giữa chừng',
    'energy': 'Sạc nhiều điện hơn dự kiến',
  };

  bool kind(String key) => kinds[key] != false;
  bool get hasQuiet => quietStart != null && quietEnd != null;

  factory ChargeMonitorSettings.fromMap(Map<String, dynamic> json) {
    final quiet = json['quietHours'] is Map
        ? Map<String, dynamic>.from(json['quietHours'] as Map)
        : null;
    final kinds = json['kinds'] is Map
        ? Map<String, dynamic>.from(json['kinds'] as Map)
        : const <String, dynamic>{};
    return ChargeMonitorSettings(
      warnings: json['warnings'] != false,
      sensitivity: json['sensitivity']?.toString() ?? 'balanced',
      kinds: {for (final k in kindLabels.keys) k: kinds[k] != false},
      quietStart: quiet?['start']?.toString(),
      quietEnd: quiet?['end']?.toString(),
    );
  }

  ChargeMonitorSettings copyWith({
    bool? warnings,
    String? sensitivity,
    Map<String, bool>? kinds,
    String? quietStart,
    String? quietEnd,
    bool clearQuiet = false,
  }) => ChargeMonitorSettings(
    warnings: warnings ?? this.warnings,
    sensitivity: sensitivity ?? this.sensitivity,
    kinds: kinds ?? this.kinds,
    quietStart: clearQuiet ? null : quietStart ?? this.quietStart,
    quietEnd: clearQuiet ? null : quietEnd ?? this.quietEnd,
  );

  Map<String, dynamic> toMap() => {
    'warnings': warnings,
    'sensitivity': sensitivity,
    'kinds': {for (final k in kindLabels.keys) k: kind(k)},
    'quietHours': hasQuiet ? {'start': quietStart, 'end': quietEnd} : null,
  };
}

class ChargeMonitorView {
  const ChargeMonitorView({
    required this.settings,
    required this.status,
    required this.reference,
    required this.events,
    required this.full,
    this.scores = const [],
    this.averageScore,
    this.averageComponents = const {},
  });

  final ChargeMonitorSettings settings;
  final Map<String, dynamic> status;
  final Map<String, dynamic> reference;
  final List<(String sessionId, DateTime? at, ChargeAnomalyEvent event)> events;
  final bool full;
  final List<(String sessionId, DateTime? at, int score, String label)> scores;
  final int? averageScore;
  final Map<String, double?> averageComponents;

  int get evaluated => (status['evaluated'] as num?)?.toInt() ?? 0;
  int get required => (status['required'] as num?)?.toInt() ?? 10;
  bool get learning => status['learning'] == true;
  bool get globalEnabled => status['globalEnabled'] == true;

  /// QA 170 R-56: "Cho phép AI học" is on (a missing flag is an older
  /// server: on). Off, the vehicle's normal level stops learning.
  bool get learningAllowed => status['learningAllowed'] != false;
  bool get warningsLive => status['warningsLive'] == true;
  bool get charging => status['charging'] == true;
  String? get activeLevel => status['activeLevel']?.toString();

  factory ChargeMonitorView.fromMap(Map<String, dynamic> json) {
    final scores = json['scores'] is Map
        ? Map<String, dynamic>.from(json['scores'] as Map)
        : const <String, dynamic>{};
    final parts = scores['components'] is Map
        ? Map<String, dynamic>.from(scores['components'] as Map)
        : const <String, dynamic>{};
    return ChargeMonitorView(
      settings: ChargeMonitorSettings.fromMap(
        json['settings'] is Map
            ? Map<String, dynamic>.from(json['settings'] as Map)
            : const {},
      ),
      status: json['status'] is Map
          ? Map<String, dynamic>.from(json['status'] as Map)
          : const {},
      reference: json['reference'] is Map
          ? Map<String, dynamic>.from(json['reference'] as Map)
          : const {},
      full: json['full'] == true,
      events: [
        for (final item
            in (json['events'] as List? ?? const []).whereType<Map>())
          (
            item['sessionId']?.toString() ?? '',
            DateTime.tryParse(item['at']?.toString() ?? '')?.toLocal(),
            ChargeAnomalyEvent.fromJson(Map<String, dynamic>.from(item)),
          ),
      ],
      scores: [
        for (final item
            in (scores['items'] as List? ?? const []).whereType<Map>())
          if (item['score'] is num)
            (
              item['sessionId']?.toString() ?? '',
              DateTime.tryParse(item['at']?.toString() ?? '')?.toLocal(),
              (item['score'] as num).round(),
              item['label']?.toString() ?? '',
            ),
      ],
      averageScore: (scores['average'] as num?)?.round(),
      averageComponents: {
        for (final key in ChargeReport.componentLabels.keys)
          key: (parts[key] as num?)?.toDouble(),
      },
    );
  }
}

String _monitorPath(String vehicleId) =>
    '/api/learning/${Uri.encodeComponent(vehicleId)}/charge-monitor';

final chargeMonitorProvider = FutureProvider.autoDispose
    .family<ChargeMonitorView, String>((ref, vehicleId) async {
      final view = ChargeMonitorView.fromMap(
        await PinovaApi().get(_monitorPath(vehicleId)),
      );
      // QA 171 C4: the Tiện ích tile's line, from what this load found.
      try {
        final average = view.scores.isEmpty
            ? null
            : (view.scores.fold<int>(0, (sum, item) => sum + item.$3) /
                      view.scores.length)
                  .round();
        await UtilityTileCache.write(
          vehicleId,
          UtilityTileCache.monitor,
          average == null ? null : 'Điểm trung bình $average',
        );
      } on Object {
        // The line is a courtesy.
      }
      return view;
    });

class ChargeMonitorScreen extends ConsumerWidget {
  const ChargeMonitorScreen({super.key, required this.vehicleId});

  final String vehicleId;

  static Future<void> open(BuildContext context, String vehicleId) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ChargeMonitorScreen(vehicleId: vehicleId),
        ),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(chargeMonitorProvider(vehicleId));
    return LuxeScaffold(
      title: 'Giám sát sạc',
      body: RefreshIndicator(
        color: context.planAccent,
        onRefresh: () => ref.refresh(chargeMonitorProvider(vehicleId).future),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 128),
          children: [
            // QA 170 R-03: one list item held the whole page, so
            // TalkBack read it as one block; each line and button
            // is its own stop now.
            Semantics(
              container: true,
              explicitChildNodes: true,
              child: async.when(
                loading: () =>
                    const LuxeSkeleton.list(label: 'Đang tải giám sát sạc'),
                error: (error, _) => LuxeNotice(
                  icon: Icons.cloud_off_rounded,
                  color: LuxeColors.champagne,
                  message: error is PinovaApiException && error.notDeployed
                      ? 'Máy chủ chưa cập nhật tính năng này.'
                      : 'Chưa tải được giám sát sạc. Kéo xuống để thử lại.',
                ),
                // QA 170 R-12: nothing to watch without a plug; one line
                // instead of seven switches.
                data: (view) => ShellyNeeded(
                  what: 'Giám sát sạc',
                  preview: ShellySamplePreview(
                    key: const ValueKey('shelly-preview-monitor'),
                    child: _monitorSample(),
                  ),
                  child: MonitorBody(view: view, vehicleId: vehicleId),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Fixed sample figures for the preview (QA 171 C3); no network.
Widget _monitorSample() {
  final scores = [
    for (final (i, score) in const [88, 91, 64, 83, 52, 79, 90, 86].indexed)
      ('sample-$i', null as DateTime?, score, 'Lần sạc'),
  ];
  final view = ChargeMonitorView(
    settings: const ChargeMonitorSettings(),
    status: const {
      'evaluated': 8,
      'required': 10,
      'learning': true,
      'globalEnabled': true,
    },
    reference: const {},
    events: const [],
    full: true,
    scores: scores,
    averageScore: 79,
  );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _StatusCard(view: view, settings: view.settings),
      _ScoresCard(view: view, onOpen: (_) {}),
    ],
  );
}

/// The screen's content; public for tests.
class MonitorBody extends ConsumerStatefulWidget {
  const MonitorBody({
    super.key,
    required this.view,
    required this.vehicleId,
    this.saver,
  });

  final ChargeMonitorView view;
  final String vehicleId;

  /// Tests replace the network call.
  final Future<void> Function(ChargeMonitorSettings settings)? saver;

  @override
  ConsumerState<MonitorBody> createState() => _MonitorBodyState();
}

class _MonitorBodyState extends ConsumerState<MonitorBody> {
  late ChargeMonitorSettings _settings = widget.view.settings;
  late ChargeMonitorSettings _confirmed = widget.view.settings;
  bool _saving = false;
  ChargeMonitorSettings? _queued;

  /// QA 170 R-66: switches stay usable while a save runs; taps made
  /// meanwhile are sent once it ends (only the latest), one at a time.
  Future<void> _save(ChargeMonitorSettings next) async {
    setState(() => _settings = next);
    if (_saving) {
      _queued = next;
      return;
    }
    _saving = true;
    var sending = next;
    while (true) {
      try {
        final saver = widget.saver;
        if (saver != null) {
          await saver(sending);
        } else {
          await PinovaApi().call(
            'PUT',
            _monitorPath(widget.vehicleId),
            body: sending.toMap(),
          );
        }
        _confirmed = sending;
      } on Object {
        _queued = null;
        if (mounted) {
          setState(() => _settings = _confirmed);
          AppPopup.showWarning('Chưa lưu được cài đặt. Thử lại sau.');
        }
        break;
      }
      final queued = _queued;
      _queued = null;
      if (queued == null || !mounted) break;
      sending = queued;
    }
    _saving = false;
  }

  Future<void> _pickQuiet() async {
    TimeOfDay parse(String? text, TimeOfDay fallback) {
      final parts = (text ?? '').split(':');
      if (parts.length != 2) return fallback;
      return TimeOfDay(
        hour: int.tryParse(parts[0]) ?? fallback.hour,
        minute: int.tryParse(parts[1]) ?? fallback.minute,
      );
    }

    final start = await showLuxeTimePicker(
      context,
      initialTime: parse(
        _settings.quietStart,
        const TimeOfDay(hour: 22, minute: 0),
      ),
      title: 'Bắt đầu giờ yên lặng',
    );
    if (start == null || !mounted) return;
    final end = await showLuxeTimePicker(
      context,
      initialTime: parse(
        _settings.quietEnd,
        const TimeOfDay(hour: 6, minute: 0),
      ),
      title: 'Kết thúc giờ yên lặng',
    );
    if (end == null || !mounted) return;
    String fmt(TimeOfDay t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    if (fmt(start) == fmt(end)) {
      // QA 170 R-66: say why nothing was saved.
      AppPopup.showWarning(
        'Chưa lưu giờ yên lặng',
        detail: 'Giờ bắt đầu và giờ kết thúc đang trùng nhau.',
      );
      return;
    }
    await _save(_settings.copyWith(quietStart: fmt(start), quietEnd: fmt(end)));
  }

  Future<void> _relearn(String reason) async {
    final ok = await showLuxeConfirm(
      context,
      title: reason == 'battery' ? 'Đã thêm pin?' : 'Đã đổi bộ sạc?',
      message:
          'Xe sẽ học lại mức sạc bình thường từ lần sạc sau. Ngưỡng an toàn của ổ Shelly vẫn giữ nguyên.',
      confirmLabel: 'Học lại',
      danger: false,
    );
    if (ok != true || !mounted) return;
    try {
      await ChargeReport.relearn(widget.vehicleId, reason);
      if (!mounted) return;
      AppPopup.showSuccess('Xe sẽ học lại từ lần sạc sau.');
      ref.invalidate(chargeMonitorProvider(widget.vehicleId));
    } on Object {
      if (mounted) AppPopup.showWarning('Chưa lưu được. Thử lại sau.');
    }
  }

  void _openSession(String sessionId) => showLuxeSheet<void>(
    context,
    builder: (_) => SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      child: ChargeProcessSection(
        sessionId: sessionId,
        vehicleId: widget.vehicleId,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LuxeReveal(
          child: _StatusCard(view: view, settings: _settings),
        ),
        const SizedBox(height: 14),
        LuxeReveal(
          index: 1,
          child: _ReferenceCard(view: view, onRelearn: _relearn),
        ),
        const SizedBox(height: 14),
        LuxeReveal(
          index: 2,
          child: _EventsCard(view: view, onOpen: _openSession),
        ),
        const SizedBox(height: 14),
        LuxeReveal(
          index: 3,
          child: view.full
              ? _ScoresCard(view: view, onOpen: _openSession)
              : const PremiumLocked(
                  feature: PremiumFeature.chargeReport,
                  child: _ScoresLocked(),
                ),
        ),
        const SizedBox(height: 14),
        LuxeReveal(
          index: 4,
          child: _SettingsCard(
            settings: _settings,
            learning: widget.view.warningsLive
                ? null
                : '${chargesNeeded(widget.view.required, widget.view.evaluated.clamp(0, widget.view.required))}. '
                      'Báo động nguy hiểm luôn bật.',
            onChanged: _save,
            onPickQuiet: _pickQuiet,
          ),
        ),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.children, this.icon});

  final String title;
  final IconData? icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LuxeGlass(
    radius: 24,
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 20, color: LuxeColors.muted),
              const SizedBox(width: 8),
            ],
            Expanded(child: Text(title, style: LuxeText.item)),
          ],
        ),
        const SizedBox(height: 10),
        ...children,
      ],
    ),
  );
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 32),
    child: Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: LuxeText.body.copyWith(color: LuxeColors.muted),
          ),
        ),
        const SizedBox(width: 8),
        // QA 170 R-23: a short value sat mid-row, a long one at the end.
        Expanded(
          child: Text(value, textAlign: TextAlign.end, style: LuxeText.body),
        ),
      ],
    ),
  );
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.view, required this.settings});

  final ChargeMonitorView view;
  final ChargeMonitorSettings settings;

  @override
  Widget build(BuildContext context) {
    final String warnings;
    if (!settings.warnings) {
      warnings = 'Bạn đã tắt cảnh báo';
    } else if (view.learning && !view.learningAllowed) {
      warnings = 'Chưa học được vì bạn đã tắt "Cho phép AI học" (AI cá nhân)';
    } else if (view.learning) {
      warnings =
          chargesNeeded(view.required, view.evaluated.clamp(0, view.required));
    } else if (!view.globalEnabled) {
      warnings = 'Cảnh báo sắp có, đang chạy ngầm';
    } else {
      warnings = 'Đang gửi cho bạn';
    }
    final level = view.activeLevel;
    return _Card(
      title: 'Trạng thái bảo vệ',
      icon: Icons.shield_rounded,
      children: [
        Text(
          'Pinova theo dõi mọi lần sạc qua ổ Shelly và tự ngắt khi ổ nóng bất thường, công suất vượt hẳn mức thường hoặc vẫn sạc khi lẽ ra pin đã đầy.',
          style: LuxeText.body.copyWith(color: LuxeColors.muted, height: 1.45),
        ),
        const SizedBox(height: 10),
        const _Line('Tự ngắt khi nguy hiểm', 'Luôn bật'),
        _Line('Cảnh báo', warnings),
        _Line(
          'Phiên đang sạc',
          !view.charging
              ? 'Không có'
              : level == 'alarm'
              ? 'Có báo động'
              : level == 'warning'
              ? 'Có cảnh báo'
              : 'Bình thường',
        ),
        if (DevViewScope.on(context))
          _Line(
            'Kỹ thuật',
            'đã đánh giá ${view.evaluated} · cờ chung ${view.globalEnabled ? 'bật' : 'tắt'} · gửi ${view.warningsLive ? 'có' : 'không'}',
          ),
      ],
    );
  }
}

class _ReferenceCard extends StatelessWidget {
  const _ReferenceCard({required this.view, required this.onRelearn});

  final ChargeMonitorView view;
  final void Function(String reason) onRelearn;

  @override
  Widget build(BuildContext context) {
    final r = view.reference;
    String? number(String key, String unit) => r[key] is num
        ? '${groupThousands((r[key] as num).round())} $unit'
        : null;
    final power = number('powerW', 'W');
    return _Card(
      title: 'Mức bình thường của xe',
      icon: Icons.tune_rounded,
      children: [
        if (power == null)
          Text(
            // QA 170 R-45: one way to say a count ("sau N lần sạc").
            // R-30: charges before the monitor existed are not counted.
            'Có sau 3 lần sạc qua ổ Shelly, tính từ khi có Giám sát sạc.',
            style: LuxeText.body.copyWith(color: LuxeColors.muted),
          )
        else ...[
          _Line('Công suất khi sạc ổn định', power),
          if (r['standbyW'] is num)
            _Line(
              'Điện chờ sau khi đầy',
              '${(r['standbyW'] as num).toStringAsFixed(1)} W',
            ),
          if (r['riseC'] is num)
            _Line(
              'Ổ cắm nóng lên khi sạc',
              '${(r['riseC'] as num).round()} °C',
            ),
          if (r['sessions'] is num)
            _Line('Học từ', '${(r['sessions'] as num).toInt()} lần sạc'),
          if (DevViewScope.on(context) && r['windowSigmaW'] is num)
            _Line(
              'Nhiễu (khối 20 phút)',
              '${(r['windowSigmaW'] as num).toStringAsFixed(1)} W',
            ),
        ],
        // QA 170 R-66: nothing learned yet, nothing to learn again.
        if (power != null) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 4,
            children: [
              TextButton.icon(
                key: const ValueKey('monitor-relearn-charger'),
                onPressed: () => onRelearn('charger'),
                icon: const Icon(Icons.refresh_rounded, size: 20),
                label: const Text('Tôi đã đổi bộ sạc'),
              ),
              TextButton.icon(
                onPressed: () => onRelearn('battery'),
                icon: const Icon(Icons.battery_charging_full_rounded, size: 20),
                label: const Text('Tôi đã thêm pin'),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _EventsCard extends StatelessWidget {
  const _EventsCard({required this.view, required this.onOpen});

  final ChargeMonitorView view;
  final void Function(String sessionId) onOpen;

  @override
  Widget build(BuildContext context) {
    final dev = DevViewScope.on(context);
    final events = view.events
        .where((e) => e.$3.isLive || (dev && e.$3.level != 'info'))
        .toList();
    String day(DateTime? at) => at == null
        ? ''
        : '${at.day.toString().padLeft(2, '0')}/${at.month.toString().padLeft(2, '0')}';
    return _Card(
      title: 'Sự kiện gần đây',
      icon: Icons.history_rounded,
      children: [
        if (events.isEmpty)
          Text(
            'Chưa có cảnh báo hay báo động nào trong 30 lần sạc gần nhất.',
            style: LuxeText.body.copyWith(color: LuxeColors.muted),
          )
        else
          for (final (sessionId, at, event) in events.take(10)) ...[
            InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: sessionId.isEmpty ? null : () => onOpen(sessionId),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4, left: 2),
                    child: Text(
                      [
                        day(at),
                        if (event.shadow) 'chạy ngầm',
                        if (event.action == 'muted') 'loại đã tắt',
                        if (event.action == 'quiet') 'giờ yên lặng',
                      ].where((s) => s.isNotEmpty).join(' · '),
                      style: LuxeText.body.copyWith(
                        color: LuxeColors.dim,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                  ChargeAnomalyLine(event: event),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
      ],
    );
  }
}

class _ScoresLocked extends StatelessWidget {
  const _ScoresLocked();

  @override
  Widget build(BuildContext context) => const _Card(
    title: 'Điểm các lần sạc',
    icon: Icons.insights_rounded,
    children: [_Line('Điểm trung bình', '—')],
  );
}

class _ScoresCard extends StatelessWidget {
  const _ScoresCard({required this.view, required this.onOpen});

  final ChargeMonitorView view;
  final void Function(String sessionId) onOpen;

  @override
  Widget build(BuildContext context) {
    final accent = context.planAccent;
    Color tone(int score) => score >= 80
        ? accent
        : score >= 60
        ? LuxeColors.champagne
        : LuxeColors.danger;
    final items = view.scores.reversed.toList(); // oldest left, newest right
    return _Card(
      title: 'Điểm các lần sạc',
      icon: Icons.insights_rounded,
      children: [
        if (items.isEmpty)
          Text(
            'Chưa có lần sạc nào đủ số đo để chấm điểm.',
            style: LuxeText.body.copyWith(color: LuxeColors.muted),
          )
        else ...[
          _Line('Điểm trung bình', '${view.averageScore ?? '—'}'),
          const SizedBox(height: 8),
          SizedBox(
            height: 96,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (var i = 0; i < items.length; i++)
                  Expanded(
                    child: Semantics(
                      button: true,
                      label: 'Lần sạc ${i + 1}, điểm ${items[i].$3}',
                      child: InkWell(
                        onTap: () => onOpen(items[i].$1),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            // widthFactor 1: an empty DecoratedBox under loose
                            // constraints is 0 wide (bars vanished on 2.2.6+249).
                            child: FractionallySizedBox(
                              widthFactor: 1,
                              heightFactor: (items[i].$3 / 100).clamp(
                                0.08,
                                1.0,
                              ),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  // Newest brightest (QA 152), the rest a step back.
                                  color: tone(items[i].$3).withValues(
                                    alpha: i == items.length - 1 ? 0.95 : 0.55,
                                  ),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          // QA 170 R-30/R-36: what the bar colours mean.
          const SizedBox(height: 6),
          // QA 171 C12: a swatch in each bar colour before its words.
          Column(
            key: const ValueKey('monitor-score-legend'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Cột: mỗi lần sạc, mới nhất bên phải',
                style: LuxeText.caption,
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [
                  for (final (score, words) in const [
                    (90, 'từ 80 Tốt'),
                    (70, '60–79 Khá'),
                    (30, 'dưới 60 Cần chú ý'),
                  ])
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          key: ValueKey('monitor-legend-swatch-$score'),
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: tone(score),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(child: Text(words, style: LuxeText.caption)),
                      ],
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final entry in ChargeReport.componentLabels.entries)
            _Line(
              entry.value,
              view.averageComponents[entry.key] == null
                  ? '—'
                  : '${view.averageComponents[entry.key]!.round()}',
            ),
        ],
      ],
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({
    required this.settings,
    required this.learning,
    required this.onChanged,
    required this.onPickQuiet,
  });

  final ChargeMonitorSettings settings;

  /// QA 170 R-55: why nothing is sent yet, or null once warnings go out.
  final String? learning;
  final ValueChanged<ChargeMonitorSettings> onChanged;
  final VoidCallback onPickQuiet;

  @override
  Widget build(BuildContext context) {
    final on = settings.warnings;
    Widget toggle(String title, bool value, ValueChanged<bool>? change) =>
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            children: [
              Expanded(child: Text(title, style: LuxeText.body)),
              LuxeSwitch(value: value, onChanged: change, semanticLabel: title),
            ],
          ),
        );
    return _Card(
      title: 'Cài đặt cảnh báo',
      icon: Icons.notifications_active_rounded,
      children: [
        if (learning case final note?) ...[
          Text(
            note,
            key: const ValueKey('monitor-learning-note'),
            style: LuxeText.caption,
          ),
          const SizedBox(height: 8),
        ],
        toggle(
          'Nhận cảnh báo',
          settings.warnings,
          (v) => onChanged(settings.copyWith(warnings: v)),
        ),
        const SizedBox(height: 8),
        Text('Độ nhạy', style: LuxeText.body.copyWith(color: LuxeColors.muted)),
        const SizedBox(height: 6),
        IgnorePointer(
          ignoring: !on,
          child: Opacity(
            opacity: on ? 1 : 0.5,
            child: LuxeSegmented<String>(
              segments: const [
                ('low', 'Ít báo nhầm'),
                ('balanced', 'Cân bằng'),
                ('high', 'Nhạy'),
              ],
              selected: settings.sensitivity,
              onChanged: (v) => onChanged(settings.copyWith(sensitivity: v)),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Loại cảnh báo',
          style: LuxeText.body.copyWith(color: LuxeColors.muted),
        ),
        for (final entry in ChargeMonitorSettings.kindLabels.entries)
          toggle(
            entry.value,
            settings.kind(entry.key),
            on
                ? (v) => onChanged(
                    settings.copyWith(kinds: {...settings.kinds, entry.key: v}),
                  )
                : null,
          ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Giờ yên lặng', style: LuxeText.body),
                    Text(
                      settings.hasQuiet
                          ? '${settings.quietStart} – ${settings.quietEnd}'
                          : 'Không đặt',
                      style: LuxeText.body.copyWith(
                        color: LuxeColors.muted,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                key: const ValueKey('monitor-quiet'),
                onPressed: on ? onPickQuiet : null,
                child: Text(settings.hasQuiet ? 'Đổi' : 'Đặt giờ'),
              ),
              if (settings.hasQuiet)
                TextButton(
                  onPressed: on
                      ? () => onChanged(settings.copyWith(clearQuiet: true))
                      : null,
                  child: const Text('Bỏ'),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Cài đặt chỉ áp cho cảnh báo. Báo động và tự ngắt khi nguy hiểm luôn bật; ngưỡng an toàn của ổ Shelly không đổi.',
          style: LuxeText.body.copyWith(
            color: LuxeColors.dim,
            fontSize: 12.5,
            height: 1.45,
          ),
        ),
      ],
    );
  }
}
