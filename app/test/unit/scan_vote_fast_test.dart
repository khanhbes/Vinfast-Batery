import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/data/services/dashboard_layout_parser.dart';
import 'package:vinfast_battery/features/ai/dashboard_scan_screen.dart';

DashboardLayoutReading _r({int? soc, double? conf, double? odo}) =>
    DashboardLayoutReading(
      soc: soc,
      socConf: conf,
      odoKm: odo,
      odoConfident: odo != null,
      odoConf: odo == null ? null : conf,
    );

void main() {
  test('three sure detector frames lock the number early', () {
    final vote = DashboardScanVote();
    for (var i = 0; i < 2; i++) {
      vote.add(_r(soc: 68, conf: 0.95, odo: 4818));
    }
    expect(vote.socLocked, isNull);
    expect(vote.socProgress, closeTo(2 / 3, 1e-9));
    vote.add(_r(soc: 68, conf: 0.95, odo: 4818));
    expect(vote.socLocked, 68);
    expect(vote.odoLocked, 4818);
    expect(vote.socProgress, 1);
  });

  test('an unsure frame or a rival number waits for the full vote', () {
    final weak = DashboardScanVote();
    weak
      ..add(_r(soc: 68, conf: 0.95))
      ..add(_r(soc: 68, conf: 0.7))
      ..add(_r(soc: 68, conf: 0.95));
    expect(weak.socLocked, isNull);

    final rival = DashboardScanVote();
    rival.add(_r(soc: 63, conf: 0.6));
    for (var i = 0; i < 3; i++) {
      rival.add(_r(soc: 68, conf: 0.95));
    }
    expect(rival.socLocked, isNull);

    // The 7-segment reader has no confidence: only the vote locks it.
    final seg = DashboardScanVote();
    for (var i = 0; i < 3; i++) {
      seg.add(_r(soc: 68));
    }
    expect(seg.socLocked, isNull);
    seg.add(_r(soc: 68));
    expect(seg.socLocked, 68);
  });

  test('the instruction follows what the frames show', () {
    String? g({
      int noGlass = 0,
      int glare = 0,
      int dark = 0,
      bool torch = false,
      double? share,
    }) => scanGuidance(
      socLocked: false,
      odoLocked: false,
      blindFrames: 0,
      noGlassFrames: noGlass,
      glareFrames: glare,
      darkFrames: dark,
      torchOn: torch,
      glassShare: share,
    );
    expect(g(), isNull);
    expect(g(noGlass: 6), contains('Chưa thấy màn hình xe'));
    expect(g(dark: 4), contains('Bật đèn'));
    expect(g(dark: 4, torch: true), isNull);
    expect(g(glare: 3), contains('lóa'));
    expect(g(share: 0.2), contains('gần hơn'));
  });
}
