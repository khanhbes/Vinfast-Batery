import 'dart:math' as math;
import 'dart:ui';

import 'dashboard_templates.dart';

/// One piece of recognised text and where it sits in the (upright) image.
class OcrToken {
  const OcrToken(this.text, this.box);

  final String text;
  final Rect box;

  @override
  String toString() => 'OcrToken($text, $box)';
}

/// What one camera frame or photo says about the dashboard.
class DashboardLayoutReading {
  const DashboardLayoutReading({
    this.soc,
    this.odoKm,
    this.socBox,
    this.odoBox,
    this.socConfident = false,
    this.odoConfident = false,
    this.socCandidates = const [],
    this.odoCandidates = const [],
    this.tempC,
    this.tempBox,
    this.tempConfident = false,
    this.socConf,
    this.odoConf,
    this.tempConf,
  });

  final int? soc;
  final double? odoKm;

  /// The detector's confidence in each number (0..1); null from the
  /// 7-segment reader, whose numbers never take the fast lock.
  final double? socConf, odoConf, tempConf;

  /// Battery temperature on the cluster ("31°C"), 0–100 (QA 142).
  final int? tempC;
  final Rect? tempBox;
  final bool tempConfident;

  /// Where the numbers were found (upright image coordinates), to draw
  /// them over the camera preview.
  final Rect? socBox;
  final Rect? odoBox;

  /// The % sat right next to the number / the ODO matched its label or
  /// the last known reading.
  final bool socConfident;
  final bool odoConfident;
  final List<int> socCandidates;
  final List<double> odoCandidates;

  bool get isEmpty => soc == null && odoKm == null;
}

/// Reads battery % and ODO from recognised text *with positions*
/// (QA 131). The VinFast Feliz cluster is a seven-segment LCD: "68 %" with
/// a small % on the right, the speed "00 KM/H" in big digits, "ODO" above
/// "48 18" (a gap splits the four digits) with "KM" below, and "31°C".
/// Plain text could not tell those numbers apart; their layout can.
abstract final class DashboardLayoutParser {
  /// Highest ODO step accepted from the last known reading without being
  /// treated as a misread (a long trip between two readings).
  static const double maxOdoJumpKm = 3000;

  /// A digit-sized shape the segment reader could not decode (QA 156).
  static const unreadGlyph = '?';

  /// QA 160: lit segments just left of a number's first digit (QA 159,
  /// the "3" of 37 % lost). Only the % is dropped for it: the ODO and
  /// the temperature have their own lost-digit guards (the last ODO, no
  /// one-digit temperature), and on the owner's 2.1.6 scans they were no
  /// longer found at all.
  static const lostGlyph = '?<';

  static bool isUnread(String text) => text == unreadGlyph || text == lostGlyph;

  static DashboardLayoutReading parse(
    List<OcrToken> tokens, {
    double? lastOdoKm,
  }) {
    final items = [
      for (final t in tokens)
        if (!isUnread(t.text)) _Item.from(t),
    ];
    final percents = items.where((i) => i.isPercent).toList();
    final speedLabels = items.where((i) => i.isSpeedLabel).toList();
    final kmLabels = items.where((i) => i.isKmLabel).toList();
    final odoLabels = items.where((i) => i.isOdoLabel).toList();
    final tempLabels = items.where((i) => i.isTempLabel).toList();
    final numbers = _merge(items.where((i) => i.digits != null).toList());
    if (numbers.isEmpty) return const DashboardLayoutReading();

    final heights = [for (final n in numbers) n.box.height]..sort();
    // Lower median: with two numbers (battery + speed) the upper one would
    // be the speed itself and never stand out.
    final medianHeight = heights[(heights.length - 1) ~/ 2];

    bool isSpeed(_Item n) {
      if (n.inlineSpeed) return true;
      for (final label in speedLabels) {
        if (_rightOf(label, n, maxGap: 3) && _sameRow(n, label, tolerance: 1)) {
          return true;
        }
      }
      // The speed digits are by far the largest on the cluster.
      return n.digits!.length <= 3 &&
          numbers.length > 1 &&
          n.box.height > medianHeight * 1.7;
    }

    bool isTemp(_Item n) {
      if (n.inlineTemp) return true;
      for (final label in tempLabels) {
        // The "°" may be missing: "31" … "C" stand well apart.
        if (_rightOf(label, n, maxGap: 2.0) && _sameRow(n, label)) return true;
      }
      return false;
    }

    // ── Battery % ────────────────────────────────────────────────────────
    final socs = <({int value, Rect box, double score})>[];
    for (final n in numbers) {
      if (n.digits!.length > 3 || n.digits!.contains('.')) continue;
      final value = int.tryParse(n.digits!);
      if (value == null || value > 100) continue;
      if (isSpeed(n) || isTemp(n)) continue;
      var score = 0.0;
      if (n.inlinePercent) score += 3;
      for (final p in percents) {
        if (_rightOf(p, n, maxGap: 1.6) && _verticalOverlap(n, p)) {
          score += 3;
          break;
        }
      }
      if (score > 0) socs.add((value: value, box: n.box, score: score));
    }
    socs.sort((a, b) => b.score.compareTo(a.score));

    // ── ODO ──────────────────────────────────────────────────────────────
    final socBoxes = {for (final s in socs) s.box};
    final odos = <({double value, Rect box, double score, bool anchored})>[];
    for (final n in numbers) {
      if (socBoxes.contains(n.box) || n.inlinePercent) continue;
      if (isSpeed(n) || isTemp(n)) continue;
      final value = double.tryParse(n.digits!);
      if (value == null || value < 0 || value > maxOdoKm) continue;
      final digitCount = n.digits!.replaceAll('.', '').length;
      var score = 0.0;
      var anchored = false;
      for (final label in odoLabels) {
        if (_labelAboveOrLeft(label, n)) {
          score += 3;
          anchored = true;
          break;
        }
      }
      for (final label in kmLabels) {
        if (_labelBelow(label, n) ||
            (_rightOf(label, n, maxGap: 2) &&
                _sameRow(n, label, tolerance: 1))) {
          score += 2;
          anchored = true;
          break;
        }
      }
      if (digitCount >= 3 && digitCount <= 6) score += 1;
      if (digitCount <= 2 && !anchored) continue;
      final last = lastOdoKm;
      if (last != null && last > 0) {
        if (value < last - 1) {
          score -= 6; // the odometer never goes back
        } else if (value <= last + maxOdoJumpKm) {
          score += 3;
          anchored = true;
        } else {
          score -= 2;
        }
      }
      if (score > 0) {
        odos.add((value: value, box: n.box, score: score, anchored: anchored));
      }
    }
    odos.sort((a, b) => b.score.compareTo(a.score));

    var soc = socs.isEmpty ? null : socs.first;
    final odo = odos.isEmpty ? null : odos.first;

    // The small "%" is often not recognised on an LCD: then the battery is
    // the largest remaining 1–3 digit number ≤ 100 that is not the speed,
    // the temperature or the ODO. Weak on its own; frames still vote and
    // the owner checks it before saving.
    if (soc == null) {
      final rest = [
        for (final n in numbers)
          if (n.box != odo?.box &&
              !n.inlinePercent &&
              !n.digits!.contains('.') &&
              n.digits!.length <= 3 &&
              !isSpeed(n) &&
              !isTemp(n) &&
              (int.tryParse(n.digits!) ?? 999) <= 100 &&
              // Same digit size as the ODO when there is one (the Feliz
              // prints both alike): drops stray strokes and small glyphs.
              (odo == null ||
                  (n.box.height >= 0.7 * odo.box.height &&
                      n.box.height <= 1.45 * odo.box.height)))
            n,
      ]..sort((a, b) => b.box.height.compareTo(a.box.height));
      if (rest.isNotEmpty) {
        final n = rest.first;
        soc = (value: int.parse(n.digits!), box: n.box, score: 0.5);
      }
    }

    // A lone 3–6 digit number left after % / speed / °C is the ODO even
    // without a readable "ODO"/"KM" label.
    final lone =
        odo != null &&
        odos.length == 1 &&
        odo.value >= 100 &&
        odo.value == odo.value.roundToDouble();

    // QA 142: the battery temperature ("31°C"), 0–100.
    _Item? temp;
    for (final n in numbers) {
      if (!isTemp(n) || n.digits!.contains('.') || n.digits!.length > 3) {
        continue;
      }
      final value = int.tryParse(n.digits!);
      if (value != null && value <= 100) {
        temp = n;
        break;
      }
    }
    return DashboardLayoutReading(
      soc: soc?.value,
      odoKm: odo?.value,
      socBox: soc?.box,
      odoBox: odo?.box,
      socConfident: soc != null && soc.score >= 3,
      odoConfident: odo != null && ((odo.anchored && odo.score >= 3) || lone),
      socCandidates: {for (final s in socs) s.value}.toList(),
      odoCandidates: {for (final o in odos) o.value}.take(4).toList(),
      tempC: temp == null ? null : int.parse(temp.digits!),
      tempBox: temp?.box,
      tempConfident: temp != null,
    );
  }

  /// Highest values a cluster shows (QA 142): ODO 0–999 999 km, battery and
  /// temperature 0–100.
  static const maxOdoKm = 999999.0;

  /// Height of a %, ODO or temperature digit as a share of the glass
  /// (QA 149): the owner's frames are 7–11 %, the speed 19–24 %.
  static const minDigitHeight = 0.05;
  static const maxDigitHeight = 0.16;

  /// The most an ODO may run ahead of the last known one (QA 149).
  static const maxOdoLeapKm = 3000.0;

  /// QA 159: the glass from the speed digits, the largest on the cluster:
  /// their height gives the glass's size, their right edge and top its
  /// place (a one-digit speed is as tall, only narrower). One estimate per
  /// threshold pass, the median of them; null when no pass has them or the
  /// result is not where the owner aims ([window]).
  static Rect? locateGlass(
    List<List<OcrToken>> passes, {
    required DashboardTemplate template,
    required Rect window,
  }) {
    final speed = template.speed;
    if (speed == null) return null;
    final digits = RegExp(r'^\d{1,2}$');
    final found = <Rect>[];
    for (final pass in passes) {
      final numbers = [
        for (final t in pass)
          if (digits.hasMatch(t.text)) t,
      ]..sort((a, b) => b.box.height.compareTo(a.box.height));
      if (numbers.length < 2) continue;
      final tallest = numbers.first;
      final rest = [for (final t in numbers.skip(1)) t.box.height]..sort();
      if (tallest.box.height < 1.5 * rest[rest.length ~/ 2]) continue;
      final h = tallest.box.height / speed.height;
      if (h < 0.35 * window.height || h > 1.4 * window.height) continue;
      final w = h * template.aspect;
      found.add(
        Rect.fromLTWH(
          tallest.box.right - speed.right * w,
          tallest.box.top - speed.top * h,
          w,
          h,
        ),
      );
    }
    if (found.isEmpty) return null;
    double middle(double Function(Rect) of) {
      final values = [for (final r in found) of(r)]..sort();
      return values[values.length ~/ 2];
    }

    final glass = Rect.fromLTWH(
      middle((r) => r.left),
      middle((r) => r.top),
      middle((r) => r.width),
      middle((r) => r.height),
    );
    return window.contains(glass.center) ? glass : null;
  }

  /// QA 156: where the template's glass really is. The owner holds the
  /// phone roughly on the outline, never exactly: a window a little low
  /// put the temperature "31" in the ODO zone (ODO read 31, or
  /// 481831). The numbers themselves say where the glass is: the speed
  /// digits are the tall ones in the middle, the "C" ends the bottom
  /// row, the "%" follows the top-left number. Of the windows around
  /// [window] (moved up to 16 % of its size, 0.75 to 1.3 times as big),
  /// the one that puts the most of these in their zones wins; ties stay
  /// with the window nearest the guide.
  static Rect fitWindow(
    List<List<OcrToken>> passes, {
    required DashboardTemplate template,
    required Rect window,
  }) => fitWindowScored(passes, template: template, window: window).window;

  /// [fitWindow] with how many of the numbers and marks the winner puts
  /// in their zones (QA 160: two starting guesses are compared by it).
  static ({Rect window, double score}) fitWindowScored(
    List<List<OcrToken>> passes, {
    required DashboardTemplate template,
    required Rect window,
  }) {
    final digit = RegExp(r'\d');
    final tokens = [
      for (final p in passes)
        for (final t in p)
          if (!isUnread(t.text)) t,
    ];
    if (tokens.isEmpty) return (window: window, score: 0);
    // QA 159: the owner's real scan had the glass at 60 % of the window.
    const scales = [0.5, 0.58, 0.67, 0.75, 0.84, 0.92, 1.0, 1.08, 1.18, 1.3];
    var best = window;
    var bestScore = double.negativeInfinity;
    for (final scale in scales) {
      final w = window.width * scale, h = window.height * scale;
      for (var ix = -4; ix <= 4; ix++) {
        for (var iy = -4; iy <= 4; iy++) {
          final candidate = Rect.fromCenter(
            center: window.center.translate(
              ix * 0.04 * window.width,
              iy * 0.04 * window.height,
            ),
            width: w,
            height: h,
          );
          Rect zone(Rect z) => Rect.fromLTRB(
            candidate.left + z.left * w,
            candidate.top + z.top * h,
            candidate.left + z.right * w,
            candidate.top + z.bottom * h,
          );
          final soc = zone(template.soc), odo = zone(template.odo);
          final temp = zone(template.temp), speed = zone(template.ignore);
          var socHit = false, odoHit = false, tempHit = false;
          var speedHit = false, cHit = false, percentHit = false;
          var misplaced = 0;
          for (final t in tokens) {
            final c = t.box.center;
            final share = t.box.height / h;
            final small = share >= minDigitHeight && share <= maxDigitHeight;
            final isDigit = digit.hasMatch(t.text);
            final hasC = t.text.contains('C');
            if (t.text == '%') {
              // Just right of the % zone, on its row.
              if (c.dx > soc.center.dx &&
                  c.dx < soc.right + 0.10 * w &&
                  c.dy > soc.top &&
                  c.dy < soc.bottom + 0.03 * h) {
                percentHit = true;
              }
              continue;
            }
            if (!isDigit) continue;
            if (speed.contains(c)) {
              if (share > 0.17 && share < 0.30) speedHit = true;
              continue;
            }
            if (share >= 0.17) {
              // Speed-sized digits outside the speed zone.
              if (soc.contains(c) || odo.contains(c) || temp.contains(c)) {
                misplaced++;
              }
              continue;
            }
            if (!small) continue;
            if (temp.contains(c)) {
              tempHit = true;
              if (hasC) cHit = true;
            } else if (soc.contains(c)) {
              socHit = true;
              if (hasC) misplaced++;
            } else if (odo.contains(c)) {
              odoHit = true;
              if (hasC) misplaced++;
            }
          }
          final score =
              (socHit ? 1.0 : 0) +
              (odoHit ? 1.0 : 0) +
              (tempHit ? 1.0 : 0) +
              (speedHit ? 1.5 : 0) +
              (cHit ? 1.5 : 0) +
              (percentHit ? 1.0 : 0) -
              2.0 * misplaced -
              // Nearest the guide on a tie.
              0.02 * (ix.abs() + iy.abs()) -
              0.3 * (scale - 1).abs();
          if (score > bestScore) {
            bestScore = score;
            best = candidate;
          }
        }
      }
    }
    return (window: best, score: bestScore);
  }

  /// Reads the numbers by zone when the owner lined the cluster up with
  /// [template] (QA 142). [window] is the template's glass inside the
  /// image the [tokens] come from. Each zone's digits are joined left to
  /// right ("48 18" → 4818) and range-checked; a zone that read nothing
  /// keeps what the layout rules found ([parse]).
  static DashboardLayoutReading parseTemplate(
    List<OcrToken> tokens, {
    required DashboardTemplate template,
    required Rect window,
    double? lastOdoKm,
  }) {
    final layout = parse(tokens, lastOdoKm: lastOdoKm);
    Rect zone(Rect z) => Rect.fromLTRB(
      window.left + z.left * window.width,
      window.top + z.top * window.height,
      window.left + z.right * window.width,
      window.top + z.bottom * window.height,
    );
    final ignore = zone(template.ignore);
    // QA 149: the %, ODO and temperature digits stand 7–11 % of the glass
    // tall on the owner's frames, the speed 19–24 %, specks under 5 %. A
    // frame lined up a little off put the speed's "00" in the % zone.
    bool digitSized(Rect box) =>
        box.height >= minDigitHeight * window.height &&
        box.height <= maxDigitHeight * window.height;
    // QA 156: a zone with an unread digit in line with its number has
    // lost a digit ("68" → "8"). No number beats a wrong one.
    final broken = <Rect>{};
    ({String digits, Rect box})? read(Rect area, {bool lostBlocks = false}) {
      final inside = [
        for (final t in tokens)
          if (area.contains(t.box.center) &&
              !ignore.contains(t.box.center) &&
              digitSized(t.box) &&
              RegExp(r'\d').hasMatch(t.text))
            t,
      ]..sort((a, b) => a.box.left.compareTo(b.box.left));
      if (inside.isEmpty) return null;
      // QA 156: one number is one row. Two rows in a zone (the ODO and
      // the temperature under it) were joined into "481831": keep the
      // row with the most digits.
      final rows = <List<OcrToken>>[];
      for (final t in inside) {
        final row = rows.where(
          (r) =>
              (r.first.box.center.dy - t.box.center.dy).abs() <
              0.5 * math.max(r.first.box.height, t.box.height),
        );
        row.isEmpty ? rows.add([t]) : row.first.add(t);
      }
      if (rows.length > 1) {
        int count(List<OcrToken> r) => r
            .map((t) => t.text.replaceAll(RegExp(r'\D'), '').length)
            .reduce((a, b) => a + b);
        rows.sort((a, b) => count(b).compareTo(count(a)));
        if (count(rows[0]) == count(rows[1])) return null;
        inside
          ..clear()
          ..addAll(rows.first);
      }
      // QA 156: the digits of one number stand equally tall. A piece much
      // taller than the rest is two glyphs run together by glare ("18"
      // with the label under it decoded as a "9": ODO 4818 read 489).
      final tall = [for (final t in inside) t.box.height]..sort();
      if (tall.last > 1.3 * tall[(tall.length - 1) ~/ 2]) {
        broken.add(area);
        return null;
      }
      final digits = inside
          .map((t) => t.text.replaceAll(RegExp(r'\D'), ''))
          .join();
      if (digits.isEmpty) return null;
      var box = inside.first.box;
      for (final t in inside.skip(1)) {
        box = box.expandToInclude(t.box);
      }
      final digitH =
          inside.map((t) => t.box.height).reduce((a, b) => a + b) /
          inside.length;
      for (final t in tokens) {
        final blocks =
            t.text == unreadGlyph || (lostBlocks && t.text == lostGlyph);
        if (!blocks || ignore.contains(t.box.center)) continue;
        final overlap =
            math.min(t.box.bottom, box.bottom) - math.max(t.box.top, box.top);
        if (area.inflate(0.03 * window.width).contains(t.box.center) &&
            t.box.height >= 0.6 * digitH &&
            t.box.height <= 1.5 * digitH &&
            overlap >= 0.5 * math.min(t.box.height, box.height) &&
            // Beside the number, within about two digits of it.
            t.box.right >= box.left - 1.6 * digitH &&
            t.box.left <= box.right + 1.6 * digitH) {
          broken.add(area);
          return null;
        }
      }
      return (digits: digits, box: box);
    }

    final socZone = zone(template.soc);
    final odoZone = zone(template.odo);
    final tempZone = zone(template.temp);
    final socRead = read(socZone, lostBlocks: true);
    final odoRead = read(odoZone);
    final tempRead = read(tempZone);

    int? percent(String? digits) {
      if (digits == null || digits.isEmpty || digits.length > 3) return null;
      final value = int.tryParse(digits);
      return value != null && value <= 100 ? value : null;
    }

    final soc = percent(socRead?.digits);
    // QA 157: a one-digit temperature is a lost digit ("6" of 26 was
    // saved with a charge), not a reading.
    final tempValue = percent(tempRead?.digits);
    final temp = tempValue != null && tempValue < 10 ? null : tempValue;
    double? odo;
    final odoDigits = odoRead?.digits;
    if (odoDigits != null && odoDigits.length <= 6) {
      final value = double.tryParse(odoDigits);
      final last = lastOdoKm;
      // The odometer never goes back; a short read of a long ODO ("48"
      // of "4818") is a lost digit, not a reading.
      final shrunk =
          value != null &&
          last != null &&
          last >= 100 &&
          odoDigits.length < last.round().toString().length;
      // QA 149: and it does not leap: a wrong first digit read "4818" as
      // "9818". Far beyond the last ODO is a misread, not a ride.
      final leap =
          value != null &&
          last != null &&
          last > 0 &&
          value > last + maxOdoLeapKm;
      if (value != null &&
          value <= maxOdoKm &&
          !shrunk &&
          !leap &&
          (last == null || last <= 0 || value >= last - 1)) {
        odo = value;
      }
    }
    // A layout-rule number only counts near its own zone: "168" in the %
    // zone is not an ODO because no other number was found.
    final slack = window.shortestSide * 0.06;
    bool near(Rect? box, Rect z) =>
        box != null &&
        zone(z).inflate(slack).contains(box.center) &&
        digitSized(box);
    final layoutSoc =
        !broken.contains(socZone) && near(layout.socBox, template.soc)
        ? layout.soc
        : null;
    final layoutOdo =
        !broken.contains(odoZone) && near(layout.odoBox, template.odo)
        ? layout.odoKm
        : null;
    final layoutTemp =
        !broken.contains(tempZone) && near(layout.tempBox, template.temp)
        ? layout.tempC
        : null;
    return DashboardLayoutReading(
      soc: soc ?? layoutSoc,
      odoKm: odo ?? layoutOdo,
      socBox: soc != null ? socRead!.box : layout.socBox,
      odoBox: odo != null ? odoRead!.box : layout.odoBox,
      // Inside its zone a number is as good as one next to its label.
      socConfident: soc != null || (layoutSoc != null && layout.socConfident),
      odoConfident: odo != null || (layoutOdo != null && layout.odoConfident),
      socCandidates: {?soc, ?layoutSoc}.toList(),
      odoCandidates: {?odo, ?layoutOdo}.toList(),
      tempC: temp ?? layoutTemp,
      tempBox: temp != null ? tempRead!.box : layout.tempBox,
      tempConfident:
          temp != null || (layoutTemp != null && layout.tempConfident),
    );
  }

  /// One frame read with several thresholds → one reading (QA 135).
  /// Each pass votes for its % and ODO (a confident one counts double); a
  /// longer number that contains a shorter one ("68" ⊃ "8", "4818" ⊃
  /// "48") takes its votes, because a segment pass loses a digit far more
  /// often than it invents one.
  static DashboardLayoutReading combine(List<DashboardLayoutReading> passes) {
    if (passes.isEmpty) return const DashboardLayoutReading();
    if (passes.length == 1) return passes.single;
    final soc = _consensus<int>([
      for (final p in passes)
        if (p.soc != null) (p.soc!, p.socConfident, p.socBox),
    ], (v) => '$v');
    final odo = _consensus<double>([
      for (final p in passes)
        if (p.odoKm != null) (p.odoKm!, p.odoConfident, p.odoBox),
    ], _odoDigits);
    final temp = _consensus<int>([
      for (final p in passes)
        if (p.tempC != null) (p.tempC!, p.tempConfident, p.tempBox),
    ], (v) => '$v');
    return DashboardLayoutReading(
      soc: soc?.value,
      odoKm: odo?.value,
      socBox: soc?.box,
      odoBox: odo?.box,
      socConfident: soc?.confident ?? false,
      odoConfident: odo?.confident ?? false,
      socCandidates: {for (final p in passes) ...p.socCandidates}.toList(),
      odoCandidates: {
        for (final p in passes) ...p.odoCandidates,
      }.take(4).toList(),
      tempC: temp?.value,
      tempBox: temp?.box,
      tempConfident: temp?.confident ?? false,
    );
  }

  static String _odoDigits(double v) =>
      v == v.roundToDouble() ? v.round().toString() : '$v';

  /// [longer] holds all of [shorter]'s digits at its start or end.
  static bool contains(String longer, String shorter) =>
      longer.length > shorter.length &&
      (longer.startsWith(shorter) || longer.endsWith(shorter));

  static ({T value, Rect? box, bool confident})? _consensus<T>(
    List<(T, bool, Rect?)> votes,
    String Function(T) digits,
  ) {
    if (votes.isEmpty) return null;
    final score = <T, double>{};
    final confident = <T, bool>{};
    final boxes = <T, Rect?>{};
    for (final (value, sure, box) in votes) {
      score[value] = (score[value] ?? 0) + (sure ? 2 : 1);
      confident[value] = (confident[value] ?? false) || sure;
      boxes[value] ??= box;
    }
    // Absorb: the shorter value's votes go to the longest that contains it.
    final values = score.keys.toList()
      ..sort((a, b) => digits(b).length.compareTo(digits(a).length));
    for (final short in values.reversed.toList()) {
      final host = values.firstWhere(
        (long) => contains(digits(long), digits(short)),
        orElse: () => short,
      );
      if (host == short) continue;
      score[host] = score[host]! + score[short]!;
      confident[host] = confident[host]! || confident[short]!;
      score[short] = 0;
    }
    final best = score.entries.reduce((a, b) => a.value >= b.value ? a : b);
    if (best.value <= 0) return null;
    // QA 156: passes that disagree on a digit ("68" at one threshold,
    // "63" at another) mean a segment is on the edge. A number with as
    // many digits and at least half the winner's votes voids the frame;
    // the next one is a fifth of a second away.
    for (final other in score.entries) {
      if (other.key == best.key || other.value <= 0) continue;
      // (A shorter number inside the winner has already given it its
      // votes; what is left here really is another number.)
      if (other.value * 2 >= best.value) {
        return null;
      }
    }
    // Two or more passes agreeing is as good as a % / label next to it.
    final sure = confident[best.key]! || best.value >= 3;
    return (value: best.key, box: boxes[best.key], confident: sure);
  }

  /// Joins digit groups on one row separated by a segment gap ("48 18").
  static List<_Item> _merge(List<_Item> numbers) {
    final sorted = [...numbers]
      ..sort((a, b) => a.box.left.compareTo(b.box.left));
    final out = <_Item>[];
    for (final item in sorted) {
      final joined = out.indexWhere((prev) {
        final h = math.max(prev.box.height, item.box.height);
        final ratio = item.box.height / prev.box.height;
        final gap = item.box.left - prev.box.right;
        return _sameRow(prev, item) &&
            ratio > 0.7 &&
            ratio < 1.43 &&
            gap > -0.3 * h &&
            gap < 1.6 * h &&
            !prev.inlinePercent &&
            !prev.inlineTemp &&
            !prev.inlineSpeed;
      });
      if (joined < 0) {
        out.add(item);
      } else {
        out[joined] = out[joined].join(item);
      }
    }
    return out;
  }

  static bool _sameRow(_Item a, _Item b, {double tolerance = 0.45}) {
    final h = math.max(a.box.height, b.box.height);
    return (a.box.center.dy - b.box.center.dy).abs() < tolerance * h;
  }

  static bool _verticalOverlap(_Item a, _Item b) =>
      b.box.center.dy > a.box.top - 0.2 * a.box.height &&
      b.box.center.dy < a.box.bottom + 0.2 * a.box.height;

  /// [label] starts just right of [n].
  static bool _rightOf(_Item label, _Item n, {required double maxGap}) {
    final gap = label.box.left - n.box.right;
    return gap > -0.4 * n.box.height && gap < maxGap * n.box.height;
  }

  /// "ODO" printed above (and usually left of) the ODO digits.
  static bool _labelAboveOrLeft(_Item label, _Item n) {
    final h = n.box.height;
    final above = n.box.top - label.box.bottom;
    final horizontal =
        label.box.right > n.box.left - 2.5 * h && label.box.left < n.box.right;
    if (above > -0.5 * h && above < 1.6 * h && horizontal) return true;
    // Or on the same row, just left of the digits.
    return _sameRow(n, label, tolerance: 0.8) &&
        n.box.left - label.box.right > -0.3 * h &&
        n.box.left - label.box.right < 2.5 * h;
  }

  /// "KM" printed right under the ODO digits.
  static bool _labelBelow(_Item label, _Item n) {
    final h = n.box.height;
    final below = label.box.top - n.box.bottom;
    return below > -0.4 * h &&
        below < 1.3 * h &&
        label.box.center.dx > n.box.left - 0.3 * h &&
        label.box.center.dx < n.box.right + 0.3 * h;
  }
}

/// A token after seven-segment clean-up.
class _Item {
  _Item({
    required this.box,
    this.digits,
    this.isPercent = false,
    this.isSpeedLabel = false,
    this.isKmLabel = false,
    this.isOdoLabel = false,
    this.isTempLabel = false,
    this.inlinePercent = false,
    this.inlineSpeed = false,
    this.inlineTemp = false,
  });

  final Rect box;
  final String? digits;
  final bool isPercent;
  final bool isSpeedLabel;
  final bool isKmLabel;
  final bool isOdoLabel;
  final bool isTempLabel;
  final bool inlinePercent;
  final bool inlineSpeed;
  final bool inlineTemp;

  /// Seven-segment glyphs ML Kit reads as letters.
  static const _segment = {
    'O': '0', 'D': '0', 'Q': '0', 'U': '0', //
    'I': '1', 'L': '1', '|': '1', '!': '1', 'J': '1', ']': '1', '[': '1',
    'Z': '2', 'S': '5', 'G': '6', 'B': '8', 'T': '7', 'A': '4', 'Y': '4',
  };
  static const _lower = {'b': '6', 'g': '9', 'q': '9', 'l': '1', 'o': '0'};

  // Needs the D: a real "000" odometer must stay a number.
  static final _odoLabel = RegExp(r'^[O0Q]D[O0Q]$');
  // "KM/H" is read as KMH, KMIH, KMIM, KM/ …
  static final _speedLabel = RegExp(r'^K[MN][/|I1L\]?[HM]$|^K[MN]/$');
  static final _kmLabel = RegExp(r'^K[MN]$');
  static final _tempLabel = RegExp(r'^°?[C€]$|^°$');
  static final _tempInline = RegExp(
    r'^[0-9OIL|ZSBGTA ]{1,3}\s*°\s*[C€]?$|^[0-9OIL|ZSBGTA]{1,3}\s*[C€]$',
  );

  factory _Item.from(OcrToken token) {
    final raw = token.text.trim();
    final upper = raw.toUpperCase();
    final compact = upper.replaceAll(' ', '');
    if (compact == '%') return _Item(box: token.box, isPercent: true);
    if (_odoLabel.hasMatch(compact)) {
      return _Item(box: token.box, isOdoLabel: true);
    }
    if (_speedLabel.hasMatch(compact)) {
      return _Item(box: token.box, isSpeedLabel: true);
    }
    if (_kmLabel.hasMatch(compact)) {
      return _Item(box: token.box, isKmLabel: true);
    }
    if (_tempLabel.hasMatch(compact)) {
      return _Item(box: token.box, isTempLabel: true);
    }
    var body = raw;
    var inlinePercent = false;
    var inlineSpeed = false;
    var inlineTemp = false;
    if (body.endsWith('%')) {
      inlinePercent = true;
      body = body.substring(0, body.length - 1);
    } else if (RegExp(r'K[MN]/?H$', caseSensitive: false).hasMatch(body)) {
      inlineSpeed = true;
      body = body.replaceAll(RegExp(r'K[MN]/?H$', caseSensitive: false), '');
    } else if (_tempInline.hasMatch(compact)) {
      inlineTemp = true;
      body = body.replaceAll(RegExp(r'[°C€c]'), '');
    }
    final digits = digitize(body);
    if (digits == null) return _Item(box: token.box);
    return _Item(
      box: token.box,
      digits: digits,
      inlinePercent: inlinePercent,
      inlineSpeed: inlineSpeed,
      inlineTemp: inlineTemp,
    );
  }

  /// Digits of a token that is mostly digits (letters fixed as segments),
  /// or null for words such as "ECO".
  static String? digitize(String text) {
    final chars = text.replaceAll(RegExp(r'\s'), '').split('');
    if (chars.isEmpty || chars.length > 8) return null;
    var real = 0;
    final out = StringBuffer();
    for (final c in chars) {
      if (RegExp(r'[0-9]').hasMatch(c)) {
        real++;
        out.write(c);
      } else if (c == '.' || c == ',') {
        out.write('.');
      } else if (_lower.containsKey(c)) {
        out.write(_lower[c]);
      } else if (_segment.containsKey(c.toUpperCase())) {
        out.write(_segment[c.toUpperCase()]);
      } else {
        return null;
      }
    }
    // A word made only of look-alike letters ("ECO" fails above, "SOS",
    // "BOOT") must carry at least one real digit unless it is short.
    if (real == 0 && chars.length > 2) return null;
    var value = out.toString();
    if (value.startsWith('.') || value.endsWith('.')) {
      value = value.replaceAll('.', '');
    }
    if ('.'.allMatches(value).length > 1) value = value.replaceAll('.', '');
    return value.isEmpty ? null : value;
  }

  _Item join(_Item other) => _Item(
    box: box.expandToInclude(other.box),
    digits: '${digits ?? ''}${other.digits ?? ''}',
    inlinePercent: other.inlinePercent,
    inlineSpeed: other.inlineSpeed,
    inlineTemp: other.inlineTemp,
  );
}

/// Locks a value once several frames agree (QA 131): one frame can misread
/// a segment through glare; the same number in 4 of the last 8 frames, most
/// frames that saw a number, and 2 votes clear of any other reading
/// (QA 149: 3 of 6 locked "63" for the owner's 68 % when the two split) is
/// what the dashboard says.
///
/// Fast lock (28/11/2026): the detector's number read the same in
/// [fastFrames] frames in a row, each at confidence ≥ [fastConf], with no
/// other number in the window, locks without waiting for [needed] votes.
class DashboardScanVote {
  DashboardScanVote({
    this.window = 8,
    this.needed = 4,
    this.margin = 2,
    this.fastFrames = 3,
    this.fastConf = 0.9,
  });

  final int window;
  final int needed;

  /// Votes the winner must be ahead of the runner-up.
  final int margin;
  final int fastFrames;
  final double fastConf;
  final List<int?> _socs = [];
  final List<double?> _odos = [];
  final List<int?> _temps = [];
  final List<double?> _socConfs = [];
  final List<double?> _odoConfs = [];
  final List<double?> _tempConfs = [];

  /// Battery temperature (QA 142): voted like the %, but the scan finishes
  /// on % and ODO; an unlocked temperature hands over its latest reading.
  int? tempLocked;
  int? tempSeen;

  int? socLocked;
  double? odoLocked;

  /// The latest reading of each field, for the "reading…" preview.
  int? socSeen;
  double? odoSeen;

  void add(DashboardLayoutReading reading) {
    _push(_socs, reading.soc);
    _push(_socConfs, reading.soc == null ? null : reading.socConf);
    // Only anchored ODO values vote (label, "KM" or the last reading).
    final odo = reading.odoConfident ? reading.odoKm : null;
    _push(_odos, odo);
    _push(_odoConfs, odo == null ? null : reading.odoConf);
    socSeen = reading.soc ?? socSeen;
    odoSeen = reading.odoKm ?? odoSeen;
    socLocked ??= _fast(_socs, _socConfs) ?? _winner(_socs, strictShort: true);
    odoLocked ??= _fast(_odos, _odoConfs) ?? _winner(_odos);
    _push(_temps, reading.tempC);
    _push(_tempConfs, reading.tempC == null ? null : reading.tempConf);
    tempSeen = reading.tempC ?? tempSeen;
    tempLocked ??= _fast(_temps, _tempConfs) ?? _winner(_temps);
  }

  /// How close each number is to locking, 0..1 (1 once locked): the
  /// leading value's votes against [needed], or its sure streak against
  /// [fastFrames], whichever is further along.
  double get socProgress => socLocked != null ? 1 : _progress(_socs, _socConfs);
  double get odoProgress => odoLocked != null ? 1 : _progress(_odos, _odoConfs);
  double get tempProgress =>
      tempLocked != null ? 1 : _progress(_temps, _tempConfs);

  double _progress<T>(List<T?> values, List<double?> confs) {
    final counts = <T, int>{};
    for (final v in values) {
      if (v != null) counts[v] = (counts[v] ?? 0) + 1;
    }
    if (counts.isEmpty) return 0;
    final lead = counts.values.reduce(math.max);
    final votes = lead / needed;
    final streak = _streak(values, confs) / fastFrames;
    return math.min(0.95, math.max(votes, streak));
  }

  /// Sure frames in a row at the end with the same value.
  int _streak<T>(List<T?> values, List<double?> confs) {
    if (values.isEmpty) return 0;
    final last = values.last;
    if (last == null) return 0;
    var n = 0;
    for (var i = values.length - 1; i >= 0; i--) {
      final c = confs[i];
      if (values[i] != last || c == null || c < fastConf) break;
      n++;
    }
    return n;
  }

  T? _fast<T>(List<T?> values, List<double?> confs) {
    if (_streak(values, confs) < fastFrames) return null;
    final last = values.last as T;
    // Any other number in view (a lost digit, a rival) waits for the vote.
    for (final v in values) {
      if (v != null && v != last) return null;
    }
    return last;
  }

  /// The temperature to hand over: locked, else the latest seen.
  int? get temp => tempLocked ?? tempSeen;

  bool get bothLocked => socLocked != null && odoLocked != null;
  bool get anyLocked => socLocked != null || odoLocked != null;

  void reset() {
    _socs.clear();
    _odos.clear();
    _temps.clear();
    _socConfs.clear();
    _odoConfs.clear();
    _tempConfs.clear();
    socLocked = null;
    odoLocked = null;
    socSeen = null;
    odoSeen = null;
    tempLocked = null;
    tempSeen = null;
  }

  void _push<T>(List<T?> list, T? value) {
    list.add(value);
    if (list.length > window) list.removeAt(0);
  }

  T? _winner<T>(List<T?> list, {bool strictShort = false}) {
    final counts = <T, int>{};
    var seen = 0;
    for (final v in list) {
      if (v == null) continue;
      seen++;
      counts[v] = (counts[v] ?? 0) + 1;
    }
    if (counts.isEmpty) return null;
    // QA 135: "8" when another frame read "68" is the same reading with a
    // lost digit, never a rival: it counts for "68". A short value that a
    // longer one contains cannot win while that longer one is in view (the
    // owner's 68 % locked as 8 % because the "6" failed first).
    String digits(T v) =>
        v is double && v == v.roundToDouble() ? v.round().toString() : '$v';
    final keys = counts.keys.toList();
    final merged = {...counts};
    for (final short in keys) {
      // QA 149: only a longer number read in 2 frames or more takes the
      // shorter one's votes: one spurious "88" took a real 8 %.
      final hosts = keys.where(
        (long) =>
            counts[long]! >= 2 &&
            DashboardLayoutParser.contains(digits(long), digits(short)),
      );
      if (hosts.isEmpty) continue;
      final host = hosts.reduce((a, b) => counts[a]! >= counts[b]! ? a : b);
      merged[host] = merged[host]! + counts[short]!;
      merged.remove(short);
    }
    final ranked = merged.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final best = ranked.first;
    // QA 159: a one-digit % that a two-digit reading in view contains is
    // most likely that number with a lost digit (37 % locked as 7 %), even
    // when the longer one was read once. It waits until that one is gone.
    if (strictShort &&
        digits(best.key).length == 1 &&
        keys.any(
          (long) =>
              digits(long).length == 2 &&
              DashboardLayoutParser.contains(digits(long), digits(best.key)),
        )) {
      return null;
    }
    final runnerUp = ranked.length > 1 ? ranked[1].value : 0;
    return best.value >= needed &&
            best.value >= seen * 0.6 &&
            best.value - runnerUp >= margin
        ? best.key
        : null;
  }
}
