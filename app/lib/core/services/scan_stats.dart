import 'dart:async';

import 'pinova_api.dart';

/// How each dashboard-model version does in real scans, for the admin page
/// "Mô hình quét đồng hồ" (28/11/2026): one small report when the scanner
/// closes and one when the owner saves a scanned number. Numbers only, never
/// the image or the reading; never awaited, never fails the scan.
abstract final class ScanStats {
  static PinovaApi Function() api = () =>
      PinovaApi(timeout: const Duration(seconds: 8));

  /// Tests read what was sent.
  static final List<Map<String, dynamic>> debugSent = [];
  static bool debugCapture = false;

  /// [result]: locked, partial, photo, gallery, manual or closed.
  static void scan({
    required String? model,
    required String result,
    required int frames,
    required int yoloFrames,
    required int trackedFrames,
    required int msSum,
    int? lockMs,
    bool ai = false,
  }) => _send({
    'kind': 'scan',
    'model': model,
    'result': result,
    'frames': frames,
    'yoloFrames': yoloFrames,
    'trackedFrames': trackedFrames,
    'msSum': msSum,
    'lockMs': lockMs,
    'ai': ai,
  });

  /// The owner saved: was each scanned number kept or changed.
  static void label({
    required String? model,
    required bool socScanned,
    required bool socChanged,
    required bool odoScanned,
    required bool odoChanged,
  }) {
    if (!socScanned && !odoScanned) return;
    _send({
      'kind': 'label',
      'model': model,
      'socScanned': socScanned,
      'socChanged': socChanged,
      'odoScanned': odoScanned,
      'odoChanged': odoChanged,
    });
  }

  static void _send(Map<String, dynamic> body) {
    if (debugCapture) {
      debugSent.add(body);
      return;
    }
    try {
      unawaited(
        api().post('/api/scan/stats', body).then((_) {}, onError: (_) {}),
      );
    } on Object {
      // Counters never bother the scan.
    }
  }
}
