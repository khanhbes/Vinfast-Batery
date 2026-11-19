import 'package:flutter/material.dart';

import '../../../core/services/dev_view.dart';
import '../../../core/theme/luxe_theme.dart';
import '../../../core/theme/plan_style.dart';
import '../../../core/utils/number_text.dart';
import '../../../core/widgets/app_popup.dart';
import '../../../core/widgets/luxe_kit.dart';
import '../../../core/widgets/luxe_settings.dart';
import '../../../data/models/charge_report.dart';
import '../../../data/models/entitlement.dart';
import '../../premium/premium_gate.dart';
import 'active_charging_card_v2.dart' show ChargeAnomalyLine;

/// QA 167: "Quá trình sạc" of one session: anomalies (every plan), then the
/// phases and the score (Pro/Ultra, `charge_report`).
class ChargeProcessSection extends StatefulWidget {
  const ChargeProcessSection({
    super.key,
    required this.sessionId,
    required this.vehicleId,
    this.loader,
  });

  final String sessionId;
  final String? vehicleId;

  /// Tests replace the network call.
  final Future<ChargeReport> Function(String sessionId)? loader;

  @override
  State<ChargeProcessSection> createState() => _ChargeProcessSectionState();
}

class _ChargeProcessSectionState extends State<ChargeProcessSection> {
  late Future<ChargeReport> _future;
  bool _relearned = false;

  @override
  void initState() {
    super.initState();
    _future = (widget.loader ?? ChargeReport.fetch)(widget.sessionId);
  }

  Future<void> _relearn(String reason) async {
    final vehicleId = widget.vehicleId;
    if (vehicleId == null) return;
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
      await ChargeReport.relearn(vehicleId, reason);
      if (!mounted) return;
      setState(() => _relearned = true);
      AppPopup.showSuccess('Xe sẽ học lại từ lần sạc sau.');
    } on Object {
      if (mounted) {
        AppPopup.showWarning('Chưa lưu được. Thử lại sau.');
      }
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ChargeReport>(
    future: _future,
    builder: (context, snapshot) {
      final report = snapshot.data;
      if (report == null) return const SizedBox.shrink();
      final dev = DevViewScope.on(context);
      final events = report.events
          .where((e) => e.isLive || (dev && e.level != 'info'))
          .toList();
      final relearn = events.where((e) => e.offersRelearn).firstOrNull;
      return LuxeGlass(
        radius: 24,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
        child: Column(
          key: const ValueKey('charge-process-section'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Quá trình sạc', style: LuxeText.item),
            const SizedBox(height: 10),
            if (events.isEmpty)
              Text(
                'Không thấy bất thường trong lần sạc này.',
                style: LuxeText.body.copyWith(color: LuxeColors.muted),
              )
            else
              for (final event in events) ...[
                ChargeAnomalyLine(event: event),
                if (dev && event.shadow)
                  Padding(
                    padding: const EdgeInsets.only(top: 4, left: 4),
                    child: Text(
                      'Chạy ngầm, chưa gửi cho bạn',
                      style: LuxeText.body.copyWith(
                        color: LuxeColors.dim,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
              ],
            if (relearn != null && !_relearned && widget.vehicleId != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey('charge-relearn'),
                  onPressed: () => _relearn(
                    relearn.kind == 'energy_excess' ? 'battery' : 'charger',
                  ),
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                  label: Text(
                    relearn.kind == 'energy_excess'
                        ? 'Tôi đã thêm pin'
                        : 'Tôi đã đổi bộ sạc',
                  ),
                ),
              ),
            const SizedBox(height: 6),
            if (report.full)
              _Details(report: report, dev: dev)
            else
              const PremiumLocked(
                feature: PremiumFeature.chargeReport,
                child: _LockedPreview(),
              ),
          ],
        ),
      );
    },
  );
}

class _LockedPreview extends StatelessWidget {
  const _LockedPreview();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10),
    child: Text(
      'Điểm lần sạc và các giai đoạn sạc',
      style: LuxeText.body.copyWith(color: LuxeColors.muted),
    ),
  );
}

class _Details extends StatelessWidget {
  const _Details({required this.report, required this.dev});

  final ChargeReport report;
  final bool dev;

  @override
  Widget build(BuildContext context) {
    final score = report.score;
    final accent = context.planAccent;
    final color = score == null
        ? LuxeColors.muted
        : score >= 80
        ? accent
        : score >= 60
        ? LuxeColors.champagne
        : LuxeColors.danger;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (score != null)
          Row(
            children: [
              LuxeRing(
                value: score / 100,
                size: 72,
                stroke: 6,
                color: color,
                semanticLabel: 'Điểm lần sạc $score trên 100',
                child: Text(
                  '$score',
                  style: LuxeText.item.copyWith(fontSize: 22, color: color),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      report.label ?? '',
                      style: LuxeText.item.copyWith(color: color),
                    ),
                    Text(
                      'Điểm lần sạc',
                      style: LuxeText.body.copyWith(color: LuxeColors.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
        const SizedBox(height: 10),
        for (final entry in ChargeReport.componentLabels.entries)
          _Row(
            label: entry.value,
            value: report.components[entry.key] == null
                ? '—'
                : '${report.components[entry.key]!.round()}',
          ),
        if (report.phases.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('Các giai đoạn', style: LuxeText.item.copyWith(fontSize: 15.5)),
          const SizedBox(height: 6),
          for (final phase in report.phases.where((p) => p.minutes >= 1))
            _Row(
              label: phase.label,
              value: [
                '${phase.minutes.round()} phút',
                if (phase.energyWh != null && phase.energyWh! > 0)
                  '${groupThousands(phase.energyWh!.round())} Wh',
              ].join(' · '),
            ),
        ],
        if (dev && report.shadow) ...[
          const SizedBox(height: 8),
          Text(
            'Cảnh báo đang chạy ngầm cho xe này.',
            style: LuxeText.body.copyWith(color: LuxeColors.dim, fontSize: 12.5),
          ),
        ],
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.label, required this.value});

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
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: LuxeText.body,
          ),
        ),
      ],
    ),
  );
}
