import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/data/services/yolo_dashboard_reader.dart';
import 'package:vinfast_battery/features/ai/dashboard_scan_screen.dart';

/// The owner's dashboard detector: the phone reads its boxes with the same
/// rules as the server (`web/scan/detector.py`), checked on shared vectors.
void main() {
  final vectors =
      (jsonDecode(
                File(
                  '../web/tests/fixtures/dashboard_detector_vectors.json',
                ).readAsStringSync(),
              )
              as Map)['vectors']
          as List;

  for (final raw in vectors) {
    final v = Map<String, dynamic>.from(raw as Map);
    test(v['name'], () {
      final boxes = [
        for (final b in v['boxes'] as List)
          DetBox(
            b[0] as String,
            (b[1] as num).toDouble(),
            (b[2] as num).toDouble(),
            (b[3] as num).toDouble(),
            (b[4] as num).toDouble(),
            (b[5] as num).toDouble(),
          ),
      ];
      final r = YoloDashboardRules.readFields(
        boxes,
        lastOdoKm: v['lastOdoKm'] as num?,
      );
      final want = Map<String, dynamic>.from(v['expect'] as Map);
      expect(
        {
          'soc': r.soc,
          'odoKm': r.odoKm,
          'tripKm': r.tripKm,
          'tempC': r.tempC,
          'mode': r.mode,
        },
        want,
      );
    });
  }

  test('raw head: per-class NMS and the letterbox undone', () {
    const nc = 19, n = 3;
    final out = Float32List((4 + nc) * n);
    void put(int i, List<double> box, int cls, double conf) {
      for (var k = 0; k < 4; k++) {
        out[k * n + i] = box[k];
      }
      out[(4 + cls) * n + i] = conf;
    }

    put(0, [100, 100, 20, 30], 5, 0.9);
    put(1, [101, 101, 20, 30], 5, 0.7);
    put(2, [320, 320, 600, 400], 18, 0.95);
    final boxes = YoloDashboardRules.decode(
      out,
      const [1, 4 + nc, n],
      inputSize: 640,
      scale: 0.5,
      padX: 0,
      padY: 20,
    );
    expect(boxes, hasLength(2));
    final d4 = boxes.firstWhere((b) => b.label == 'd4');
    expect([d4.x0, d4.y0, d4.x1, d4.y1], [180, 130, 220, 190]);
  });

  test('a small glass is cut again, a large one is not', () {
    const small = DetBox('screen', 0.9, 100, 100, 300, 250);
    expect(YoloDashboardRules.recut(const [small], 1000, 1000), isNotNull);
    const large = DetBox('screen', 0.9, 0, 0, 900, 900);
    expect(YoloDashboardRules.recut(const [large], 1000, 1000), isNull);
  });

  test('field boxes come back only for numbers read', () {
    const boxes = [
      DetBox('screen', 0.95, 0, 0, 600, 300),
      DetBox('f_pct', 0.9, 15, 10, 95, 60),
      DetBox('d6', 0.9, 20, 15, 50, 55),
      DetBox('d8', 0.9, 60, 15, 90, 55),
      DetBox('f_temp', 0.9, 400, 10, 500, 60),
    ];
    final r = YoloDashboardRules.readFields(boxes);
    expect(r.soc, 68);
    expect(r.socBox?.label, 'f_pct');
    expect(r.odoBox, isNull);
    expect(r.tempC, isNull);
    expect(r.tempBox, isNull);
  });

  test('the scanner says which reader runs', () {
    expect(
      scanReaderLabel(
        ScanReaderState.ready,
        version: 'yolo26s-20261127-v1',
        yoloFrames: 7,
        frames: 9,
      ),
      'Bộ đọc: YOLO yolo26s-20261127-v1 · đọc 7/9 khung',
    );
    expect(
      scanReaderLabel(ScanReaderState.none),
      'Bộ đọc: 7 đoạn (chưa có mô hình)',
    );
    expect(
      scanReaderLabel(ScanReaderState.downloading),
      'Bộ đọc: đang tải mô hình mới',
    );
  });
}
