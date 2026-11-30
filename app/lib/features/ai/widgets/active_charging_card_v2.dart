import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../core/theme/luxe_theme.dart';
import '../../../core/theme/plan_style.dart';
import '../../../core/utils/number_text.dart';
import '../../../data/services/charge_estimator.dart';
import '../../../core/widgets/offline_dock.dart';
import '../../../core/widgets/seven_segment_text.dart';
import '../../../data/models/app_appearance.dart';
import '../../../data/models/charge_report.dart';
import 'luxe_soc_dial.dart';

/// Live session: the dial in read-only charging mode (emerald fill with a
/// breathing head, target mark), a second-by-second countdown, live meter
/// readings and the stop action.
class ActiveChargingCardV2 extends StatefulWidget {
  const ActiveChargingCardV2({
    super.key,
    required this.currentPercent,
    required this.targetPercent,
    required this.remaining,
    required this.completionTime,
    required this.sessionEnergyWh,
    required this.powerW,
    required this.voltageV,
    required this.currentA,
    required this.temperatureC,
    required this.timerVerified,
    required this.onStop,
    this.estimatedSoc,
    this.isStopping = false,
    this.isStarting = false,
    this.estimateNote,
    this.stopAwaitingReadback = false,
    this.countdownLabel = 'Ổ tự ngắt lúc',
    this.socCaption,
    this.endsOnTimer = false,
    this.style = ChargeStyle.dial,
    this.anomaly,
    this.powerMeasured = false,
    this.hasReading = true,
    this.readAt,
    this.stale = false,
    this.stopUnsentNote,
    this.stopUnsentCutoff,
    this.clock = DateTime.now,
  });

  /// QA 170 R-44: [powerW] is a real reading (not the 0 used when the plug
  /// has not reported yet). Under 15 W the card says the bike is not taking
  /// power, the same line the notification and the server use.
  final bool powerMeasured;

  /// QA 171 A3: false when the plug has never been read in this session of
  /// the app: power, voltage and current show "—" rather than 0.
  final bool hasReading;

  /// QA 171 A3: when the readings were taken, and whether the last poll
  /// failed since (they are then the last good ones, shown with that time).
  final DateTime? readAt;
  final bool stale;

  /// QA 171 A3: a stop that could not be sent for lack of a connection.
  final String? stopUnsentNote;

  /// The plug's own cut-off time; from then on the unsent-stop line says the
  /// plug has cut by itself (QA 171).
  final DateTime? stopUnsentCutoff;

  /// Injectable for tests.
  final DateTime Function() clock;

  /// The bike draws under 15 W from a plug that is ON.
  bool get notDrawing => powerMeasured && powerW.isFinite && powerW < 15;

  /// QA 167: the worst live anomaly the server saw (never a shadow one).
  /// A safety notice: shown in every mode, never behind develop mode.
  final ChargeAnomalyEvent? anomaly;

  /// The owner's Charge layout (QA 131): the centre visual changes; status,
  /// meter readings and the stop button stay the same.
  final ChargeStyle style;

  final double currentPercent;
  final double targetPercent;
  final Duration remaining;
  final String completionTime;
  final double sessionEnergyWh;
  final double powerW;
  final double voltageV;
  final double currentA;
  final double? temperatureC;
  final bool timerVerified;
  final VoidCallback onStop;
  final double? estimatedSoc;
  final bool isStopping;
  final bool isStarting;

  /// "Đạt mục tiêu ~X · khoảng HH:mm" from the live SOC and measured power
  /// (Task 122); null until real measurements exist.
  final String? estimateNote;

  /// OFF was accepted; waiting for Shelly Cloud to report it.
  final bool stopAwaitingReadback;

  /// What the countdown counts to (target charge vs. device timer).
  final String countdownLabel;

  /// Under the % (default "ước tính · mục tiêu X%"); a timed charge has no
  /// target (QA 130 showed "mục tiêu 100%" for 30 minutes).
  final String? socCaption;

  /// The countdown is the outlet's own timer (a timed charge): at zero the
  /// outlet is switching off, so the card says so until the server closes
  /// the session (QA 140: it said "Đang sạc" at 0:00, then "đã sạc xong").
  final bool endsOnTimer;

  /// QA 151: one lap of the current on the dial for the power the plug
  /// measures, in steps so a flickering reading does not restart it:
  /// about 2.4 s at 400 W, faster above, slower below; null (still) under
  /// 15 W, the same "idle" line the server uses.
  static Duration? flowPeriod(double powerW) {
    if (!powerW.isFinite || powerW < 15) return null;
    final ms = (2400 * 400 / powerW).clamp(1200.0, 4800.0);
    return Duration(milliseconds: (ms / 300).round() * 300);
  }

  @override
  State<ActiveChargingCardV2> createState() => _ActiveChargingCardV2State();
}

class _ActiveChargingCardV2State extends State<ActiveChargingCardV2>
    with TickerProviderStateMixin {
  late final AnimationController _flow = AnimationController(
    vsync: this,
    duration:
        ActiveChargingCardV2.flowPeriod(widget.powerW) ??
        const Duration(milliseconds: 2400),
  );

  void _syncFlow() {
    final period = ActiveChargingCardV2.flowPeriod(widget.powerW);
    if (_reduced || period == null) {
      // No current, no motion: the loop only ever shows a real charge.
      if (_flow.isAnimating) _flow.stop();
      return;
    }
    if (_flow.duration != period || !_flow.isAnimating) {
      _flow.duration = period;
      _flow.repeat();
    }
  }

  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  );
  // The countdown interpolates between server updates.
  late DateTime _anchor = DateTime.now();

  /// Rebuilds the status once the countdown reaches zero.
  Timer? _endTimer;
  Timer? _cutoffTimer;

  void _armCutoffTimer() {
    _cutoffTimer?.cancel();
    final cutoff = widget.stopUnsentCutoff;
    if (widget.stopUnsentNote == null || cutoff == null) return;
    final left = cutoff.difference(widget.clock());
    if (left > Duration.zero) {
      _cutoffTimer = Timer(left, () {
        if (mounted) setState(() {});
      });
    }
  }

  String? get _stopUnsentText {
    final note = widget.stopUnsentNote;
    final cutoff = widget.stopUnsentCutoff;
    if (note == null) return null;
    if (cutoff != null && !widget.clock().isBefore(cutoff)) {
      return 'Chưa gửi được lệnh dừng. Theo hẹn giờ, ổ đã tự ngắt lúc '
          '${formatClock(cutoff)}. App sẽ đọc lại ổ khi có mạng.';
    }
    return note;
  }

  void _armEndTimer() {
    _endTimer?.cancel();
    final left = _left;
    if (widget.endsOnTimer && left > Duration.zero) {
      _endTimer = Timer(left, () {
        if (mounted) setState(() {});
      });
    }
  }

  bool _reduced = false;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (_started && reduced == _reduced) return;
    _started = true;
    _reduced = reduced;
    if (reduced) {
      _flow.stop();
      _enter.value = 1;
    } else {
      _syncFlow();
      if (_enter.isDismissed) _enter.forward();
    }
  }

  @override
  void didUpdateWidget(ActiveChargingCardV2 old) {
    super.didUpdateWidget(old);
    if (old.remaining != widget.remaining) _anchor = DateTime.now();
    if (old.powerW != widget.powerW) _syncFlow();
    _armEndTimer();
    _armCutoffTimer();
  }

  @override
  void initState() {
    super.initState();
    _armEndTimer();
    _armCutoffTimer();
    // QA 170 R-41: keep the offline card off this card's Stop button. In a
    // microtask, so the dock never rebuilds while this tree is building.
    scheduleMicrotask(() {
      if (_registered || !mounted) return;
      _registered = true;
      OfflineDock.stopButtons.value++;
    });
  }

  bool _registered = false;

  @override
  void dispose() {
    if (_registered) {
      _registered = false;
      scheduleMicrotask(() => OfflineDock.stopButtons.value--);
    }
    _endTimer?.cancel();
    _cutoffTimer?.cancel();
    _flow.dispose();
    _enter.dispose();
    super.dispose();
  }

  Duration get _left {
    final left = widget.remaining - DateTime.now().difference(_anchor);
    return left.isNegative ? Duration.zero : left;
  }

  /// Time left in words, to the minute (29/11/2026, chủ app chọn): a
  /// ticking "05:33:43" read as a clock and kept the eye on the seconds;
  /// the notification and the pill say "5 giờ 33 phút" too.
  String _clock(Duration d) => formatChargeDuration(d);

  @override
  Widget build(BuildContext context) {
    final current = widget.currentPercent.round().clamp(0, 100);
    final target = widget.targetPercent.round().clamp(0, 100);
    final ending =
        widget.endsOnTimer &&
        !widget.isStarting &&
        widget.timerVerified &&
        _left == Duration.zero;
    final transitional = widget.isStopping || widget.isStarting || ending;
    final idle = !transitional && widget.notDrawing;
    final statusColor = transitional || idle
        ? LuxeColors.champagne
        : LuxeColors.emerald;
    final statusText = widget.stopAwaitingReadback
        ? 'ĐÃ GỬI LỆNH TẮT · CHỜ XÁC NHẬN'
        : widget.isStopping
        ? 'ĐANG TẮT…'
        : widget.isStarting
        ? 'ĐANG BẬT…'
        : ending
        ? 'HẾT GIỜ · ĐANG NGẮT…'
        : idle
        ? 'XE CHƯA NHẬN ĐIỆN'
        : 'ĐANG SẠC';

    return LuxeGlass(
      selected: !transitional,
      raised: transitional,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              AnimatedBuilder(
                animation: _flow,
                builder: (context, _) {
                  final pulse = 0.5 + 0.5 * math.sin(_flow.value * 2 * math.pi);
                  return Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: statusColor,
                      boxShadow: [
                        BoxShadow(
                          color: statusColor.withValues(
                            alpha: 0.35 + 0.35 * pulse,
                          ),
                          blurRadius: 6 + 6 * pulse,
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 3,
                child: Text(
                  statusText,
                  style: TextStyle(
                    color: statusColor,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.8,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                flex: 2,
                child: _Chip(
                  icon: widget.timerVerified
                      ? Icons.verified_user_rounded
                      : Icons.info_outline_rounded,
                  label: widget.timerVerified ? 'Ổ đã hẹn tắt' : 'Ước tính',
                  accent: widget.timerVerified,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          switch (widget.style) {
            ChargeStyle.dial => _dial(current, target),
            ChargeStyle.bar => _bar(current, target),
            ChargeStyle.lcd => _lcd(current, target),
            ChargeStyle.detail => _bar(current, target, compact: true),
          },
          if (widget.anomaly case final event?) ...[
            const SizedBox(height: 8),
            ChargeAnomalyLine(event: event),
          ],
          if (widget.estimateNote != null) ...[
            const SizedBox(height: 6),
            Text(
              widget.estimateNote!,
              key: const ValueKey('session-estimate-note'),
              textAlign: TextAlign.center,
              // Estimates are champagne; emerald only marks what was
              // verified (the relay status above) — LUXE rule, QA 129.
              style: const TextStyle(
                color: LuxeColors.muted,
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ],
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, c) {
              final cells = [
                _Metric(
                  label: 'Công suất',
                  value: widget.hasReading ? '${widget.powerW.round()}' : '—',
                  unit: widget.hasReading ? 'W' : '',
                ),
                _Metric(
                  label: 'Điện áp',
                  value: widget.hasReading
                      ? widget.voltageV.toStringAsFixed(0)
                      : '—',
                  unit: widget.hasReading ? 'V' : '',
                ),
                _Metric(
                  label: 'Dòng',
                  // QA 170 R-44: two decimals like the plug card (0.04 A read 0.0 A).
                  value: widget.hasReading
                      ? widget.currentA.toStringAsFixed(2)
                      : '—',
                  unit: widget.hasReading ? 'A' : '',
                ),
                _Metric(
                  label: 'Đã nạp',
                  value: formatKwh(widget.sessionEnergyWh / 1000),
                  unit: 'kWh',
                ),
                if (widget.style == ChargeStyle.detail) ...[
                  _Metric(
                    label: 'Nhiệt độ ổ cắm',
                    value: widget.temperatureC == null
                        ? '—'
                        : widget.temperatureC!.toStringAsFixed(0),
                    unit: widget.temperatureC == null ? '' : '°C',
                  ),
                  _Metric(label: 'Tự ngắt lúc', value: widget.completionTime),
                ],
              ];
              // 29/11/2026: every tile at one size. Four to a row only when
              // the widest number fits at the reader's text size, else two
              // (a scaled-down "0.00 kWh" looked smaller than "432 W").
              final scaler = MediaQuery.textScalerOf(context);
              bool fits(int perRow) {
                final w = (c.maxWidth - 8 * (perRow - 1)) / perRow;
                return cells.every(
                  (cell) => cell.width(scaler) <= w - _Metric.inset,
                );
              }

              final perRow = c.maxWidth >= 300 && fits(4) ? 4 : 2;
              final w = (c.maxWidth - 8 * (perRow - 1)) / perRow;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final cell in cells) SizedBox(width: w, child: cell),
                ],
              );
            },
          ),
          if (widget.stale && widget.readAt != null) ...[
            const SizedBox(height: 8),
            Text(
              'Số đọc lúc ${formatClock(widget.readAt!)}',
              key: const ValueKey('session-stale-note'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: LuxeColors.muted, fontSize: 12.5),
            ),
          ],
          if (_stopUnsentText != null) ...[
            const SizedBox(height: 8),
            Text(
              _stopUnsentText!,
              key: const ValueKey('session-stop-unsent'),
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: LuxeColors.champagne,
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ],
          if (widget.temperatureC != null &&
              widget.style != ChargeStyle.detail) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(
                  Icons.thermostat_rounded,
                  size: 14,
                  color: LuxeColors.platinumMid,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Nhiệt độ ổ cắm ${widget.temperatureC!.toStringAsFixed(0)}°C',
                    style: const TextStyle(
                      color: LuxeColors.muted,
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 16),
          OutlinedButton.icon(
            onPressed: widget.isStopping ? null : widget.onStop,
            style: OutlinedButton.styleFrom(
              foregroundColor: LuxeColors.danger,
              side: BorderSide(
                color: LuxeColors.danger.withValues(alpha: 0.45),
              ),
              backgroundColor: const Color(0x14F59E9E),
            ),
            icon: const Icon(Icons.stop_rounded, size: 20),
            label: const Text('Dừng sạc'),
          ),
        ],
      ),
    );
  }

  Widget _dial(int current, int target) => LayoutBuilder(
    builder: (context, c) {
      final ultra = PlanMotion.effectsOf(context) && !_reduced;
      final size = math.min(c.maxWidth, 300.0);
      return Center(
        child: SizedBox.square(
          dimension: size,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ExcludeSemantics(
                child: AnimatedBuilder(
                  animation: Listenable.merge([_flow, _enter]),
                  builder: (context, _) => CustomPaint(
                    painter: LuxeDialPainter(
                      current: current.toDouble(),
                      target: target.toDouble(),
                      enter: _enter.value,
                      flow: _flow.value,
                      charging: true,
                      // QA 140: Ultra's current runs through the window
                      // while the charge is real (the card's own clock).
                      accent: ultra
                          ? PlanStyle.of(context).accentColors
                          : LuxeDialPainter.defaultAccent,
                      energy: ultra ? _flow.value : null,
                    ),
                  ),
                ),
              ),
              // Only the short centre lines live inside the dial; they
              // wrap instead of shrinking everything (Task 127).
              Center(
                child: SizedBox.square(
                  dimension: size * 0.64,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: SizedBox(
                      width: size * 0.64,
                      child: _centre(current, target),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  /// Thanh ngang: big %, a horizontal bar to the target, the countdown.
  Widget _bar(int current, int target, {bool compact = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: 4),
      FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              '$current%',
              style: TextStyle(
                color: LuxeColors.text,
                fontSize: compact ? 44 : 60,
                height: 1,
                fontWeight: FontWeight.w200,
                fontFeatures: const [ui.FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 10),
            Text(
              '→ $target%',
              style: const TextStyle(color: LuxeColors.muted, fontSize: 19),
            ),
          ],
        ),
      ),
      const SizedBox(height: 2),
      Text(
        widget.socCaption ?? 'ước tính · mục tiêu $target%',
        style: const TextStyle(color: LuxeColors.muted, fontSize: 13),
      ),
      const SizedBox(height: 12),
      ExcludeSemantics(
        child: SizedBox(
          height: 16,
          child: LayoutBuilder(
            builder: (context, c) => Stack(
              children: [
                Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    color: LuxeColors.glassStrong,
                  ),
                ),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 600),
                  curve: LuxeMotion.enter,
                  width: c.maxWidth * current / 100,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    gradient: const LinearGradient(
                      colors: [LuxeColors.emeraldDeep, LuxeColors.emerald],
                    ),
                  ),
                ),
                Positioned(
                  left: (c.maxWidth * target / 100 - 1)
                      .clamp(0, c.maxWidth - 2)
                      .toDouble(),
                  top: 0,
                  bottom: 0,
                  child: Container(width: 2, color: LuxeColors.platinumHi),
                ),
              ],
            ),
          ),
        ),
      ),
      const SizedBox(height: 14),
      _countdown(),
    ],
  );

  /// Đồng hồ LCD: seven-segment %, target, watts and the countdown.
  Widget _lcd(int current, int target) => Container(
    padding: const EdgeInsets.fromLTRB(14, 16, 14, 14),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(22),
      color: const Color(0xFF07080A),
      border: Border.all(color: LuxeColors.platinumLow),
    ),
    child: Column(
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              SevenSegmentText(
                '$current'.padLeft(2),
                height: 72,
                semanticsLabel: 'Pin ước tính $current%',
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(6, 0, 20, 6),
                child: Text(
                  '%',
                  style: TextStyle(color: LuxeColors.platinum, fontSize: 19),
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'MỤC TIÊU',
                    style: TextStyle(
                      color: LuxeColors.platinumMid,
                      fontSize: 11.5,
                      letterSpacing: 1.2,
                    ),
                  ),
                  SevenSegmentText(
                    '$target',
                    height: 30,
                    color: LuxeColors.emerald,
                    semanticsLabel: 'Mục tiêu $target%',
                  ),
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      SevenSegmentText(
                        '${widget.powerW.round()}',
                        height: 22,
                        color: LuxeColors.text,
                        semanticsLabel: '${widget.powerW.round()} oát',
                      ),
                      const Padding(
                        padding: EdgeInsets.only(left: 4),
                        child: Text(
                          'W',
                          style: TextStyle(
                            color: LuxeColors.muted,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        AnimatedBuilder(
          animation: _flow,
          builder: (context, _) {
            final left = _left;
            final text =
                '${left.inHours}:${(left.inMinutes % 60).toString().padLeft(2, '0')}';
            return FittedBox(
              fit: BoxFit.scaleDown,
              child: SevenSegmentText(
                text,
                key: const ValueKey('session-countdown'),
                height: 34,
                semanticsLabel: 'Còn ${_clock(left)}',
              ),
            );
          },
        ),
        const SizedBox(height: 4),
        Text(
          '${widget.countdownLabel} ${widget.completionTime}',
          key: const ValueKey('session-countdown-label'),
          textAlign: TextAlign.center,
          style: const TextStyle(color: LuxeColors.muted, fontSize: 13),
        ),
      ],
    ),
  );

  Widget _countdown() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      AnimatedBuilder(
        animation: _flow,
        builder: (context, _) => Text(
          _clock(_left),
          key: const ValueKey('session-countdown'),
          style: const TextStyle(
            color: LuxeColors.text,
            fontSize: 24,
            fontWeight: FontWeight.w300,
            fontFeatures: [ui.FontFeature.tabularFigures()],
          ),
        ),
      ),
      const SizedBox(height: 2),
      Text(
        '${widget.countdownLabel} ${widget.completionTime}',
        key: const ValueKey('session-countdown-label'),
        style: const TextStyle(color: LuxeColors.muted, fontSize: 13),
      ),
    ],
  );

  Widget _centre(int current, int target) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            LuxeMetalText(
              '$current',
              style: const TextStyle(
                fontSize: 56,
                height: 1.0,
                fontWeight: FontWeight.w200,
                letterSpacing: -1.5,
                fontFeatures: [ui.FontFeature.tabularFigures()],
              ),
            ),
            const Text(
              '%',
              style: TextStyle(
                color: LuxeColors.platinumMid,
                fontSize: 19,
                fontWeight: FontWeight.w300,
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 2),
      Text(
        widget.socCaption ?? 'ước tính · mục tiêu $target%',
        textAlign: TextAlign.center,
        style: const TextStyle(color: LuxeColors.muted, fontSize: 13),
      ),
      const SizedBox(height: 12),
      FittedBox(
        fit: BoxFit.scaleDown,
        child: AnimatedBuilder(
          animation: _flow,
          builder: (context, _) => Text(
            _clock(_left),
            key: const ValueKey('session-countdown'),
            style: const TextStyle(
              color: LuxeColors.text,
              fontSize: 24,
              fontWeight: FontWeight.w300,
              fontFeatures: [ui.FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
      const SizedBox(height: 2),
      Text(
        '${widget.countdownLabel} ${widget.completionTime}',
        key: const ValueKey('session-countdown-label'),
        textAlign: TextAlign.center,
        style: const TextStyle(color: LuxeColors.muted, fontSize: 13),
      ),
    ],
  );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.icon, required this.label, required this.accent});
  final IconData icon;
  final String label;
  final bool accent;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(99),
      color: accent ? LuxeColors.emeraldTint : LuxeColors.glass,
      border: Border.all(
        color: accent
            ? LuxeColors.emerald.withValues(alpha: 0.35)
            : LuxeColors.hairline,
      ),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          icon,
          size: 13,
          color: accent ? LuxeColors.emerald : LuxeColors.muted,
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: accent ? LuxeColors.emerald : LuxeColors.muted,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    ),
  );
}

class _Metric extends StatelessWidget {
  const _Metric({required this.label, required this.value, this.unit = ''});
  final String label;
  final String value;

  /// Set smaller and muted after the number, like the dial's "%".
  final String unit;

  /// Horizontal padding plus border of a tile.
  static const double inset = 22;

  static const _number = TextStyle(
    color: LuxeColors.text,
    fontSize: 17,
    fontWeight: FontWeight.w600,
    height: 1.2,
    fontFeatures: [ui.FontFeature.tabularFigures()],
  );
  static const _unit = TextStyle(
    color: LuxeColors.muted,
    fontSize: 12.5,
    fontWeight: FontWeight.w500,
  );

  TextSpan get _span => TextSpan(
    children: [
      TextSpan(text: value, style: _number),
      if (unit.isNotEmpty) TextSpan(text: ' $unit', style: _unit),
    ],
  );

  /// Width of the number and unit on one line at [scaler].
  double width(TextScaler scaler) {
    final painter = TextPainter(
      text: _span,
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final w = painter.width;
    painter.dispose();
    return w;
  }

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(14),
      color: LuxeColors.glass,
      border: Border.all(color: LuxeColors.hairline),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(_span, semanticsLabel: '$value $unit'.trim()),
        const SizedBox(height: 2),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: LuxeColors.dim, fontSize: 11.5),
        ),
      ],
    ),
  );
}

/// QA 167: one line for a live anomaly: champagne for a warning, rose for an
/// alarm (LUXE colours), with the server's sentence built from measurements.
class ChargeAnomalyLine extends StatelessWidget {
  const ChargeAnomalyLine({super.key, required this.event});

  final ChargeAnomalyEvent event;

  @override
  Widget build(BuildContext context) {
    final color = event.isAlarm ? LuxeColors.danger : LuxeColors.champagne;
    final title = event.cut
        ? 'Đã ngắt sạc vì bất thường'
        : event.isAlarm
        ? 'Báo động khi sạc'
        : 'Cảnh báo khi sạc';
    return Semantics(
      container: true,
      label: '$title. ${event.message}',
      child: ExcludeSemantics(
        child: Container(
          key: const ValueKey('charge-anomaly-line'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withValues(alpha: 0.45)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                event.isAlarm
                    ? Icons.report_rounded
                    : Icons.warning_amber_rounded,
                color: color,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        color: color,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      event.message,
                      style: const TextStyle(
                        color: LuxeColors.text,
                        fontSize: 13,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
