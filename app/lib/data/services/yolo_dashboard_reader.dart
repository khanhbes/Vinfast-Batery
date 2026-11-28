import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:tflite_flutter/tflite_flutter.dart';

import 'seven_segment_reader.dart' show GrayImage;

/// A colour image (RGB, 3 bytes a pixel), the same size and place as the
/// grey crop the scanner reads, for a model benched on colour.
class RgbImage {
  const RgbImage(this.width, this.height, this.pixels);

  final int width;
  final int height;
  final Uint8List pixels;

  /// The [roi] of a camera frame cut exactly like `GrayImage.crop` (same
  /// size, origin and scale, so boxes map back the same way), nearest
  /// pixel. Android frames are NV21 (luminance then interleaved V/U at
  /// half size); iOS frames BGRA.
  static RgbImage crop(
    Uint8List bytes, {
    required int width,
    required int height,
    required int bytesPerRow,
    required int rotation,
    required bool bgra,
    required ({double left, double top, double right, double bottom}) roi,
    int maxSide = 720,
    bool upscale = false,
  }) {
    final quarter = rotation == 90 || rotation == 270;
    final upW = quarter ? height : width;
    final upH = quarter ? width : height;
    final left = roi.left.clamp(0.0, 1.0) * upW;
    final top = roi.top.clamp(0.0, 1.0) * upH;
    final right = roi.right.clamp(0.0, 1.0) * upW;
    final bottom = roi.bottom.clamp(0.0, 1.0) * upH;
    final cropW = math.max(1.0, right - left),
        cropH = math.max(1.0, bottom - top);
    final fit = maxSide / math.max(cropW, cropH);
    final scale = upscale ? fit : math.min(1.0, fit);
    final outW = math.max(1, (cropW * scale).round());
    final outH = math.max(1, (cropH * scale).round());
    final out = Uint8List(outW * outH * 3);
    final chroma = bytesPerRow * height;
    final hasChroma =
        !bgra && bytes.length >= chroma + bytesPerRow * (height ~/ 2);
    for (var v = 0; v < outH; v++) {
      final uy = top + (v + 0.5) / scale - 0.5;
      for (var u = 0; u < outW; u++) {
        final ux = left + (u + 0.5) / scale - 0.5;
        final double fx, fy;
        switch (rotation) {
          case 90:
            fx = uy;
            fy = height - 1 - ux;
          case 180:
            fx = width - 1 - ux;
            fy = height - 1 - uy;
          case 270:
            fx = width - 1 - uy;
            fy = ux;
          default:
            fx = ux;
            fy = uy;
        }
        final x = fx.round().clamp(0, width - 1);
        final y = fy.round().clamp(0, height - 1);
        final o = (v * outW + u) * 3;
        if (bgra) {
          final i = y * bytesPerRow + x * 4;
          out[o] = bytes[i + 2];
          out[o + 1] = bytes[i + 1];
          out[o + 2] = bytes[i];
          continue;
        }
        final luma = bytes[y * bytesPerRow + x];
        if (!hasChroma) {
          out[o] = out[o + 1] = out[o + 2] = luma;
          continue;
        }
        final c = chroma + (y >> 1) * bytesPerRow + (x & ~1);
        final cr = bytes[c] - 128, cb = bytes[c + 1] - 128;
        out[o] = (luma + 1.402 * cr).round().clamp(0, 255);
        out[o + 1] = (luma - 0.344 * cb - 0.714 * cr).round().clamp(0, 255);
        out[o + 2] = (luma + 1.772 * cb).round().clamp(0, 255);
      }
    }
    return RgbImage(outW, outH, out);
  }

  /// From RGBA bytes (a decoded photo).
  static RgbImage fromRgba(Uint8List rgba, int width, int height) {
    final out = Uint8List(width * height * 3);
    for (
      var i = 0, o = 0;
      i + 3 < rgba.length && o + 2 < out.length;
      i += 4, o += 3
    ) {
      out[o] = rgba[i];
      out[o + 1] = rgba[i + 1];
      out[o + 2] = rgba[i + 2];
    }
    return RgbImage(width, height, out);
  }

  /// Turned [degrees] clockwise (a photo of unknown orientation).
  RgbImage rotated(int degrees) {
    final d = degrees % 360;
    if (d == 0) return this;
    final quarter = d == 90 || d == 270;
    final w = quarter ? height : width, h = quarter ? width : height;
    final out = Uint8List(w * h * 3);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final int sx, sy;
        switch (d) {
          case 90:
            sx = y;
            sy = height - 1 - x;
          case 180:
            sx = width - 1 - x;
            sy = height - 1 - y;
          default:
            sx = width - 1 - y;
            sy = x;
        }
        final i = (sy * width + sx) * 3, o = (y * w + x) * 3;
        out[o] = pixels[i];
        out[o + 1] = pixels[i + 1];
        out[o + 2] = pixels[i + 2];
      }
    }
    return RgbImage(w, h, out);
  }
}

/// One box of the dashboard detector, in image pixels.
class DetBox {
  const DetBox(this.label, this.conf, this.x0, this.y0, this.x1, this.y1);

  final String label;
  final double conf;
  final double x0, y0, x1, y1;

  double get cx => (x0 + x1) / 2;
  double get cy => (y0 + y1) / 2;
  double get w => x1 - x0;
  double get h => y1 - y0;

  DetBox shift(double dx, double dy) =>
      DetBox(label, conf, x0 + dx, y0 + dy, x1 + dx, y1 + dy);
}

/// What the detector read; a number it is unsure of stays null.
class YoloReading {
  const YoloReading({
    this.soc,
    this.odoKm,
    this.tripKm,
    this.tempC,
    this.mode,
    this.confidence = 0,
    this.glass,
    this.socBox,
    this.odoBox,
    this.tempBox,
    this.socConf,
    this.odoConf,
    this.tempConf,
  });

  final int? soc;
  final int? odoKm;
  final int? tripKm;
  final int? tempC;

  /// 'odo', 'trip' or null (no ODO/TRIP word seen).
  final String? mode;
  final double confidence;

  /// The LCD glass found, in image pixels.
  final DetBox? glass;

  /// The field box of each number read (drawn on the scanner).
  final DetBox? socBox, odoBox, tempBox;

  /// How sure the detector is of each number read (its weakest digit or
  /// field box), for the scanner's vote.
  final double? socConf, odoConf, tempConf;

  bool get hasNumber => soc != null || odoKm != null || tempC != null;
}

/// The owner's YOLO26-s dashboard detector (19 classes) and the rules that
/// turn its boxes into numbers. The rules are the server's
/// (`web/scan/detector.py`); both run `dashboard_detector_vectors.json`.
/// QA 156/159: no number rather than a wrong one.
abstract final class YoloDashboardRules {
  static const classes = [
    'battery_icon', 'd0', 'd1', 'd2', 'd3', 'd4', 'd5', 'd6', 'd7', 'd8', //
    'd9', 'f_km', 'f_pct', 'f_temp', 'ind_park', 'ind_ready', 'lbl_odo',
    'lbl_trip', 'screen',
  ];

  static const screenConf = 0.5;
  static const fieldConf = 0.4;
  static const digitFloor = 0.25;
  static const digitConf = 0.5;
  static const labelConf = 0.5;
  static const fieldMargin = 0.15;
  static const missingGap = 0.6;
  static const rivalRatio = 0.5;
  static const odoMaxJumpKm = 3000;
  static const maxOdoKm = 999999;
  static const nmsIou = 0.6;
  static const maxBoxes = 300;
  static const recutBelow = 0.6;
  static const recutMargin = 0.06;

  static DetBox? best(List<DetBox> boxes, String label, double floor) {
    DetBox? found;
    for (final b in boxes) {
      if (b.label == label &&
          b.conf >= floor &&
          (found == null || b.conf > found.conf)) {
        found = b;
      }
    }
    return found;
  }

  static double iou(DetBox a, DetBox b) {
    final ix = math.max(0.0, math.min(a.x1, b.x1) - math.max(a.x0, b.x0));
    final iy = math.max(0.0, math.min(a.y1, b.y1) - math.max(a.y0, b.y0));
    final inter = ix * iy;
    final union = a.w * a.h + b.w * b.h - inter;
    return union > 0 ? inter / union : 0;
  }

  static bool _isDigit(String label) =>
      label.length == 2 &&
      label[0] == 'd' &&
      label.codeUnitAt(1) >= 48 &&
      label.codeUnitAt(1) <= 57;

  static bool _inside(DetBox d, DetBox f) {
    final m = f.h * fieldMargin;
    return f.x0 - m <= d.cx &&
        d.cx <= f.x1 + m &&
        f.y0 - m <= d.cy &&
        d.cy <= f.y1 + m;
  }

  /// The digits of one field, left to right; null when unsure.
  static ({String? text, double conf}) digitsOf(
    DetBox field,
    List<DetBox> digits,
  ) {
    final mine = digits.where((d) => _inside(d, field)).toList()
      ..sort((a, b) => b.conf.compareTo(a.conf));
    final kept = <DetBox>[];
    for (final d in mine) {
      DetBox? rival;
      for (final k in kept) {
        if (iou(d, k) > 0.5) {
          rival = k;
          break;
        }
      }
      if (rival == null) {
        kept.add(d);
      } else if (d.label != rival.label && d.conf >= rivalRatio * rival.conf) {
        return (text: null, conf: d.conf);
      }
    }
    if (kept.isEmpty) return (text: null, conf: 0.0);
    kept.sort((a, b) => a.cx.compareTo(b.cx));
    final weakest = kept.map((d) => d.conf).reduce(math.min);
    if (weakest < digitConf) return (text: null, conf: weakest);
    final widths = kept.map((d) => d.w).toList()..sort();
    final width = widths[kept.length ~/ 2];
    final gaps = [kept.first.x0 - field.x0, field.x1 - kept.last.x1];
    for (var i = 0; i + 1 < kept.length; i++) {
      gaps.add(kept[i + 1].x0 - kept[i].x1);
    }
    if (width > 0 && gaps.reduce(math.max) > missingGap * width) {
      return (text: null, conf: weakest);
    }
    return (text: kept.map((d) => d.label[1]).join(), conf: weakest);
  }

  static YoloReading readFields(List<DetBox> boxes, {num? lastOdoKm}) {
    final glass = best(boxes, 'screen', screenConf);
    if (glass == null) return const YoloReading();
    final digits = [
      for (final b in boxes)
        if (_isDigit(b.label) && b.conf >= digitFloor) b,
    ];
    final used = <double>[];
    int? soc, odo, trip, temp;
    double? socConf, odoConf, tempConf;

    final pct = best(boxes, 'f_pct', fieldConf);
    if (pct != null) {
      final r = digitsOf(pct, digits);
      final t = r.text;
      if (t != null &&
          t.isNotEmpty &&
          t.length <= 3 &&
          (t == '0' || !t.startsWith('0')) &&
          int.parse(t) <= 100) {
        soc = int.parse(t);
        socConf = math.min(r.conf, pct.conf);
        used.add(socConf);
      }
    }

    final odoWord = best(boxes, 'lbl_odo', labelConf);
    final tripWord = best(boxes, 'lbl_trip', labelConf);
    final mode =
        tripWord != null && (odoWord == null || tripWord.conf > odoWord.conf)
        ? 'trip'
        : odoWord != null
        ? 'odo'
        : null;
    final km = best(boxes, 'f_km', fieldConf);
    if (km != null) {
      final r = digitsOf(km, digits);
      final t = r.text;
      if (t != null && t.isNotEmpty && t.length <= 6) {
        final value = int.parse(t);
        if (mode == 'trip') {
          trip = value;
          used.add(math.min(r.conf, km.conf));
        } else if (value <= maxOdoKm &&
            (lastOdoKm == null ||
                (value >= lastOdoKm - 1 &&
                    value <= lastOdoKm + odoMaxJumpKm))) {
          odo = value;
          odoConf = math.min(r.conf, km.conf);
          used.add(odoConf);
        }
      }
    }

    final tempBox = best(boxes, 'f_temp', fieldConf);
    if (tempBox != null) {
      final r = digitsOf(tempBox, digits);
      if (r.text != null && r.text!.length == 2) {
        temp = int.parse(r.text!);
        tempConf = math.min(r.conf, tempBox.conf);
        used.add(tempConf);
      }
    }
    return YoloReading(
      soc: soc,
      odoKm: odo,
      tripKm: trip,
      tempC: temp,
      mode: mode,
      confidence: used.isEmpty ? 0 : used.reduce(math.min),
      glass: glass,
      socBox: soc == null ? null : pct,
      odoBox: odo == null ? null : km,
      tempBox: temp == null ? null : tempBox,
      socConf: socConf,
      odoConf: odoConf,
      tempConf: tempConf,
    );
  }

  /// Model output → boxes in input pixels. [shape] is the output tensor
  /// shape: (1, N, 6) end-to-end, or (1, 4 + classes, N) raw with per-class
  /// NMS. [normalized]: boxes in 0..1 of the input (TFLite exports).
  static List<DetBox> decode(
    Float32List out,
    List<int> shape, {
    required int inputSize,
    required double scale,
    required double padX,
    required double padY,
    bool normalized = false,
  }) {
    final k = normalized ? inputSize.toDouble() : 1.0;
    DetBox make(
      double x0,
      double y0,
      double x1,
      double y1,
      double conf,
      int c,
    ) => DetBox(
      classes[c],
      conf,
      (x0 * k - padX) / scale,
      (y0 * k - padY) / scale,
      (x1 * k - padX) / scale,
      (y1 * k - padY) / scale,
    );
    final boxes = <DetBox>[];
    if (shape.length == 3 && shape[2] == 6) {
      for (var i = 0; i < shape[1]; i++) {
        final o = i * 6;
        final conf = out[o + 4];
        final c = out[o + 5].round();
        if (conf < digitFloor || c < 0 || c >= classes.length) continue;
        boxes.add(make(out[o], out[o + 1], out[o + 2], out[o + 3], conf, c));
      }
      return boxes;
    }
    final rows = shape[1], n = shape[2];
    final nc = rows - 4;
    final byClass = <int, List<DetBox>>{};
    for (var i = 0; i < n; i++) {
      var c = 0;
      var conf = out[4 * n + i];
      for (var j = 1; j < nc; j++) {
        final s = out[(4 + j) * n + i];
        if (s > conf) {
          conf = s;
          c = j;
        }
      }
      if (conf < digitFloor || c >= classes.length) continue;
      final cx = out[i], cy = out[n + i];
      final w = out[2 * n + i], h = out[3 * n + i];
      byClass
          .putIfAbsent(c, () => [])
          .add(make(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2, conf, c));
    }
    for (final group in byClass.values) {
      group.sort((a, b) => b.conf.compareTo(a.conf));
      final kept = <DetBox>[];
      for (final b in group) {
        if (kept.every((k) => iou(b, k) <= nmsIou)) kept.add(b);
      }
      boxes.addAll(kept);
    }
    boxes.sort((a, b) => b.conf.compareTo(a.conf));
    return boxes.length > maxBoxes ? boxes.sublist(0, maxBoxes) : boxes;
  }

  /// The glass cut for the second pass (QA 159), or null.
  static ({int x0, int y0, int x1, int y1})? recut(
    List<DetBox> boxes,
    int width,
    int height,
  ) {
    final s = best(boxes, 'screen', screenConf);
    if (s == null || s.w * s.h >= recutBelow * width * height) return null;
    final mx = s.w * recutMargin, my = s.h * recutMargin;
    final x0 = math.max(0, (s.x0 - mx).toInt());
    final y0 = math.max(0, (s.y0 - my).toInt());
    final x1 = math.min(width, (s.x1 + mx + 1).toInt());
    final y1 = math.min(height, (s.y1 + my + 1).toInt());
    if (x1 - x0 < 16 || y1 - y0 < 16) return null;
    return (x0: x0, y0: y0, x1: x1, y1: y1);
  }
}

/// Runs the detector on grey frames. Create it once per scanner (the model
/// loads once); [address] lets a frame isolate run it with
/// [YoloDashboardReader.readInIsolate].
class YoloDashboardReader {
  YoloDashboardReader._(
    this._interpreter,
    this.version,
    this.inputSize, {
    this.color = false,
    this.accel = 'cpu',
    Delegate? delegate,
  }) : _delegate = delegate;

  final Interpreter _interpreter;
  final Delegate? _delegate;

  /// How the model runs: 'xnnpack' (CPU kernels tuned for phones) or
  /// 'cpu'. The GPU delegate is not used: it is bound to the thread that
  /// made it and the scanner runs frames in other isolates.
  final String accel;
  final String version;
  final int inputSize;

  /// The model was benched on colour: feed it RGB frames.
  final bool color;

  int get address => _interpreter.address;

  /// Loads [file]; null when the model cannot be used on this phone.
  static YoloDashboardReader? open(
    File file,
    String version, {
    bool color = false,
  }) {
    Delegate? delegate;
    try {
      Interpreter interpreter;
      var accel = 'xnnpack';
      try {
        delegate = XNNPackDelegate(
          options: XNNPackDelegateOptions(numThreads: 4),
        );
        interpreter = Interpreter.fromFile(
          file,
          options: InterpreterOptions()..addDelegate(delegate),
        );
      } on Object {
        try {
          delegate?.delete();
        } on Object {
          // Not made.
        }
        delegate = null;
        accel = 'cpu';
        interpreter = Interpreter.fromFile(
          file,
          options: InterpreterOptions()..threads = 4,
        );
      }
      final input = interpreter.getInputTensor(0).shape;
      final output = interpreter.getOutputTensor(0).shape;
      final size = input.length == 4 ? input[1] : 0;
      final okInput =
          input.length == 4 &&
          input[0] == 1 &&
          input[1] == input[2] &&
          input[3] == 3;
      final okOutput =
          output.length == 3 &&
          (output[2] == 6 ||
              output[1] == 4 + YoloDashboardRules.classes.length);
      if (!okInput || !okOutput || size < 160) {
        interpreter.close();
        delegate?.delete();
        return null;
      }
      return YoloDashboardReader._(
        interpreter,
        version,
        size,
        color: color,
        accel: accel,
        delegate: delegate,
      );
    } on Object {
      try {
        delegate?.delete();
      } on Object {
        // Not made.
      }
      return null;
    }
  }

  void close() {
    try {
      _interpreter.close();
    } on Object {
      // Already closed.
    }
    try {
      _delegate?.delete();
    } on Object {
      // Already deleted.
    }
  }

  /// One frame: a second pass on the glass when it is small (QA 159).
  /// Runs in the calling isolate; the scanner calls it from its frame
  /// isolate with the interpreter [address] and [inputSize].
  ///
  /// [color], when given, is the same picture in colour (same size): the
  /// model reads it instead of [image].
  static YoloReading readInIsolate(
    int address,
    int inputSize,
    GrayImage image, {
    num? lastOdoKm,
    RgbImage? color,
  }) {
    final interpreter = Interpreter.fromAddress(address);
    final rgb =
        color != null &&
            color.width == image.width &&
            color.height == image.height
        ? color
        : null;
    final first = _boxes(
      interpreter,
      inputSize,
      image,
      0,
      0,
      image.width,
      image.height,
      rgb: rgb,
    );
    var boxes = first;
    final cut = YoloDashboardRules.recut(first, image.width, image.height);
    if (cut != null) {
      final second = _boxes(
        interpreter,
        inputSize,
        image,
        cut.x0,
        cut.y0,
        cut.x1,
        cut.y1,
        rgb: rgb,
      );
      if (YoloDashboardRules.best(
            second,
            'screen',
            YoloDashboardRules.screenConf,
          ) !=
          null) {
        boxes = second;
      }
    }
    return YoloDashboardRules.readFields(boxes, lastOdoKm: lastOdoKm);
  }

  /// One pass on [image] (a tight cut around the glass the last frame
  /// found, so no second pass is needed).
  static YoloReading readOnce(
    int address,
    int inputSize,
    GrayImage image, {
    num? lastOdoKm,
    RgbImage? color,
  }) {
    final interpreter = Interpreter.fromAddress(address);
    final rgb =
        color != null &&
            color.width == image.width &&
            color.height == image.height
        ? color
        : null;
    final boxes = _boxes(
      interpreter,
      inputSize,
      image,
      0,
      0,
      image.width,
      image.height,
      rgb: rgb,
    );
    return YoloDashboardRules.readFields(boxes, lastOdoKm: lastOdoKm);
  }

  /// Letterboxes the [x0,y0,x1,y1] region of [image] to the input, runs the
  /// model, returns boxes in [image] pixels.
  static List<DetBox> _boxes(
    Interpreter interpreter,
    int size,
    GrayImage image,
    int x0,
    int y0,
    int x1,
    int y1, {
    RgbImage? rgb,
  }) {
    final w = x1 - x0, h = y1 - y0;
    final scale = math.min(size / w, size / h);
    final nw = (w * scale).round(), nh = (h * scale).round();
    final px = (size - nw) ~/ 2, py = (size - nh) ~/ 2;
    final input = Float32List(size * size * 3)
      ..fillRange(0, size * size * 3, 114 / 255);
    for (var v = 0; v < nh; v++) {
      final sy = math.min(h - 1, ((v + 0.5) / scale).floor()) + y0;
      final row = sy * image.width;
      final dst = ((v + py) * size + px) * 3;
      for (var u = 0; u < nw; u++) {
        final sx = math.min(w - 1, ((u + 0.5) / scale).floor()) + x0;
        final o = dst + u * 3;
        if (rgb != null) {
          final i = (row + sx) * 3;
          input[o] = rgb.pixels[i] / 255;
          input[o + 1] = rgb.pixels[i + 1] / 255;
          input[o + 2] = rgb.pixels[i + 2] / 255;
          continue;
        }
        final g = image.pixels[row + sx] / 255;
        input[o] = g;
        input[o + 1] = g;
        input[o + 2] = g;
      }
    }
    interpreter.getInputTensor(0).data = input.buffer.asUint8List();
    interpreter.invoke();
    final tensor = interpreter.getOutputTensor(0);
    final raw = tensor.data;
    final out = raw.buffer.asFloat32List(
      raw.offsetInBytes,
      raw.lengthInBytes ~/ 4,
    );
    final shape = tensor.shape;
    final normalized = _looksNormalized(out, shape);
    final boxes = YoloDashboardRules.decode(
      out,
      shape,
      inputSize: size,
      scale: scale,
      padX: px.toDouble(),
      padY: py.toDouble(),
      normalized: normalized,
    );
    return [for (final b in boxes) b.shift(x0.toDouble(), y0.toDouble())];
  }

  /// TFLite exports give coordinates in 0..1 of the input.
  static bool _looksNormalized(Float32List out, List<int> shape) {
    if (shape.length != 3 || shape[2] == 6) return false;
    final n = shape[2];
    var top = 0.0;
    for (var i = 0; i < 4 * n; i++) {
      final v = out[i].abs();
      if (v > top) top = v;
    }
    return top <= 2;
  }
}
