import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/services/scan_samples.dart';
import 'package:vinfast_battery/core/services/scan_stats.dart';
import 'package:vinfast_battery/data/services/dashboard_reader.dart';
import 'package:vinfast_battery/data/services/seven_segment_reader.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('scan_samples');
    ScanSamples.directory = () async => tmp;
    ScanSamples.instance = ScanSamples();
    ScanStats.debugCapture = true;
    ScanStats.debugSent.clear();
  });

  tearDown(() async {
    ScanSamples.directory = null;
    ScanStats.debugCapture = false;
    await tmp.delete(recursive: true);
  });

  Future<({GrayImage gray, dynamic color})> images() async =>
      (gray: GrayImage(4, 2, Uint8List.fromList(List.filled(8, 90))), color: null);

  test('off by default: nothing is kept', () async {
    await ScanSamples.instance.load();
    final id = ScanSamples.instance.keep(
      images: images().then((f) => (gray: f.gray, color: null)),
      reason: 'locked',
      read: const {'soc': 68},
    );
    expect(id, isNull);
    expect(tmp.listSync(recursive: true), isEmpty);
  });

  test('a kept frame gets the numbers the owner saved', () async {
    await ScanSamples.instance.setOn(true);
    final id = ScanSamples.instance.keep(
      images: images().then((f) => (gray: f.gray, color: null)),
      reason: 'locked',
      read: const {'soc': 68, 'odoKm': 4818.0},
      model: 'yolo26s-20261127-v1',
    );
    expect(id, isNotNull);
    labelScan(
      DashboardReading(
        soc: 68,
        odoKm: 4818,
        sampleId: id,
        model: 'yolo26s-20261127-v1',
      ),
      soc: 67,
      odoKm: 4818,
    );
    // The label waits for the frame to be written.
    await ScanSamples.instance.label(id, soc: 67, odoKm: 4818);
    final dir = Directory('${tmp.path}/scan_samples');
    final json =
        jsonDecode(File('${dir.path}/$id.json').readAsStringSync()) as Map;
    expect(json['label'], {'soc': 67, 'odoKm': 4818.0});
    expect(json['model'], 'yolo26s-20261127-v1');
    final png = File('${dir.path}/$id.png').readAsBytesSync();
    expect(png.sublist(1, 4), 'PNG'.codeUnits);
    // Stats: the % was corrected, the ODO kept; no number is sent.
    final sent = ScanStats.debugSent.single;
    expect(sent['socChanged'], isTrue);
    expect(sent['odoChanged'], isFalse);
    expect(sent.containsKey('soc'), isFalse);
  });
}
