import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'scan_stats.dart';

import '../../data/services/dashboard_ai_reader.dart';
import '../../data/services/dashboard_reader.dart';
import '../../data/services/seven_segment_reader.dart';
import '../../data/services/yolo_dashboard_reader.dart';

/// Frames kept to finetune the dashboard model (28/11/2026, owner's
/// choice). Off unless the owner turns it on (Cài đặt, with "Chế độ
/// develop" unlocked). The guide window of the frame each scan ended on is
/// saved on this phone only — `Android/data/<app>/files/scan_samples`,
/// pulled with adb — with what the scanner read and, once the owner saves,
/// the numbers they kept (the label). At most [limit] samples; the oldest
/// go first. Nothing is uploaded.
class ScanSamples extends ChangeNotifier {
  ScanSamples();

  static ScanSamples instance = ScanSamples();

  static const _onKey = 'scanSamples.on.v1';
  static const limit = 200;

  bool _on = false;
  bool _loaded = false;

  bool get on => _on;

  /// Overrides the folder in tests.
  @visibleForTesting
  static Future<Directory?> Function()? directory;

  Future<void> load() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _on = prefs.getBool(_onKey) ?? false;
    } on Object {
      // No storage: off.
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> setOn(bool value) async {
    _on = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_onKey, value);
    } on Object {
      // Kept for this run only.
    }
  }

  Future<Directory?> _dir() async {
    try {
      final custom = directory;
      final base = custom != null
          ? await custom()
          : (Platform.isAndroid
                ? await getExternalStorageDirectory()
                : await getApplicationSupportDirectory());
      if (base == null) return null;
      final dir = Directory('${base.path}/scan_samples');
      await dir.create(recursive: true);
      return dir;
    } on Object {
      return null;
    }
  }

  final Map<String, Future<void>> _writing = {};

  /// Saves one frame in the background and returns its id at once (for
  /// [label]); null when off. [images] gives the guide window in grey and,
  /// when the frame had colour, in RGB. [reason]: locked, partial, photo,
  /// ai.
  String? keep({
    required Future<({GrayImage gray, RgbImage? color})> images,
    required String reason,
    required Map<String, Object?> read,
    String? model,
  }) {
    if (!_on) return null;
    final id = 'scan-${DateTime.now().millisecondsSinceEpoch}';
    final job = _write(id, images, reason, read, model);
    _writing[id] = job;
    job.whenComplete(() => _writing.remove(id)).ignore();
    return id;
  }

  Future<void> _write(
    String id,
    Future<({GrayImage gray, RgbImage? color})> images,
    String reason,
    Map<String, Object?> read,
    String? model,
  ) async {
    try {
      final dir = await _dir();
      if (dir == null) return;
      final frame = await images;
      final gray = frame.gray, color = frame.color;
      final useColor =
          color != null &&
          color.width == gray.width &&
          color.height == gray.height;
      final png = await Isolate.run(
        () => useColor
            ? encodeRgbPng(color.width, color.height, color.pixels)
            : encodeGrayPng(gray),
      );
      await File('${dir.path}/$id.png').writeAsBytes(png);
      await File('${dir.path}/$id.json').writeAsString(
        jsonEncode({
          'id': id,
          'at': DateTime.now().toUtc().toIso8601String(),
          'reason': reason,
          'model': model,
          'color': useColor,
          'read': read,
          'label': null,
        }),
      );
      await _prune(dir);
    } on Object {
      // A sample that cannot be written is simply not kept.
    }
  }

  /// The numbers the owner kept for sample [id] (null = left empty).
  Future<void> label(String? id, {int? soc, double? odoKm}) async {
    if (id == null) return;
    await _writing[id];
    final dir = await _dir();
    if (dir == null) return;
    try {
      final file = File('${dir.path}/$id.json');
      if (!file.existsSync()) return;
      final data = Map<String, dynamic>.from(
        jsonDecode(await file.readAsString()) as Map,
      );
      data['label'] = {'soc': soc, 'odoKm': odoKm};
      await file.writeAsString(jsonEncode(data));
    } on Object {
      // A missing label only leaves the sample unlabelled.
    }
  }

  Future<void> _prune(Directory dir) async {
    final jsons =
        dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final old in jsons.take(jsons.length - limit)) {
      final stem = old.path.substring(0, old.path.length - 5);
      for (final f in [old, File('$stem.png')]) {
        try {
          f.deleteSync();
        } on Object {
          // Already gone.
        }
      }
    }
  }

  @visibleForTesting
  void debugReset() {
    _on = false;
    _loaded = false;
  }
}

final scanSamplesProvider = ChangeNotifierProvider<ScanSamples>((ref) {
  final samples = ScanSamples.instance;
  samples.load();
  return samples;
});

/// The owner saved after a scan: whether each scanned number was kept
/// (the model's correction rate in ScanStats) and the sample's label.
void labelScan(DashboardReading read, {double? soc, double? odoKm}) {
  final scannedSoc = read.soc, scannedOdo = read.odoKm;
  ScanStats.label(
    model: read.model,
    socScanned: scannedSoc != null,
    socChanged:
        scannedSoc != null && (soc == null || soc.round() != scannedSoc),
    odoScanned: scannedOdo != null,
    odoChanged:
        scannedOdo != null &&
        (odoKm == null || (odoKm - scannedOdo).abs() > 0.5),
  );
  ScanSamples.instance.label(read.sampleId, soc: soc?.round(), odoKm: odoKm);
}
