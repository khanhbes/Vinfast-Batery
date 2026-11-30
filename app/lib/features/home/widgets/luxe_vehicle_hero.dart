import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../../../core/providers/app_state_providers.dart';

import '../../../data/services/range_estimator.dart';
import '../../../data/services/trip_energy_model.dart';

import '../../../core/theme/luxe_theme.dart';
import '../../../core/theme/plan_style.dart';
import '../../../core/widgets/vehicle_photo.dart';
import '../../../data/models/shelly_connection_state.dart';
import '../../../data/services/shelly_connection_coordinator.dart';
import '../../../data/models/vehicle_model.dart';

/// Dashboard hero: the scooter on a lit stage (the vehicle photo shared by
/// every screen, otherwise a platinum line-art scooter whose battery glows
/// with the charge), the name, plate and the battery reading.
class LuxeVehicleHero extends StatefulWidget {
  const LuxeVehicleHero({
    super.key,
    required this.vehicle,
    this.learned,
    this.rangePending = false,
    this.charging = false,
    this.sessionActive = false,
    this.onOpenVehicle,
    this.onCharge,
    this.chargePhase = ChargePhase.charging,
  });

  /// `chargePhaseProvider` of this vehicle (Đang bật ổ… / xe chưa nhận điện).
  final ChargePhase chargePhase;
  final VehicleModel? vehicle;

  /// QA 169: opens the Charge tab from the hero ("Sạc ngay" / "Xem phiên sạc").
  final VoidCallback? onCharge;

  /// QA 151: tapping the photo opens Xe của tôi; the photo flies to the
  /// vehicle's card there (same Hero tag as the garage card).
  final VoidCallback? onOpenVehicle;

  /// QA 149: a charge is running; the % is the charge's estimate.
  final bool charging;

  /// QA 170 R-42: a session runs for this vehicle even without a live
  /// estimate (nothing plugged in yet); the card says so and stops offering
  /// "Sạc ngay".
  final bool sessionActive;

  /// QA 141: the learned model has not answered yet; range shows "—".
  final bool rangePending;

  /// The owner's trained trip model: same km/% as every other screen.
  final TripModelParams? learned;

  @override
  State<LuxeVehicleHero> createState() => _LuxeVehicleHeroState();
}

class _LuxeVehicleHeroState extends State<LuxeVehicleHero>
    with TickerProviderStateMixin {
  late final AnimationController _float = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 6),
  );
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (reduced) {
      _float.stop();
      _enter.value = 1;
    } else if (!_started) {
      // Entrance only: no endless decorative float (LUXE motion rule,
      // Task 125); the scooter rests on its final frame.
      _enter.forward();
    }
    _started = true;
  }

  @override
  void dispose() {
    _float.dispose();
    _enter.dispose();
    super.dispose();
  }

  Widget _openable(Widget photo) {
    final open = widget.onOpenVehicle;
    final id = widget.vehicle?.vehicleId ?? '';
    if (open == null || id.isEmpty) return photo;
    return Semantics(
      button: true,
      label: 'Mở Xe của tôi',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: open,
        // No shared-element flight (owner's choice, 13/11/2026): the garage
        // opens with the normal page transition.
        child: photo,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.vehicle;
    final model = v?.vinfastModelName?.trim().isNotEmpty == true
        ? v!.vinfastModelName!.trim()
        : (v?.vehicleName.trim().isNotEmpty == true ? v!.vehicleName : null);
    final name = v?.nickname?.trim().isNotEmpty == true
        ? v!.nickname!.trim()
        : (model ?? 'Chưa có dữ liệu xe');
    // QA 169: a missing plate is a quiet invitation, not a badge.
    final hasPlate = v?.licensePlate?.trim().isNotEmpty == true;
    final plate = hasPlate ? v!.licensePlate!.trim() : 'Chưa có biển số';
    // Only data the owner actually entered or a charge measured: a vehicle
    // without battery data used to show the model defaults "100% · ~120 km"
    // (Task 125). One field, the same the Charge tab and BatteryBot write.
    final percent = v?.hasBatteryData == true ? v?.currentBattery : null;
    final estimate = v == null || percent == null || widget.rangePending
        ? null
        : estimateRangeKm(v, learned: widget.learned);
    final range = estimate?.round();
    final band = v == null || percent == null || widget.rangePending
        ? null
        : estimateRange(v, learned: widget.learned);
    final updated = widget.charging ? null : _ago(v?.batteryDataUpdatedAt);
    final photo = VehicleImages.forVehicle(v);

    return Semantics(
      container: true,
      label:
          '$name, $plate${percent == null
              ? ''
              : widget.charging
              ? widget.chargePhase == ChargePhase.notDrawing
                    ? ', ổ bật nhưng xe chưa nhận điện, pin ước tính $percent phần trăm'
                    : widget.chargePhase == ChargePhase.starting
                    ? ', đang bật ổ, pin ước tính $percent phần trăm'
                    : ', đang sạc, pin ước tính $percent phần trăm'
              : ', pin $percent phần trăm'}',
      child: LuxeGlass(
        raised: true,
        signature: true,
        // QA 170 (owner's choice): about 420 dp instead of 478, the same
        // layout with a smaller photo and tighter gaps.
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // The model name only above a nickname: without one,
                      // "VINFAST FELIZ / VinFast Feliz" repeated (QA 130).
                      Text(
                        (name != model && model != null ? model : 'Xe của bạn')
                            .toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: LuxeText.eyebrow,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: LuxeColors.text,
                          fontSize: 24,
                          height: 1.15,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.3,
                        ),
                      ),
                      // QA 170 R-23: the plate sits under the name; beside
                      // it, "VinFast Feliz S" lost its "S" to a second line.
                      if (hasPlate)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Container(
                            key: const ValueKey('hero-plate'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: LuxeColors.hairlineStrong,
                              ),
                              color: LuxeColors.glass,
                            ),
                            child: Text(
                              plate,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: LuxeColors.platinum,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.8,
                              ),
                            ),
                          ),
                        ),
                      // QA 169: a missing plate is a quiet invitation.
                      if (!hasPlate && widget.onOpenVehicle != null)
                        TextButton.icon(
                          key: const ValueKey('hero-add-plate'),
                          style: TextButton.styleFrom(
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(48, 48),
                            alignment: Alignment.centerLeft,
                          ),
                          onPressed: widget.onOpenVehicle,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text('Thêm biển số'),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            // A lit studio box (QA 133): a graphite cyclorama with a top
            // spotlight, a floor and a contact shadow, so black wheels and
            // dark paint keep their silhouette instead of sinking into the
            // page's near-black.
            ClipRRect(
              borderRadius: BorderRadius.circular(22),
              child: SizedBox(
                // QA 169: the photo yields room to what the owner acts on.
                // QA 170: 120 (was 150).
                height: 120,
                child: AnimatedBuilder(
                  animation: Listenable.merge([_float, _enter]),
                  builder: (context, _) {
                    final t = _float.value;
                    final e = Curves.easeOutCubic.transform(_enter.value);
                    final bob = 3 * math.sin(t * 2 * math.pi);
                    return Stack(
                      alignment: Alignment.bottomCenter,
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _StagePainter(
                              glow: 0.85 + 0.15 * math.sin(t * 2 * math.pi),
                              // QA 136: the stage light takes the plan.
                              light: PlanStyle.of(context).accent,
                              ambient: PlanStyle.of(context).ambient,
                            ),
                          ),
                        ),
                        Positioned(
                          left: 6,
                          right: 6,
                          bottom: 14,
                          top: 8,
                          child: Opacity(
                            opacity: e,
                            child: Transform.translate(
                              offset: Offset(24 * (1 - e), bob),
                              child: _openable(
                                VehiclePhoto(
                                  url: photo,
                                  reflection: true,
                                  fallback: LuxeScooterArt(
                                    level: (percent ?? 0) / 100,
                                    spin: t,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 10),
            // QA 170 R-08: the range no longer shrinks back (a FittedBox
            // undid the owner's text size); at large text it moves under
            // the %, which keeps its own fit.
            Builder(
              builder: (context) {
                final stacked =
                    MediaQuery.textScalerOf(context).scale(14) >= 14 * 1.3;
                final percentBlock = Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          TweenAnimationBuilder<double>(
                            tween: Tween(end: (percent ?? 0).toDouble()),
                            duration: MediaQuery.disableAnimationsOf(context)
                                ? Duration.zero
                                : const Duration(milliseconds: 1200),
                            curve: LuxeMotion.enter,
                            builder: (context, val, _) => LuxeMetalText(
                              percent == null ? '—' : '${val.round()}',
                              style: const TextStyle(
                                fontSize: 52,
                                height: 1.0,
                                fontWeight: FontWeight.w200,
                                letterSpacing: -1.5,
                                fontFeatures: [ui.FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                          // QA 170 R-23: "—" alone; the thin dash sat
                          // high above a low "%" and read as misaligned.
                          if (percent != null)
                            Text(
                              '%',
                              style: TextStyle(
                                color: context.planAccent,
                                fontSize: 19,
                                fontWeight: FontWeight.w300,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.charging
                          ? HeroChargeStatusRow.estimateLabel(
                              widget.chargePhase,
                            )
                          : widget.sessionActive
                          ? 'Đang sạc · số trước khi cắm'
                          : updated == null
                          ? 'Pin hiện tại'
                          // Device check 26/11: "trước" fell to a line of
                          // its own; the age stays together (no-break spaces).
                          : 'Pin · cập nhật ${updated.replaceAll(' ', '\u00A0')}',
                      style: LuxeText.caption,
                    ),
                  ],
                );
                final rangeEnd = stacked
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.end;
                final rangeAlign = stacked ? TextAlign.start : TextAlign.end;
                final rangeBlock = Column(
                  crossAxisAlignment: rangeEnd,
                  children: [
                    // QA 151: rolls from the old figure to the new one,
                    // like the % beside it.
                    TweenAnimationBuilder<double>(
                      tween: Tween(end: (range ?? 0).toDouble()),
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 1200),
                      curve: LuxeMotion.enter,
                      builder: (context, val, _) => Text(
                        range == null ? '— km' : '${val.round()} km',
                        key: const ValueKey('hero-range'),
                        textAlign: rangeAlign,
                        style: const TextStyle(
                          color: LuxeColors.text,
                          fontSize: 19,
                          fontWeight: FontWeight.w300,
                          fontFeatures: [ui.FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      band == null
                          ? 'Quãng đường ước tính'
                          // The band never splits at the dash (×2 text).
                          : 'Ước tính · ${band.lowKm.round()}\u2060–\u2060${band.highKm.round()}\u00A0km',
                      key: const ValueKey('hero-range-band'),
                      textAlign: rangeAlign,
                      maxLines: 2,
                      style: LuxeText.caption,
                    ),
                  ],
                );
                if (stacked) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      percentBlock,
                      const SizedBox(height: 10),
                      rangeBlock,
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(child: percentBlock),
                    const SizedBox(width: 12),
                    Expanded(child: rangeBlock),
                  ],
                );
              },
            ),
            const SizedBox(height: 10),
            _ChargeBar(level: percent == null ? null : percent / 100),
            const SizedBox(height: 10),
            HeroChargeStatusRow(
              charging: widget.charging || widget.sessionActive,
              onCharge: widget.onCharge,
              phase: widget.chargePhase,
            ),
          ],
        ),
      ),
    );
  }
}

/// Spotlight pool and a platinum pedestal ellipse.
class _StagePainter extends CustomPainter {
  _StagePainter({
    required this.glow,
    required this.light,
    required this.ambient,
  });
  final double glow;
  final Color light;

  /// The plan's backdrop colour (QA 171 C7): the graphite wall leans toward
  /// it, keeping its own lightness so dark wheels still stand out.
  final Color ambient;

  static Color _leaning(Color graphite, Color toward) {
    final mixed = HSLColor.fromColor(Color.lerp(graphite, toward, 0.4)!);
    return mixed
        .withLightness(HSLColor.fromColor(graphite).lightness)
        .toColor();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final rect = Offset.zero & size;
    // Cyclorama: graphite wall falling to a darker floor.
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, h),
          [
            _leaning(const Color(0xFF3B3F46), ambient),
            _leaning(const Color(0xFF2B2E33), ambient),
            _leaning(const Color(0xFF1C1E22), ambient),
          ],
          const [0.0, 0.62, 1.0],
        ),
    );
    // Top spotlight behind the vehicle: the silhouette reads against it.
    final spot = Offset(w / 2, h * 0.36);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.radial(
          spot,
          w * 0.62,
          [
            Color.fromRGBO(255, 255, 255, 0.26 * glow),
            const Color.fromRGBO(255, 255, 255, 0.09),
            const Color(0x00FFFFFF),
          ],
          const [0.0, 0.45, 1.0],
        ),
    );
    // Horizon where the wall meets the floor: a soft light band.
    final horizon = h * 0.70;
    canvas.drawRect(
      Rect.fromLTWH(0, horizon - 10, w, 20),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(0, horizon - 10),
          Offset(0, horizon + 10),
          const [Color(0x00FFFFFF), LuxeColors.hairline, Color(0x00FFFFFF)],
          const [0.0, 0.5, 1.0],
        ),
    );
    // Contact shadow under the wheels.
    final base = Offset(w / 2, h - 20);
    canvas.save();
    canvas.translate(base.dx, base.dy);
    canvas.scale(1, 0.16);
    canvas.drawCircle(
      Offset.zero,
      w * 0.36,
      Paint()
        ..shader = ui.Gradient.radial(Offset.zero, w * 0.36, const [
          Color(0x8C000000),
          Color(0x00000000),
        ]),
    );
    canvas.restore();
    // The emerald floor line of the LUXE stage, kept faint.
    canvas.drawOval(
      Rect.fromCenter(center: base, width: w * 0.62, height: 12),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..shader = ui.Gradient.linear(
          base.translate(-w * 0.31, 0),
          base.translate(w * 0.31, 0),
          [
            light.withValues(alpha: 0),
            light.withValues(alpha: 0.45 * glow),
            light.withValues(alpha: 0),
          ],
          const [0.0, 0.5, 1.0],
        ),
    );
    // Edge vignette so the box sits inside the dark card.
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.radial(
          Offset(w / 2, h * 0.45),
          w * 0.75,
          const [Color(0x00000000), Color(0x40000000)],
          const [0.6, 1.0],
        ),
    );
  }

  @override
  bool shouldRepaint(_StagePainter old) =>
      old.glow != glow || old.light != light || old.ambient != ambient;
}

/// Catalog photo with a soft floor reflection; falls back to the line art.
/// Platinum line-art scooter (side view); the battery under the seat fills
/// with emerald to the current level, wheels carry a spinning highlight.
class LuxeScooterArt extends StatelessWidget {
  const LuxeScooterArt({super.key, required this.level, this.spin = 0});
  final double level;
  final double spin;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: CustomPaint(
      painter: _ScooterPainter(
        level: level.clamp(0.0, 1.0),
        spin: spin,
        accent: context.planAccent,
      ),
    ),
  );
}

class _ScooterPainter extends CustomPainter {
  /// The plan's colour (QA 140).
  final Color accent;

  _ScooterPainter({
    required this.level,
    required this.spin,
    required this.accent,
  });
  final double level;
  final double spin;

  @override
  void paint(Canvas canvas, Size size) {
    // Draw in a 300×160 design box, centred and scaled to fit.
    const w = 300.0, h = 160.0;
    final s = math.min(size.width / w, size.height / h);
    canvas.save();
    canvas.translate((size.width - w * s) / 2, (size.height - h * s) / 2);
    canvas.scale(s);

    final metal = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..shader = ui.Gradient.linear(
        const Offset(0, 20),
        const Offset(300, 150),
        const [
          LuxeColors.platinumHi,
          LuxeColors.platinum,
          LuxeColors.platinumMid,
        ],
        const [0.0, 0.5, 1.0],
      );
    final glass = Paint()..color = const Color(0x12FFFFFF);

    const rear = Offset(70, 124), front = Offset(236, 124);
    const r = 30.0;

    // Body: rear fender → seat → floor → front apron.
    final body = Path()
      ..moveTo(36, 112)
      ..cubicTo(36, 86, 60, 70, 96, 68)
      ..lineTo(150, 66)
      ..cubicTo(166, 66, 170, 76, 170, 88)
      ..lineTo(170, 104)
      ..lineTo(196, 104)
      ..cubicTo(204, 84, 206, 56, 210, 36)
      ..lineTo(222, 34)
      ..cubicTo(226, 60, 236, 84, 258, 104)
      ..cubicTo(266, 112, 266, 120, 262, 124);
    canvas.drawPath(
      Path.from(body)
        ..lineTo(100, 124)
        ..close(),
      glass,
    );
    canvas.drawPath(body, metal);
    // Seat.
    final seat = Path()
      ..moveTo(84, 66)
      ..cubicTo(90, 54, 140, 52, 152, 60);
    canvas.drawPath(seat, metal..strokeWidth = 3);
    metal.strokeWidth = 2.2;
    // Handlebar + mirror + headlight.
    canvas.drawLine(const Offset(214, 36), const Offset(204, 18), metal);
    canvas.drawLine(const Offset(194, 18), const Offset(226, 16), metal);
    canvas.drawCircle(
      const Offset(232, 46),
      5,
      Paint()
        ..color = const Color(0xFFEFF6FF)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    canvas.drawCircle(const Offset(232, 46), 3, Paint()..color = Colors.white);

    // Battery under the seat, filling to the level.
    final battery = RRect.fromLTRBR(92, 78, 156, 98, const Radius.circular(5));
    canvas.drawRRect(battery, Paint()..color = const Color(0x22000000));
    if (level > 0) {
      final fill = RRect.fromLTRBR(
        battery.left + 2,
        battery.top + 2,
        battery.left + 2 + (battery.width - 4) * level,
        battery.bottom - 2,
        const Radius.circular(3),
      );
      canvas.drawRRect(
        fill.inflate(3),
        Paint()
          ..color = accent.withValues(alpha: 0.35)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
      canvas.drawRRect(
        fill,
        Paint()
          ..shader = ui.Gradient.linear(
            fill.outerRect.topLeft,
            fill.outerRect.topRight,
            [Color.lerp(accent, Colors.black, 0.25)!, accent],
          ),
      );
    }
    canvas.drawRRect(
      battery,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = LuxeColors.platinum.withValues(alpha: 0.7),
    );

    // Wheels with a spinning highlight.
    for (final c in [rear, front]) {
      canvas.drawCircle(c, r, Paint()..color = const Color(0xFF101113));
      canvas.drawCircle(c, r, metal);
      canvas.drawCircle(
        c,
        r * 0.55,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2
          ..color = LuxeColors.platinumMid,
      );
      canvas.drawCircle(c, 3, Paint()..color = LuxeColors.platinum);
      final a = spin * 2 * math.pi;
      canvas.drawArc(
        Rect.fromCircle(center: c, radius: r - 1),
        a,
        0.9,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.6
          ..strokeCap = StrokeCap.round
          ..color = Colors.white.withValues(alpha: 0.55),
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ScooterPainter old) =>
      old.level != level || old.spin != spin || old.accent != accent;
}

/// Thin capsule battery bar with an emerald fill and a glowing head.
class _ChargeBar extends StatelessWidget {
  const _ChargeBar({required this.level});

  /// Null: no reading yet. QA 170 R-07: the empty track only; a red head at
  /// the start read as a battery at 0%.
  final double? level;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(end: (level ?? 0).clamp(0.0, 1.0)),
    duration: MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 1200),
    curve: LuxeMotion.enter,
    builder: (context, v, _) => SizedBox(
      height: 8,
      child: LayoutBuilder(
        builder: (context, c) => Stack(
          children: [
            Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                color: const Color(0x14FFFFFF),
              ),
            ),
            if (level != null)
              Container(
                width: math.max(8, c.maxWidth * v),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  gradient: LinearGradient(
                    colors: v <= 0.2
                        ? [
                            Color.lerp(
                              LuxeColors.level(v * 100, context.planAccent),
                              LuxeColors.background,
                              0.45,
                            )!,
                            LuxeColors.level(v * 100, context.planAccent),
                          ]
                        : [context.planAccentDeep, context.planAccent],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: v <= 0.2
                          ? LuxeColors.level(
                              v * 100,
                              context.planAccent,
                            ).withValues(alpha: 0.33)
                          : context.planAccentGlow,
                      blurRadius: 10,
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

/// "1 ngày trước" from a reading time; null when unknown (QA 169).
String? _ago(DateTime? at, [DateTime? now]) {
  if (at == null) return null;
  final minutes = (now ?? DateTime.now()).difference(at).inMinutes;
  if (minutes < 2) return 'vừa xong';
  if (minutes < 60) return '$minutes phút trước';
  if (minutes < 60 * 24) return '${minutes ~/ 60} giờ trước';
  return '${minutes ~/ (60 * 24)} ngày trước';
}

/// QA 169: the charger's state in one line and the way to the Charge tab,
/// so a new owner sees at once whether the scooter can charge. QA 170 R-61:
/// shared by every Overview style.
class HeroChargeStatusRow extends StatelessWidget {
  const HeroChargeStatusRow({
    super.key,
    required this.charging,
    this.onCharge,
    this.phase = ChargePhase.charging,
  });

  final bool charging;
  final VoidCallback? onCharge;

  /// What the running charge does (`chargePhaseProvider`): starting, or the
  /// scooter takes no power (29/11/2026: "Đang sạc" at 3 W with no scooter).
  final ChargePhase phase;

  /// The caption under the % while a charge runs.
  static String estimateLabel(ChargePhase phase) =>
      // The status row below already says "Ổ bật · xe chưa nhận điện".
      phase == ChargePhase.notDrawing ? 'Pin · ước tính' : 'Đang sạc · ước tính';

  @override
  Widget build(BuildContext context) {
    final coordinator = ShellyConnectionCoordinator.shared;
    return StreamBuilder<ShellyConnectionSnapshot>(
      stream: coordinator.states,
      initialData: coordinator.current,
      builder: (context, snapshot) {
        final s = snapshot.data;
        final connected = s?.state == ShellyConnectionFlowState.connected;
        final linked = s?.isLinked == true || connected;
        final (text, dot) = !charging
            ? connected
                  ? ('Ổ Shelly đã kết nối', LuxeColors.emerald)
                  : linked
                  ? ('Ổ Shelly đang mất kết nối', LuxeColors.champagne)
                  : ('Chưa kết nối ổ Shelly', LuxeColors.muted)
            : phase == ChargePhase.starting
            ? ('Đang bật ổ…', LuxeColors.muted)
            : phase == ChargePhase.notDrawing
            ? ('Ổ bật · xe chưa nhận điện', LuxeColors.champagne)
            : ('Đang sạc', LuxeColors.emerald);
        final status = Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                key: const ValueKey('hero-charge-status'),
                style: LuxeText.body.copyWith(color: LuxeColors.muted),
              ),
            ),
          ],
        );
        // QA 170 R-11: no "Sạc ngay" without a linked plug; the Overview's
        // next-step card explains the plug instead.
        final button = onCharge == null || (!linked && !charging)
            ? null
            : FilledButton.icon(
                key: const ValueKey('hero-charge-now'),
                onPressed: onCharge,
                icon: Icon(
                  charging ? Icons.bolt_rounded : Icons.electric_bolt_rounded,
                  size: 18,
                ),
                label: Text(charging ? 'Xem phiên sạc' : 'Sạc ngay'),
              );
        return LayoutBuilder(
          builder: (context, c) {
            // Narrow or large text: the button goes under the line.
            final stacked =
                c.maxWidth < 300 ||
                MediaQuery.textScalerOf(context).scale(1) > 1.3;
            if (button == null) return status;
            if (stacked) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [status, const SizedBox(height: 10), button],
              );
            }
            return Row(
              children: [
                Expanded(child: status),
                const SizedBox(width: 8),
                button,
              ],
            );
          },
        );
      },
    );
  }
}
