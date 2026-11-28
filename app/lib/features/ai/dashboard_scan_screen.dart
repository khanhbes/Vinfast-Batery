import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/providers/app_providers.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/theme/plan_style.dart';
import '../../core/utils/number_text.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/services/pinova_api.dart';
import '../../data/services/dashboard_ai_reader.dart';
import '../../data/services/dashboard_layout_parser.dart';
import '../../data/services/dashboard_reader.dart';
import '../../data/services/dashboard_templates.dart';
import '../../data/services/seven_segment_reader.dart';
import '../../data/services/yolo_dashboard_reader.dart';
import '../../core/services/dashboard_model_sync.dart';
import '../../core/services/dev_view.dart';
import '../../core/services/scan_samples.dart';
import '../../core/services/scan_stats.dart';
import '../../core/services/guide_registry.dart';
import '../../core/widgets/offline_dock.dart';
import '../../core/services/screen_tour.dart';

/// Reads the dashboard the quickest way (QA 131): the live scanner, which
/// can hand over to a gallery photo. `null` when the owner cancelled or
/// chose to type. [lastOdoKm] (last known ODO) rules out misreads.
///
/// QA 140: every scanner (Tổng quan, % after a charge, Lịch sử, Lộ trình,
/// Sạc đêm, Pinova Bot) uses the same baseline: the selected vehicle's
/// latest ODO, or [lastOdoKm] if that is higher. Callers that passed none
/// (the % after a charge) or an old one (a trip's start) read ODO worse.
Future<DashboardReading?> scanDashboard(
  BuildContext context, {
  double? lastOdoKm,
}) async {
  final prior = odoBaseline(lastOdoKm, _vehicleOdo(context));
  final scan = await DashboardScanScreen.open(
    context,
    lastOdoKm: prior,
    template: _vehicleTemplate(context),
  );
  if (scan == null) return null;
  if (!scan.wantsGallery) return scan.reading;
  return DashboardReader().read(camera: false, lastOdoKm: prior);
}

/// The higher known ODO (it only goes up), or null when neither is known.
@visibleForTesting
double? odoBaseline(double? passed, double? vehicle) {
  final known = [
    for (final v in [passed, vehicle])
      if (v != null && v.isFinite && v > 0) v,
  ];
  return known.isEmpty ? null : known.reduce(math.max);
}

/// QA 142: the cluster frame of the selected vehicle's model (null: a
/// plain window for models without one yet).
DashboardTemplate? _vehicleTemplate(BuildContext context) {
  try {
    final vehicle = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(vehicleContextProvider).vehicle;
    if (vehicle == null) return null;
    return DashboardTemplate.forModel(
      '${vehicle.vinfastModelId ?? ''} ${vehicle.modelName}',
    );
  } on Object {
    return null; // no ProviderScope (widget tests)
  }
}

double? _vehicleOdo(BuildContext context) {
  try {
    final vehicle = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(vehicleContextProvider).vehicle;
    return vehicle != null && vehicle.hasOdoData
        ? vehicle.currentOdo.toDouble()
        : null;
  } on Object {
    return null; // no ProviderScope (widget tests)
  }
}

/// What the scanner hands back to the reading sheet.
class DashboardScanResult {
  const DashboardScanResult({this.reading, this.wantsGallery = false});

  final DashboardReading? reading;

  /// The owner chose "Chọn ảnh" instead.
  final bool wantsGallery;
}

/// Live dashboard scanner (QA 131): point the phone at the cluster and the
/// battery % and ODO lock on their own once several frames agree — no
/// shutter, no crop. Frames are read on the phone and never stored.
class DashboardScanScreen extends StatefulWidget {
  const DashboardScanScreen({
    super.key,
    this.lastOdoKm,
    this.template,
    this.loadCameras = availableCameras,
  });

  final double? lastOdoKm;

  /// The cluster frame to line up (QA 142); null shows a plain window.
  final DashboardTemplate? template;
  final Future<List<CameraDescription>> Function() loadCameras;

  static Future<DashboardScanResult?> open(
    BuildContext context, {
    double? lastOdoKm,
    DashboardTemplate? template,
  }) => Navigator.of(context, rootNavigator: true).push(
    MaterialPageRoute<DashboardScanResult>(
      fullscreenDialog: true,
      builder: (_) =>
          DashboardScanScreen(lastOdoKm: lastOdoKm, template: template),
    ),
  );

  @override
  State<DashboardScanScreen> createState() => _DashboardScanScreenState();
}

enum _CameraProblem { none, denied, unavailable }

class _DashboardScanScreenState extends State<DashboardScanScreen>
    with WidgetsBindingObserver {
  static const _frameGap = Duration(milliseconds: 150);
  static const _hintAfter = Duration(seconds: 8);

  CameraController? _controller;
  CameraDescription? _camera;
  TextRecognizer? _recognizer;
  final _vote = DashboardScanVote();
  _CameraProblem _problem = _CameraProblem.none;
  bool _starting = false;
  bool _busy = false;
  bool _capturing = false;
  bool _done = false;
  bool _torch = false;
  bool _showHint = false;
  String? _captureNote;
  DateTime _lastFrameAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _frames = 0;

  /// QA 159: the camera zooms in when the cluster is small in the window
  /// (the owner's real scan had it at 60 %), and asks to come closer when
  /// it cannot zoom more. Never out again within one scan.
  double _zoom = 1;
  double _maxZoom = 1;
  int _smallFrames = 0;
  bool _tooFar = false;
  DateTime _lastZoomAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _zoomLimit = 3.0;
  static const _zoomBelow = 0.75;
  static const _zoomTarget = 0.88;
  static const _tooFarBelow = 0.6;

  /// QA 160: frames in a row, zoomed in, with neither the ODO nor the
  /// temperature; at [_zoomBackAfter] the camera goes back to 1× and stays
  /// there for the rest of the scan (the owner's 2.1.6 scans found the %
  /// and lost the other two).
  int _lostFrames = 0;
  static const _zoomBackAfter = 5;

  /// Frames in a row without segment digits: then text recognition gets a
  /// turn (dashboards that are not seven-segment LCDs).
  int _noSegments = 0;
  Size? _imageSize;
  Rect? _socBox;
  Rect? _odoBox;
  Rect? _tempBox;
  Timer? _hintTimer;
  final _log = _ScanLog();

  /// The guide window: only this part of the frame is read (QA 135).
  final _guideKey = GuideRegistry.keyScanWindow;
  final _stackKey = GlobalKey();

  /// The image model's turn (QA 135): one crop of the guide window when
  /// the phone has not locked both numbers after [_aiAfter].
  static const _aiAfter = Duration(milliseconds: 2500);
  final _ai = DashboardAiReader();
  _FrameJob? _lastJob;
  Timer? _aiTimer;
  bool _aiAsked = false;
  bool _aiAssisted = false;

  /// The owner's dashboard detector when the phone has it; without it the
  /// 7-segment reader reads every frame, as before.
  YoloDashboardReader? _yolo;
  Future<void>? _inflight;

  /// Which reader this scan uses, shown under the title (owner's ask,
  /// 28/11/2026): the model version and how many frames it read.
  ScanReaderState _readerState = ScanReaderState.checking;
  int _yoloFrames = 0;

  /// Where the glass was in the last frames (fractions of the upright
  /// frame, with room to move): the next frame reads a tight cut of it in
  /// one pass (28/11/2026). Dropped when the glass is lost, after
  /// [_trackFor] or when the camera zooms.
  Rect? _track;
  DateTime _trackAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _trackZoom = 1;
  static const _trackFor = Duration(milliseconds: 800);
  static const _trackRoom = 0.15;
  int _trackedFrames = 0;

  /// Both numbers locked: the frame is frozen with its boxes and the
  /// owner picks "Dùng số này" or "Quét lại" (28/11/2026).
  DashboardReading? _confirming;

  /// The reader chip under the title shows its detail.
  bool _readerOpen = false;

  /// Numbers for the model's admin page (ScanStats), sent once on close.
  int _msSum = 0;
  DateTime? _firstFrameAt;
  int? _lockMs;
  String _result = 'closed';
  bool _statsSent = false;

  void _sendStats() {
    if (_statsSent) return;
    _statsSent = true;
    ScanStats.scan(
      model: _yolo?.version ?? _yoloVersion,
      result: _result,
      frames: _frames,
      yoloFrames: _yoloFrames,
      trackedFrames: _trackedFrames,
      msSum: _msSum,
      lockMs: _lockMs,
      ai: _aiAsked,
    );
  }

  /// The version loaded for this scan (kept after the reader closes).
  String? _yoloVersion;
  String? _yoloAccel;

  /// Keeps the frame the scan ended on, when the owner turned samples on.
  String? _keepSample(String reason) {
    final job = _lastJob;
    if (job == null || !ScanSamples.instance.on) return null;
    return ScanSamples.instance.keep(
      images: Isolate.run(job._sampleImages),
      reason: reason,
      read: {
        'soc': _vote.socLocked ?? _vote.socSeen,
        'odoKm': _vote.odoLocked ?? _vote.odoSeen,
        'tempC': _vote.temp,
        'reader': _yoloFrames > 0 ? 'yolo' : 'seg',
        'frames': _frames,
        'yoloFrames': _yoloFrames,
      },
      model: _yoloVersion,
    );
  }

  /// What the frames show, for the next instruction and the overlay.
  Rect? _glassBox;
  double? _glassShare;
  int _noGlassFrames = 0;
  int _glareFrames = 0;
  int _darkFrames = 0;
  static const _darkMean = 40.0;
  static const _glareShare = 0.02;

  void _setReader(ScanReaderState state) {
    if (!mounted) return;
    setState(() => _readerState = state);
  }

  Future<void> _loadYolo() async {
    try {
      var local = await DashboardModelSync.instance.current();
      if (local == null) {
        // No model yet: fetch it now (also on mobile data, the owner is
        // waiting); this scan uses it as soon as it is ready.
        _setReader(ScanReaderState.downloading);
        local = await DashboardModelSync.instance.ensure(userWaiting: true);
      } else {
        // A newer active version replaces this one for the next scan.
        unawaited(
          DashboardModelSync.instance
              .ensure(userWaiting: true)
              .then((_) {}, onError: (_) {}),
        );
      }
      if (!mounted) return;
      if (local == null) {
        _log.line('yolo none');
        _setReader(ScanReaderState.none);
        return;
      }
      final reader = YoloDashboardReader.open(
        local.file,
        local.info.version,
        color: local.info.input == 'rgb',
      );
      if (!mounted) {
        reader?.close();
        return;
      }
      _yolo = reader;
      if (reader != null) {
        _yoloVersion = reader.version;
        _yoloAccel = reader.accel;
      }
      _log.line(
        'yolo ${reader == null ? 'unusable' : '${local.info.version} ${reader.accel}'}',
      );
      _setReader(
        reader == null ? ScanReaderState.unusable : ScanReaderState.ready,
      );
    } on Object catch (e) {
      _log.line('yolo failed ${e.runtimeType}');
      _setReader(ScanReaderState.unusable);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // ignore: discarded_futures
    ScanSamples.instance.load();
    // ignore: discarded_futures
    _loadYolo();
    _log.open().whenComplete(_start);
    // QA 170 R-40: the floating offline pill covered "Chụp ảnh"; like the
    // Stop button, nothing floats over this screen's bottom controls.
    scheduleMicrotask(() {
      if (_heldDock || !mounted) return;
      _heldDock = true;
      OfflineDock.stopButtons.value++;
    });
  }

  bool _heldDock = false;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sendStats();
    if (_heldDock) {
      _heldDock = false;
      scheduleMicrotask(() => OfflineDock.stopButtons.value--);
    }
    _hintTimer?.cancel();
    _aiTimer?.cancel();
    _stopCamera();
    _recognizer?.close();
    final yolo = _yolo;
    _yolo = null;
    if (yolo != null) {
      // A frame isolate may still be running the model.
      final inflight = _inflight;
      if (inflight == null) {
        yolo.close();
      } else {
        inflight.whenComplete(yolo.close);
      }
    }
    _log.line(
      'closed frames=$_frames soc=${_vote.socLocked} odo=${_vote.odoLocked}',
    );
    _log.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = _controller;
    if (state == AppLifecycleState.inactive) {
      // The permission prompt also makes the app inactive mid-start.
      if (controller == null || !controller.value.isInitialized) return;
      _stopCamera();
      if (mounted) setState(() {});
    } else if (state == AppLifecycleState.resumed && controller == null) {
      _start();
    }
  }

  Future<void> _start() async {
    if (_starting || _done) return;
    _starting = true;
    try {
      final cameras = _camera == null ? await widget.loadCameras() : null;
      _camera ??= cameras!
          .where((c) => c.lensDirection == CameraLensDirection.back)
          .followedBy(cameras)
          .firstOrNull;
      final camera = _camera;
      if (camera == null) {
        if (mounted) setState(() => _problem = _CameraProblem.unavailable);
        return;
      }
      // 1080p: seven-segment digits need pixels; one frame at a time keeps
      // the preview smooth.
      final controller = CameraController(
        camera,
        ResolutionPreset.veryHigh,
        enableAudio: false,
        imageFormatGroup: Platform.isIOS
            ? ImageFormatGroup.bgra8888
            : ImageFormatGroup.nv21,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      _recognizer ??= TextRecognizer(script: TextRecognitionScript.latin);
      try {
        _maxZoom = math.min(_zoomLimit, await controller.getMaxZoomLevel());
        _zoom = 1;
      } on Object {
        _maxZoom = 1; // no zoom on this camera: only the hint
      }
      if (_torch) {
        await controller.setFlashMode(FlashMode.torch).catchError((_) {});
      }
      await controller.startImageStream(_onFrame);
      _log.line(
        'camera ${camera.name} lens=${camera.lensDirection.name} '
        'sensor=${camera.sensorOrientation} preview=${controller.value.previewSize} '
        'prior=${widget.lastOdoKm}',
      );
      setState(() {
        _controller = controller;
        _problem = _CameraProblem.none;
      });
      // QA 135: the first scan explains the window and the capture button.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ScreenTour.maybeShow(
            context,
            ScreenTour.scan,
            GuideRegistry.scanTourSteps(),
          );
        }
      });
      _hintTimer?.cancel();
      _hintTimer = Timer(_hintAfter, () {
        if (mounted && !_vote.bothLocked) setState(() => _showHint = true);
      });
    } on CameraException catch (e) {
      _log.line('camera error ${e.code}');
      if (!mounted) return;
      setState(
        () =>
            _problem = e.code.contains('Access') || e.code.contains('ermission')
            ? _CameraProblem.denied
            : _CameraProblem.unavailable,
      );
    } on Object catch (e) {
      _log.line('start failed ${e.runtimeType}');
      if (mounted) setState(() => _problem = _CameraProblem.unavailable);
    } finally {
      _starting = false;
    }
  }

  void _stopCamera() {
    final controller = _controller;
    _controller = null;
    if (controller == null) return;
    () async {
      try {
        if (controller.value.isStreamingImages) {
          await controller.stopImageStream();
        }
      } on Object {
        // Disposing below stops it anyway.
      }
      await controller.dispose();
    }();
  }

  void _onFrame(CameraImage image) {
    if (_busy || _done || _capturing || !mounted) return;
    final now = DateTime.now();
    if (now.difference(_lastFrameAt) < _frameGap) return;
    final degrees = _rotationDegrees();
    final format = InputImageFormatValue.fromRawValue(image.format.raw);
    final ok =
        degrees != null &&
        image.planes.length == 1 &&
        (Platform.isAndroid
            ? format == InputImageFormat.nv21
            : format == InputImageFormat.bgra8888);
    if (!ok) {
      _log.once(
        'skip-format',
        'frame skipped format=${image.format.raw} planes=${image.planes.length}',
      );
      return;
    }
    _log.sample(image, _frames);
    final plane = image.planes.first;
    final quarter = degrees == 90 || degrees == 270;
    _imageSize = quarter
        ? Size(image.height.toDouble(), image.width.toDouble())
        : Size(image.width.toDouble(), image.height.toDouble());
    // The plane is only valid during this callback: copy what the isolate
    // reads (Android: just the luminance rows).
    final guide = _guideRoi(_imageSize!);
    final job = _FrameJob(
      // A colour model also needs the NV21 chroma rows after them.
      // Samples keep the frame in colour too.
      bytes:
          Platform.isAndroid && _yolo?.color != true && !ScanSamples.instance.on
          ? Uint8List.fromList(
              plane.bytes.sublist(0, plane.bytesPerRow * image.height),
            )
          : Uint8List.fromList(plane.bytes),
      width: image.width,
      height: image.height,
      bytesPerRow: plane.bytesPerRow,
      rotation: degrees,
      bgra: Platform.isIOS,
      roi: guide?.roi,
      window: guide?.window,
      templateId: widget.template?.id,
      yoloAddress: _yolo?.address,
      yoloSize: _yolo?.inputSize,
      yoloColor: _yolo?.color ?? false,
      track:
          _yolo != null &&
              _track != null &&
              _zoom == _trackZoom &&
              now.difference(_trackAt) < _trackFor
          ? _track
          : null,
    );
    _lastJob = job;
    final text = _noSegments >= 4 && _noSegments % 2 == 0
        ? _inputImage(image, degrees, format!)
        : null;
    _busy = true;
    _lastFrameAt = now;
    final run = _process(job, text).whenComplete(() => _busy = false);
    _inflight = run;
    run.whenComplete(() {
      if (identical(_inflight, run)) _inflight = null;
    });
  }

  /// The guide window as fractions of the upright frame, with a margin
  /// (the preview is cover-fitted to the screen). Null before layout.
  ({Rect roi, Rect window})? _guideRoi(Size upright) {
    final guide = _guideKey.currentContext?.findRenderObject();
    final stack = _stackKey.currentContext?.findRenderObject();
    if (guide is! RenderBox || stack is! RenderBox) return null;
    if (!guide.hasSize || !stack.hasSize) return null;
    final screen = stack.size;
    final window = DashboardScanGuide.windowFor(
      guide.size,
      widget.template,
    ).shift(guide.localToGlobal(Offset.zero, ancestor: stack));
    final scale = math.max(
      screen.width / upright.width,
      screen.height / upright.height,
    );
    final shownW = upright.width * scale, shownH = upright.height * scale;
    final ox = (screen.width - shownW) / 2, oy = (screen.height - shownH) / 2;
    final r = Rect.fromLTRB(
      (window.left - ox) / shownW,
      (window.top - oy) / shownH,
      (window.right - ox) / shownW,
      (window.bottom - oy) / shownH,
    );
    final mx = r.width * 0.12, my = r.height * 0.18;
    final roi = Rect.fromLTRB(
      math.max(0, r.left - mx),
      math.max(0, r.top - my),
      math.min(1, r.right + mx),
      math.min(1, r.bottom + my),
    );
    if (roi.width <= 0.1 || roi.height <= 0.05) return null;
    // QA 142: the template's glass inside the crop, for the zones.
    return (
      roi: roi,
      window: Rect.fromLTRB(
        (r.left - roi.left) / roi.width,
        (r.top - roi.top) / roi.height,
        (r.right - roi.left) / roi.width,
        (r.bottom - roi.top) / roi.height,
      ),
    );
  }

  /// QA 159: zoom in while the cluster is small in the window, in steps at
  /// least 0.6 s apart; at the limit, ask to come closer.
  ///
  /// QA 160: the glass counts only when the frame also read the ODO or
  /// the temperature (the % alone can sit in a glass found in the wrong
  /// place); zoomed in and both gone for a few frames, back to 1×.
  void _followGlass(double? share, DashboardLayoutReading reading) {
    if (_done) return;
    final placed = reading.odoKm != null || reading.tempC != null;
    final controller = _controller;
    if (_zoom > 1.01) {
      _lostFrames = placed ? 0 : _lostFrames + 1;
      if (_lostFrames >= _zoomBackAfter && controller != null) {
        _lostFrames = 0;
        _smallFrames = 0;
        _zoom = 1;
        _maxZoom = 1; // no more zoom in this scan: only the hint
        _lastZoomAt = DateTime.now();
        controller
            .setZoomLevel(1)
            .then(
              (_) => _log.line('zoom back 1.00 (no ODO, no temperature)'),
              onError: (_) {},
            );
        return;
      }
    }
    if (share == null || !placed) return;
    _smallFrames = share < _zoomBelow ? _smallFrames + 1 : 0;
    final atLimit = _zoom >= _maxZoom - 0.01;
    final tooFar = atLimit && share < _tooFarBelow;
    if (tooFar != _tooFar && mounted) setState(() => _tooFar = tooFar);
    if (controller == null || atLimit || _smallFrames < 3) return;
    final now = DateTime.now();
    if (now.difference(_lastZoomAt) < const Duration(milliseconds: 600)) return;
    final next = math.min(_maxZoom, _zoom * (_zoomTarget / share));
    if (next <= _zoom + 0.05) return;
    _lastZoomAt = now;
    _smallFrames = 0;
    controller
        .setZoomLevel(next)
        .then(
          (_) {
            _zoom = next;
            _log.line(
              'zoom ${next.toStringAsFixed(2)} share=${share.toStringAsFixed(2)}',
            );
          },
          onError: (_) {
            _maxZoom = _zoom; // refused: stop trying, the hint takes over
          },
        );
  }

  int? _rotationDegrees() {
    final camera = _camera;
    final controller = _controller;
    if (camera == null || controller == null) return null;
    if (Platform.isIOS) return camera.sensorOrientation;
    final device = switch (controller.value.deviceOrientation) {
      DeviceOrientation.portraitUp => 0,
      DeviceOrientation.landscapeLeft => 90,
      DeviceOrientation.portraitDown => 180,
      DeviceOrientation.landscapeRight => 270,
    };
    return camera.lensDirection == CameraLensDirection.front
        ? (camera.sensorOrientation + device) % 360
        : (camera.sensorOrientation - device + 360) % 360;
  }

  /// ML Kit input (fallback for dashboards that are not seven-segment).
  InputImage? _inputImage(
    CameraImage image,
    int degrees,
    InputImageFormat format,
  ) {
    final rotation = InputImageRotationValue.fromRawValue(degrees);
    if (rotation == null) return null;
    final plane = image.planes.first;
    return InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: Size(image.width.toDouble(), image.height.toDouble()),
        rotation: rotation,
        format: format,
        bytesPerRow: plane.bytesPerRow,
      ),
    );
  }

  Future<void> _process(_FrameJob job, InputImage? text) async {
    final watch = Stopwatch()..start();
    final frame = await _FrameJob.read(job, widget.lastOdoKm);
    _followGlass(frame.glassShare, frame.reading);
    if (frame.reading.tempC != null) _tempBox = frame.reading.tempBox;
    final hasDigits = frame.hasDigits;
    _noSegments = hasDigits ? 0 : _noSegments + 1;
    var reading = frame.reading;
    final recognizer = _recognizer;
    if (!hasDigits && text != null && recognizer != null) {
      try {
        reading = DashboardLayoutParser.parse(
          DashboardOcr.tokensOf(await recognizer.processImage(text)),
          lastOdoKm: widget.lastOdoKm,
        );
      } on Object catch (e) {
        _log.line('ocr failed ${e.runtimeType}');
      }
    }
    if (!mounted || _done) return;
    _frames++;
    _msSum += watch.elapsedMilliseconds;
    _firstFrameAt ??= DateTime.now();
    if (frame.source?.startsWith('yolo') ?? false) _yoloFrames++;
    if (frame.source == 'yolo-track') _trackedFrames++;
    _follow(frame.glassBox, frame.sawGlass);
    final light = frame.light;
    _noGlassFrames = frame.sawGlass == false ? _noGlassFrames + 1 : 0;
    _glareFrames = light != null && light.glare >= _glareShare
        ? _glareFrames + 1
        : 0;
    _darkFrames = light != null && light.mean < _darkMean ? _darkFrames + 1 : 0;
    // The image model gets one turn if the phone has not locked both
    // numbers after a moment (QA 135).
    _aiTimer ??= Timer(_aiAfter, _askAi);
    _log.line(
      'frame $_frames ${watch.elapsedMilliseconds}ms '
      '${frame.source ?? (hasDigits ? 'seg' : (text != null ? 'mlkit' : 'none'))} '
      'img=${_imageSize?.width.round()}x${_imageSize?.height.round()} '
      'roi=${job.roi} '
      'soc=${reading.soc}${reading.socConfident ? '' : '?'} '
      'odo=${reading.odoKm}${reading.odoConfident ? '' : '?'} '
      'temp=${reading.tempC} '
      'cand=${reading.socCandidates}/${reading.odoCandidates} '
      // QA 160: where the glass was found and how far the camera zoomed.
      'glass=${frame.glassShare?.toStringAsFixed(2)} '
      'zoom=${_zoom.toStringAsFixed(2)} '
      'conf=${reading.socConf?.toStringAsFixed(2)}/'
      '${reading.odoConf?.toStringAsFixed(2)} '
      'light=${light?.mean.round()}/${light?.glare.toStringAsFixed(3)} '
      'track=${job.track != null}/$_trackedFrames',
    );
    final socBefore = _vote.socLocked;
    final odoBefore = _vote.odoLocked;
    _vote.add(reading);
    final locked =
        (socBefore == null && _vote.socLocked != null) ||
        (odoBefore == null && _vote.odoLocked != null);
    if (locked) HapticFeedback.selectionClick();
    setState(() {
      _socBox = reading.socBox ?? _socBox;
      _odoBox = (reading.odoConfident ? reading.odoBox : null) ?? _odoBox;
      _glassBox =
          frame.glassBox ?? (frame.sawGlass == false ? null : _glassBox);
      _glassShare = frame.glassShare ?? _glassShare;
    });
    if (_vote.bothLocked) _finish();
  }

  Future<void> _askAi() async {
    final job = _lastJob;
    if (_aiAsked || _done || _vote.bothLocked || job == null || !mounted) {
      return;
    }
    _aiAsked = true;
    try {
      final png = await Isolate.run(() => _FrameJob.png(job));
      final result = await _ai.read(png, lastOdoKm: widget.lastOdoKm);
      _log.line(
        'ai soc=${result.soc} odo=${result.odoKm} conf=${result.confidence}',
      );
      _mergeAi(result);
    } on PinovaApiException catch (e) {
      _log.line('ai unavailable ${e.code}');
    } on Object catch (e) {
      _log.line('ai failed ${e.runtimeType}');
    }
  }

  /// The model's numbers fill what the frames have not locked; the owner
  /// still checks them on the next sheet.
  void _mergeAi(DashboardAiResult result) {
    if (!mounted || _done || result.isEmpty) return;
    final last = widget.lastOdoKm;
    final odo = result.odoKm;
    final odoOk = odo != null && (last == null || odo >= last - 1);
    setState(() {
      if (_vote.socLocked == null && result.soc != null) {
        _vote.socLocked = result.soc;
        _aiAssisted = true;
      }
      if (_vote.odoLocked == null && odoOk) {
        _vote.odoLocked = odo;
        _aiAssisted = true;
      }
    });
    if (_vote.bothLocked) _finish();
  }

  void _follow(Rect? glass, bool? sawGlass) {
    final size = _imageSize;
    if (sawGlass != true || glass == null || size == null || size.width <= 0) {
      if (sawGlass == false) _track = null;
      return;
    }
    final room = _trackRoom;
    final r = Rect.fromLTRB(
      glass.left - glass.width * room,
      glass.top - glass.height * room,
      glass.right + glass.width * room,
      glass.bottom + glass.height * room,
    );
    _track = Rect.fromLTRB(
      (r.left / size.width).clamp(0.0, 1.0),
      (r.top / size.height).clamp(0.0, 1.0),
      (r.right / size.width).clamp(0.0, 1.0),
      (r.bottom / size.height).clamp(0.0, 1.0),
    );
    _trackAt = DateTime.now();
    _trackZoom = _zoom;
  }

  String? get _socText {
    final v = _vote.socLocked ?? _vote.socSeen;
    return v == null ? null : '$v%';
  }

  String? get _odoText {
    final v = _vote.odoLocked ?? _vote.odoSeen;
    return v == null ? null : '${DashboardScanPanel._km(v)} km';
  }

  Future<void> _finish() async {
    if (_done) return;
    setState(() => _done = true);
    _hintTimer?.cancel();
    HapticFeedback.mediumImpact();
    _result = 'locked';
    final first = _firstFrameAt;
    _lockMs = first == null
        ? null
        : DateTime.now().difference(first).inMilliseconds;
    final reading = DashboardReading(
      soc: _vote.socLocked,
      odoKm: _vote.odoLocked,
      socCandidates: [if (_vote.socLocked != null) _vote.socLocked!],
      odoCandidates: [if (_vote.odoLocked != null) _vote.odoLocked!],
      odoFromLabel: _vote.odoLocked != null,
      frames: _vote.needed,
      aiAssisted: _aiAssisted,
      tempC: _vote.temp,
      source: _yoloFrames > 0 ? 'yolo $_yoloVersion' : 'seg',
      sampleId: _keepSample(_aiAssisted ? 'ai' : 'locked'),
      model: _yoloVersion,
    );
    // The frame stays on screen with what was read, until the owner says.
    try {
      await _controller?.pausePreview();
    } on Object {
      // Older cameras keep the live view; the card still asks.
    }
    if (mounted) setState(() => _confirming = reading);
  }

  void _useConfirmed() {
    final reading = _confirming;
    if (reading == null) return;
    HapticFeedback.lightImpact();
    Navigator.of(context).pop(DashboardScanResult(reading: reading));
  }

  Future<void> _rescan() async {
    if (_confirming == null) return;
    setState(() {
      _confirming = null;
      _vote.reset();
      _socBox = null;
      _odoBox = null;
      _tempBox = null;
      _glassBox = null;
      _result = 'closed';
      _lockMs = null;
      _firstFrameAt = null;
      _done = false;
    });
    try {
      await _controller?.resumePreview();
    } on Object {
      // Live view never paused.
    }
  }

  Future<void> _toggleTorch() async {
    final controller = _controller;
    if (controller == null) return;
    final next = !_torch;
    try {
      await controller.setFlashMode(next ? FlashMode.torch : FlashMode.off);
      if (mounted) setState(() => _torch = next);
    } on Object {
      // No torch on this camera.
    }
  }

  /// Full-resolution still: sharper than a stream frame in poor light.
  Future<void> _capture() async {
    final controller = _controller;
    if (controller == null || _capturing || _done) return;
    setState(() {
      _capturing = true;
      _captureNote = null;
    });
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
      final shot = await controller.takePicture();
      await _log.keep(shot.path);
      // The interpreter runs one frame at a time.
      try {
        await _inflight;
      } on Object {
        // The frame's own error is logged by it.
      }
      var read = await DashboardReader.readFile(
        shot.path,
        lastOdoKm: widget.lastOdoKm,
        yolo: _yolo,
      );
      var ai = false;
      if (read.soc == null || read.odoKm == null) {
        // The photo's turn with the image model (QA 135).
        try {
          final png = await DashboardReader.pngOfFile(shot.path);
          if (png != null) {
            final result = await _ai.read(png, lastOdoKm: widget.lastOdoKm);
            final last = widget.lastOdoKm;
            final odoOk =
                result.odoKm != null &&
                (last == null || result.odoKm! >= last - 1);
            ai =
                (read.soc == null && result.soc != null) ||
                (read.odoKm == null && odoOk);
            read = DashboardReading(
              soc: read.soc ?? result.soc,
              odoKm: read.odoKm ?? (odoOk ? result.odoKm : null),
              socCandidates: read.socCandidates,
              odoCandidates: read.odoCandidates,
              odoFromLabel: read.odoFromLabel,
              rawText: read.rawText,
              tempC: read.tempC,
            );
          }
        } on Object catch (e) {
          _log.line('still ai failed ${e.runtimeType}');
        }
      }
      unawaited(File(shot.path).delete().then((_) {}, onError: (_) {}));
      _log.line(
        'still ${read.source} soc=${read.soc} odo=${read.odoKm} ai=$ai | ${read.rawText.replaceAll('\n', ' / ')}',
      );
      if (!mounted) return;
      final reading = DashboardReading(
        soc: _vote.socLocked ?? read.soc,
        odoKm: _vote.odoLocked ?? read.odoKm,
        socCandidates: read.socCandidates,
        odoCandidates: read.odoCandidates,
        odoFromLabel: read.odoFromLabel,
        rawText: read.rawText,
        aiAssisted: ai || _aiAssisted,
        tempC: _vote.temp ?? read.tempC,
        source: read.source,
        model: _yoloVersion,
      );
      if (!reading.isEmpty) {
        _done = true;
        _result = 'photo';
        HapticFeedback.mediumImpact();
        Navigator.of(context).pop(DashboardScanResult(reading: reading));
        return;
      }
      setState(
        () => _captureNote =
            'Ảnh chưa đọc được số nào. Đưa gần hơn và nghiêng nhẹ để tránh lóa.',
      );
    } on Object {
      if (mounted) {
        setState(() => _captureNote = 'Không chụp được. Hãy thử lại.');
      }
    } finally {
      if (mounted && !_done) {
        setState(() => _capturing = false);
        final current = _controller;
        if (current != null && !current.value.isStreamingImages) {
          try {
            await current.startImageStream(_onFrame);
          } on Object {
            // The owner can still capture, pick a photo or type.
          }
        }
      }
    }
  }

  void _usePartial() {
    if (_done || !_vote.anyLocked) return;
    _done = true;
    _result = 'partial';
    Navigator.of(context).pop(
      DashboardScanResult(
        reading: DashboardReading(
          soc: _vote.socLocked,
          odoKm: _vote.odoLocked,
          frames: _vote.needed,
          tempC: _vote.temp,
          source: _yoloFrames > 0 ? 'yolo $_yoloVersion' : 'seg',
          sampleId: _keepSample('partial'),
          model: _yoloVersion,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final ready = controller != null && controller.value.isInitialized;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          key: _stackKey,
          fit: StackFit.expand,
          children: [
            if (ready)
              ClipRect(
                child: FittedBox(
                  fit: BoxFit.cover,
                  child: SizedBox(
                    width: controller.value.previewSize!.height,
                    height: controller.value.previewSize!.width,
                    child: CameraPreview(
                      controller,
                      child: CustomPaint(
                        painter: _FoundPainter(
                          imageSize: _imageSize,
                          glassBox: _glassBox,
                          socText: _socText,
                          odoText: _odoText,
                          tempText: _vote.temp == null
                              ? null
                              : '${_vote.temp}°C',
                          socProgress: _vote.socProgress,
                          odoProgress: _vote.odoProgress,
                          socBox: _socBox,
                          odoBox: _odoBox,
                          tempBox: _tempBox,
                          socLocked: _vote.socLocked != null,
                          odoLocked: _vote.odoLocked != null,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            Column(
              children: [
                SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    child: Row(
                      children: [
                        LuxeCircleButton(
                          icon: Icons.close_rounded,
                          tooltip: 'Đóng',
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                'Quét đồng hồ xe',
                                key: ValueKey('scan-title'),
                                textAlign: TextAlign.center,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: LuxeText.item,
                              ),
                              ScanReaderChip(
                                label: scanReaderShort(
                                  _readerState,
                                  version: _yoloVersion,
                                ),
                                detail: _readerOpen || DevViewScope.on(context)
                                    ? scanReaderDetail(
                                        _readerState,
                                        version: _yoloVersion,
                                        yoloFrames: _yoloFrames,
                                        frames: _frames,
                                        msSum: _msSum,
                                        trackedFrames: _trackedFrames,
                                        accel: _yoloAccel,
                                      )
                                    : null,
                                onTap: () =>
                                    setState(() => _readerOpen = !_readerOpen),
                              ),
                            ],
                          ),
                        ),
                        LuxeCircleButton(
                          key: const ValueKey('scan-torch'),
                          icon: _torch
                              ? Icons.flashlight_on_rounded
                              : Icons.flashlight_off_rounded,
                          tooltip: _torch ? 'Tắt đèn' : 'Bật đèn',
                          color: _torch
                              ? LuxeColors.champagne
                              : LuxeColors.text,
                          onPressed: ready ? _toggleTorch : null,
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: _problem == _CameraProblem.none
                      ? DashboardScanGuide(
                          key: _guideKey,
                          ready: ready,
                          template: widget.template,
                          scanning: ready && !_done && !_capturing,
                          socLocked: _vote.socLocked != null,
                          odoLocked: _vote.odoLocked != null,
                          hint: scanGuidance(
                            socLocked: _vote.socLocked != null,
                            odoLocked: _vote.odoLocked != null,
                            blindFrames: _noSegments,
                            tooFar: _tooFar,
                            noGlassFrames: _noGlassFrames,
                            glareFrames: _glareFrames,
                            darkFrames: _darkFrames,
                            torchOn: _torch,
                            glassShare: _glassShare,
                          ),
                        )
                      : _CameraProblemView(
                          denied: _problem == _CameraProblem.denied,
                        ),
                ),
                DashboardScanPanel(
                  socSeen: _vote.socSeen,
                  socLocked: _vote.socLocked,
                  odoSeen: _vote.odoSeen,
                  odoLocked: _vote.odoLocked,
                  tempC: _vote.temp,
                  tempLocked: _vote.tempLocked != null,
                  scanning: ready && !_done,
                  capturing: _capturing,
                  note:
                      _captureNote ??
                      (_showHint && !_vote.bothLocked
                          ? 'Chưa đọc rõ. Nghiêng nhẹ điện thoại để tránh lóa, '
                                'đưa gần hơn hoặc bấm Chụp ảnh.'
                          : null),
                  confirming: _confirming != null,
                  onConfirm: _confirming == null ? null : _useConfirmed,
                  onRescan: _confirming == null ? null : _rescan,
                  onCapture: ready && !_done ? _capture : null,
                  onUse: _vote.anyLocked && !_vote.bothLocked && !_done
                      ? _usePartial
                      : null,
                  onGallery: () {
                    _result = 'gallery';
                    Navigator.of(
                      context,
                    ).pop(const DashboardScanResult(wantsGallery: true));
                  },
                  onManual: () {
                    _result = 'manual';
                    Navigator.of(context).pop();
                  },
                  onOpenSettings: _problem == _CameraProblem.denied
                      ? openAppSettings
                      : null,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Light on the glass of one frame: its mean brightness and the share of
/// blown-out pixels (glare), sampled every other pixel. Hints only.
class ScanLight {
  const ScanLight(this.mean, this.glare);

  final double mean;
  final double glare;

  static ScanLight? of(GrayImage image, Rect? region) {
    final r =
        region ??
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
    final x0 = r.left.floor().clamp(0, image.width - 1);
    final x1 = r.right.ceil().clamp(x0 + 1, image.width);
    final y0 = r.top.floor().clamp(0, image.height - 1);
    final y1 = r.bottom.ceil().clamp(y0 + 1, image.height);
    var sum = 0, n = 0, blown = 0;
    for (var y = y0; y < y1; y += 2) {
      final row = y * image.width;
      for (var x = x0; x < x1; x += 2) {
        final v = image.pixels[row + x];
        sum += v;
        if (v >= 250) blown++;
        n++;
      }
    }
    return n == 0 ? null : ScanLight(sum / n, blown / n);
  }
}

/// What the scanner asks the owner to do next, from what the frames
/// really show (28/11/2026). Null keeps the default line.
String? scanGuidance({
  required bool socLocked,
  required bool odoLocked,
  required int blindFrames,
  bool tooFar = false,
  int noGlassFrames = 0,
  int glareFrames = 0,
  int darkFrames = 0,
  bool torchOn = false,
  double? glassShare,
}) {
  if (socLocked && odoLocked) return 'Đã đọc xong';
  if (tooFar) return 'Đưa điện thoại gần màn hình xe hơn.';
  if (noGlassFrames >= 6) {
    return 'Chưa thấy màn hình xe. Hướng camera vào đồng hồ.';
  }
  if (darkFrames >= 4 && !torchOn) {
    return 'Hơi tối. Bật đèn ở góc trên để đọc rõ hơn.';
  }
  if (glareFrames >= 3) {
    return 'Có vệt lóa trên màn hình xe. Nghiêng nhẹ điện thoại.';
  }
  if (glassShare != null && glassShare < 0.35) {
    return 'Đưa điện thoại gần hơn một chút.';
  }
  return scanHint(
    socLocked: socLocked,
    odoLocked: odoLocked,
    blindFrames: blindFrames,
  );
}

/// The reader in a few words for the chip under the title.
String scanReaderShort(ScanReaderState state, {String? version}) {
  switch (state) {
    case ScanReaderState.checking:
      return 'Đang kiểm tra bộ đọc';
    case ScanReaderState.downloading:
      return 'Đang tải mô hình';
    case ScanReaderState.ready:
      final tag = RegExp(r'v\d+$').firstMatch(version ?? '')?.group(0);
      return tag == null ? 'YOLO' : 'YOLO $tag';
    case ScanReaderState.none:
    case ScanReaderState.unusable:
      return 'Bộ đọc 7 đoạn';
  }
}

/// The chip's detail: the full line plus speed and tracking.
String scanReaderDetail(
  ScanReaderState state, {
  String? version,
  int yoloFrames = 0,
  int frames = 0,
  int msSum = 0,
  int trackedFrames = 0,
  String? accel,
}) {
  final line = scanReaderLabel(
    state,
    version: version,
    yoloFrames: yoloFrames,
    frames: frames,
  );
  final how = accel == null ? '' : ' · $accel';
  if (frames == 0) return '$line$how';
  final ms = (msSum / frames).round();
  final tracked = trackedFrames > 0 ? ' · bám kính $trackedFrames' : '';
  return '$line · $ms ms/khung$tracked$how';
}

/// Tappable chip naming the reader; its [detail] opens under it.
class ScanReaderChip extends StatelessWidget {
  const ScanReaderChip({
    super.key,
    required this.label,
    this.detail,
    required this.onTap,
  });

  final String label;
  final String? detail;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final text = detail;
    return Semantics(
      button: true,
      label: text ?? 'Bộ đọc: $label',
      excludeSemantics: true,
      child: InkWell(
        key: const ValueKey('scan-reader'),
        borderRadius: BorderRadius.circular(24),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: LuxeColors.glass,
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(color: LuxeColors.hairline),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 3,
                  ),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: LuxeText.caption.copyWith(
                      color: LuxeColors.platinumHi,
                    ),
                  ),
                ),
              ),
              if (text != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    text,
                    key: const ValueKey('scan-reader-detail'),
                    textAlign: TextAlign.center,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: LuxeText.caption.copyWith(color: LuxeColors.muted),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Which reader the scanner runs.
enum ScanReaderState { checking, downloading, ready, none, unusable }

/// The line under the scanner's title: the owner's model and its version
/// when it reads, otherwise why the 7-segment reader does.
String scanReaderLabel(
  ScanReaderState state, {
  String? version,
  int yoloFrames = 0,
  int frames = 0,
}) {
  switch (state) {
    case ScanReaderState.checking:
      return 'Bộ đọc: đang kiểm tra mô hình';
    case ScanReaderState.downloading:
      return 'Bộ đọc: đang tải mô hình mới';
    case ScanReaderState.ready:
      final read = frames > 0 ? ' · đọc $yoloFrames/$frames khung' : '';
      return 'Bộ đọc: YOLO ${version ?? ''}$read';
    case ScanReaderState.none:
      return 'Bộ đọc: 7 đoạn (chưa có mô hình)';
    case ScanReaderState.unusable:
      return 'Bộ đọc: 7 đoạn (mô hình không chạy được trên máy này)';
  }
}

/// QA 156: the line under the window says what to do next. Null keeps
/// the default (get the cluster inside the window).
String? scanHint({
  required bool socLocked,
  required bool odoLocked,
  required int blindFrames,
  bool tooFar = false,
}) {
  if (socLocked && odoLocked) return 'Đã đọc xong';
  // QA 159: zoomed in as far as the camera goes and still small.
  if (tooFar) return 'Đưa điện thoại gần màn hình xe hơn.';
  if (socLocked) return 'Đã có % pin. Giữ yên để đọc ODO.';
  if (odoLocked) return 'Đã có ODO. Giữ yên để đọc % pin.';
  if (blindFrames >= 8) {
    return 'Chưa thấy chữ số. Đưa điện thoại gần màn hình xe hơn.';
  }
  return null;
}

class _CameraProblemView extends StatelessWidget {
  const _CameraProblemView({required this.denied});

  final bool denied;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.no_photography_rounded,
            size: 44,
            color: LuxeColors.platinumMid,
          ),
          const SizedBox(height: 14),
          Text(
            denied
                ? 'Cần quyền camera để quét đồng hồ. Bạn vẫn có thể chọn ảnh '
                      'hoặc nhập tay.'
                : 'Không mở được camera. Bạn vẫn có thể chọn ảnh hoặc nhập tay.',
            key: const ValueKey('scan-camera-problem'),
            textAlign: TextAlign.center,
            style: LuxeText.body,
          ),
        ],
      ),
    ),
  );
}

/// Live values and actions under the viewfinder.
class DashboardScanPanel extends StatelessWidget {
  const DashboardScanPanel({
    super.key,
    this.socSeen,
    this.socLocked,
    this.odoSeen,
    this.odoLocked,
    this.tempC,
    this.tempLocked = false,
    this.scanning = false,
    this.capturing = false,
    this.note,
    this.onCapture,
    this.onUse,
    this.onGallery,
    this.onManual,
    this.onOpenSettings,
    this.confirming = false,
    this.onConfirm,
    this.onRescan,
  });

  /// Both numbers are read: the owner checks them against the cluster.
  final bool confirming;
  final VoidCallback? onConfirm;
  final VoidCallback? onRescan;

  final int? socSeen;
  final int? socLocked;
  final double? odoSeen;
  final double? odoLocked;

  /// Battery temperature read on the cluster (QA 142).
  final int? tempC;
  final bool tempLocked;
  final bool scanning;
  final bool capturing;
  final String? note;
  final VoidCallback? onCapture;
  final VoidCallback? onUse;
  final VoidCallback? onGallery;
  final VoidCallback? onManual;
  final VoidCallback? onOpenSettings;

  static String _km(double km) => km == km.roundToDouble()
      ? groupThousands(km.round())
      : km.toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final socValue = socLocked ?? socSeen;
    final odoValue = odoLocked ?? odoSeen;
    // Large text: the panel scrolls instead of pushing the viewfinder away.
    final maxHeight = MediaQuery.sizeOf(context).height * 0.62;
    return Container(
      width: double.infinity,
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: const BoxDecoration(
        color: LuxeColors.sheet,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        border: Border(top: BorderSide(color: LuxeColors.hairline)),
      ),
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          16,
          16,
          16,
          12 + MediaQuery.paddingOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: _ScanTile(
                    key: const ValueKey('scan-soc'),
                    label: 'PIN',
                    value: socValue == null ? null : '$socValue',
                    unit: '%',
                    locked: socLocked != null,
                    scanning: scanning,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _ScanTile(
                    key: const ValueKey('scan-odo'),
                    label: 'ODO',
                    value: odoValue == null ? null : _km(odoValue),
                    unit: 'km',
                    locked: odoLocked != null,
                    scanning: scanning,
                  ),
                ),
              ],
            ),
            if (tempC != null) ...[
              const SizedBox(height: 10),
              BatteryTempLine(
                key: const ValueKey('scan-temp'),
                tempC: tempC!,
                confirmed: tempLocked,
              ),
            ],
            const SizedBox(height: 12),
            if (confirming) ...[
              const Text(
                'Đã đọc xong. So với đồng hồ xe rồi chọn Dùng số này.',
                key: ValueKey('scan-confirm-note'),
                textAlign: TextAlign.center,
                style: LuxeText.body,
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const ValueKey('scan-confirm'),
                onPressed: onConfirm,
                icon: const Icon(Icons.check_rounded),
                label: const Text('Dùng số này'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('scan-rescan'),
                onPressed: onRescan,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Quét lại'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
              ),
            ] else if (onOpenSettings != null) ...[
              FilledButton.icon(
                key: const ValueKey('scan-settings'),
                onPressed: onOpenSettings,
                icon: const Icon(Icons.settings_rounded),
                label: const Text('Mở cài đặt quyền'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
              ),
              const SizedBox(height: 8),
            ] else if (onUse != null) ...[
              FilledButton.icon(
                key: const ValueKey('scan-use'),
                onPressed: onUse,
                icon: const Icon(Icons.check_rounded),
                label: const Text('Dùng số đã đọc'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (note != null && !confirming) ...[
              const SizedBox(height: 12),
              LuxeNotice(
                key: const ValueKey('scan-note'),
                icon: Icons.wb_sunny_rounded,
                color: LuxeColors.champagne,
                message: note!,
              ),
            ],
            const SizedBox(height: 4),
            if (!confirming)
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (onCapture != null || capturing)
                    KeyedSubtree(
                      key: GuideRegistry.keyScanCapture,
                      child: TextButton.icon(
                        key: const ValueKey('scan-capture'),
                        onPressed: capturing ? null : onCapture,
                        icon: capturing
                            ? const SizedBox.square(
                                dimension: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.camera_alt_rounded),
                        label: const Text('Chụp ảnh'),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                      ),
                    ),
                  TextButton.icon(
                    key: const ValueKey('scan-gallery'),
                    onPressed: onGallery,
                    icon: const Icon(Icons.photo_library_rounded),
                    label: const Text('Chọn ảnh'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                  ),
                  TextButton.icon(
                    key: const ValueKey('scan-manual'),
                    onPressed: onManual,
                    icon: const Icon(Icons.keyboard_rounded),
                    label: const Text('Nhập tay'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _ScanTile extends StatelessWidget {
  const _ScanTile({
    super.key,
    required this.label,
    required this.value,
    required this.unit,
    required this.locked,
    required this.scanning,
  });

  final String label;
  final String? value;
  final String unit;
  final bool locked;
  final bool scanning;

  @override
  Widget build(BuildContext context) {
    // QA 156: a number being confirmed is not a caution (champagne).
    final color = locked
        ? LuxeColors.emerald
        : value != null
        ? context.planAccent
        : LuxeColors.platinumMid;
    final status = locked
        ? 'Đã khớp'
        : value != null
        ? 'Đang xác nhận'
        : scanning
        ? 'Đang tìm'
        : 'Chưa có';
    return Semantics(
      container: true,
      label: '$label ${value == null ? 'chưa có' : '$value $unit'}, $status',
      excludeSemantics: true,
      child: _catch(
        context,
        color,
        AnimatedContainer(
          duration: const Duration(milliseconds: 260),
          curve: LuxeMotion.enter,
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            color: color.withValues(alpha: locked ? 0.10 : 0.05),
            border: Border.all(
              color: color.withValues(alpha: locked ? 0.55 : 0.25),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: LuxeText.eyebrow,
                    ),
                  ),
                  const Spacer(),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    child: locked
                        ? const Icon(
                            Icons.check_circle_rounded,
                            key: ValueKey('locked'),
                            size: 18,
                            color: LuxeColors.emerald,
                          )
                        : const SizedBox(key: ValueKey('open'), height: 18),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: 40,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 180),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: value ?? '—'),
                          if (value != null)
                            TextSpan(
                              text: ' $unit',
                              style: const TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w500,
                                color: LuxeColors.muted,
                              ),
                            ),
                        ],
                      ),
                      key: ValueKey(value),
                      maxLines: 1,
                      textScaler: TextScaler.noScaling,
                      style: TextStyle(
                        color: value == null ? LuxeColors.dim : LuxeColors.text,
                        fontSize: 30,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                status,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: LuxeText.caption.copyWith(color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// QA 151: the moment a number locks, a frame closes in on the tile and
  /// the tile gives one small bounce, as if it caught the number. Once.
  Widget _catch(BuildContext context, Color color, Widget child) {
    if (!locked || MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      key: const ValueKey('scan-catch'),
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 460),
      curve: Curves.easeOutCubic,
      child: child,
      builder: (context, t, child) => Transform.scale(
        scale: 1 + 0.05 * math.sin(math.pi * t),
        child: CustomPaint(
          foregroundPainter: _CatchPainter(t, color),
          child: child,
        ),
      ),
    );
  }
}

class _CatchPainter extends CustomPainter {
  const _CatchPainter(this.t, this.color);
  final double t;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (t >= 1) return;
    final gap = 14 * (1 - t);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        (Offset.zero & size).inflate(gap),
        Radius.circular(18 + gap),
      ),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..color = color.withValues(alpha: 0.85 * (1 - t)),
    );
  }

  @override
  bool shouldRepaint(_CatchPainter old) => old.t != t || old.color != color;
}

/// The viewfinder (QA 149). With a template the window is the cluster's own
/// glass, a soft-edged cut-out with a glow along it instead of a hard
/// polygon; a light reads down the glass while the scanner works (a real
/// activity: it stops when nothing is scanned or motion is reduced); the
/// zones of the battery %, ODO and temperature turn emerald once their
/// number is locked. Without a template, a rounded window with soft corners.
class DashboardScanGuide extends StatefulWidget {
  const DashboardScanGuide({
    super.key,
    required this.ready,
    this.template,
    this.scanning = false,
    this.socLocked = false,
    this.odoLocked = false,
    this.hint,
  });

  final bool ready;
  final DashboardTemplate? template;

  /// What to do next, under the window (QA 156); null = the default.
  final String? hint;

  /// Frames are being read: the reading light runs.
  final bool scanning;
  final bool socLocked;
  final bool odoLocked;

  /// The window the owner aims at (also the part of the frame read).
  static Rect windowFor(Size size, [DashboardTemplate? template]) {
    final width = (size.width - 48).clamp(0.0, 420.0).toDouble();
    final aspect = template?.aspect ?? 1 / 0.78;
    var w = width;
    var h = w / aspect;
    final maxH = math.max(0.0, size.height - 72);
    if (h > maxH) {
      h = maxH;
      w = h * aspect;
    }
    return Rect.fromCenter(
      center: size.center(Offset.zero),
      width: w,
      height: h,
    );
  }

  @override
  State<DashboardScanGuide> createState() => _DashboardScanGuideState();
}

class _DashboardScanGuideState extends State<DashboardScanGuide>
    with SingleTickerProviderStateMixin {
  late final AnimationController _light = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2600),
  );

  void _sync() {
    final run =
        widget.scanning &&
        widget.ready &&
        !MediaQuery.disableAnimationsOf(context);
    if (run && !_light.isAnimating) {
      _light.repeat();
    } else if (!run && _light.isAnimating) {
      _light.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(DashboardScanGuide oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _light.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _light,
    builder: (context, _) => CustomPaint(
      painter: _GuidePainter(
        ready: widget.ready,
        template: widget.template,
        light: _light.isAnimating ? _light.value : null,
        socLocked: widget.socLocked,
        odoLocked: widget.odoLocked,
        accent: context.planAccent,
        hint: widget.hint,
      ),
      child: const SizedBox.expand(),
    ),
  );
}

class _GuidePainter extends CustomPainter {
  _GuidePainter({
    required this.ready,
    required this.accent,
    this.template,
    this.light,
    this.socLocked = false,
    this.odoLocked = false,
    this.hint,
  });

  final bool ready;
  final DashboardTemplate? template;
  final String? hint;

  /// 0..1 of the reading light's pass, null when it is not running.
  final double? light;
  final bool socLocked;
  final bool odoLocked;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = DashboardScanGuide.windowFor(size, template);
    if (rect.width <= 0 || rect.height <= 0) return;
    final t = template;
    final glass =
        t?.glassPath(rect) ??
        (Path()
          ..addRRect(RRect.fromRectAndRadius(rect, const Radius.circular(28))));

    if (ready) {
      // Dim the room around the glass, then soften the cut so the edge
      // fades into the camera picture instead of a hard line.
      canvas.drawPath(
        Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(Offset.zero & size)
          ..addPath(glass, Offset.zero),
        Paint()..color = Colors.black.withValues(alpha: 0.55),
      );
      canvas.save();
      canvas.clipPath(glass);
      canvas.drawPath(
        glass,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 22
          ..color = Colors.black.withValues(alpha: 0.30)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12),
      );
      canvas.restore();
    }

    // A soft glow along the glass, then its fine edge.
    canvas.drawPath(
      glass,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 9
        ..color = accent.withValues(alpha: 0.22)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
    );
    canvas.drawPath(
      glass,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeJoin = StrokeJoin.round
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            LuxeColors.platinumHi.withValues(alpha: 0.95),
            accent.withValues(alpha: 0.9),
            LuxeColors.platinumHi.withValues(alpha: 0.75),
          ],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(rect),
    );

    final l = light;
    if (l != null) {
      // A highlight runs once round the glass per pass.
      final metric = glass.computeMetrics().first;
      final len = metric.length;
      final head = len * l;
      final tail = len * 0.14;
      final from = head - tail;
      final comet = from >= 0
          ? metric.extractPath(from, head)
          : (metric.extractPath(len + from, len)
              ..addPath(metric.extractPath(0, head), Offset.zero));
      canvas.drawPath(
        comet,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 6
          ..strokeCap = StrokeCap.round
          ..color = accent.withValues(alpha: 0.45)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
      canvas.drawPath(
        comet,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..strokeCap = StrokeCap.round
          ..color = Colors.white.withValues(alpha: 0.9),
      );
      // And a reading light goes down the glass and back.
      final down = l < 0.5 ? l * 2 : 2 - l * 2;
      final y =
          rect.top +
          rect.height * (0.08 + 0.84 * Curves.easeInOut.transform(down));
      canvas.save();
      canvas.clipPath(glass);
      canvas.drawRect(
        Rect.fromLTRB(rect.left, y - 26, rect.right, y + 26),
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              accent.withValues(alpha: 0),
              accent.withValues(alpha: 0.16),
              accent.withValues(alpha: 0),
            ],
            stops: const [0.0, 0.5, 1.0],
          ).createShader(Rect.fromLTRB(rect.left, y - 26, rect.right, y + 26)),
      );
      canvas.drawLine(
        Offset(rect.left, y),
        Offset(rect.right, y),
        Paint()
          ..strokeWidth = 1.2
          ..shader = LinearGradient(
            colors: [
              Colors.white.withValues(alpha: 0),
              Colors.white.withValues(alpha: 0.55),
              Colors.white.withValues(alpha: 0),
            ],
            stops: const [0.0, 0.5, 1.0],
          ).createShader(Rect.fromLTWH(rect.left, y - 1, rect.width, 2)),
      );
      canvas.restore();
    }

    final hint = TextPainter(
      text: TextSpan(
        // QA 156: the reader finds the glass itself; the owner only has
        // to get the whole cluster inside the window.
        text:
            this.hint ??
            (t == null
                ? 'Đưa số % pin và ODO vào khung'
                : 'Đưa cả màn hình xe vào trong khung · ${t.label}'),
        style: const TextStyle(color: LuxeColors.platinumHi, fontSize: 14),
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 2,
    )..layout(maxWidth: rect.width - 24);
    final below = rect.bottom + 14;
    final y = below + hint.height <= size.height
        ? below
        : rect.bottom - hint.height - 12;
    hint.paint(canvas, Offset(size.width / 2 - hint.width / 2, y));
  }

  @override
  bool shouldRepaint(_GuidePainter old) =>
      old.ready != ready ||
      old.template != template ||
      old.light != light ||
      old.socLocked != socLocked ||
      old.odoLocked != odoLocked ||
      old.hint != hint ||
      old.accent != accent;
}

/// Outlines where the % and ODO were found (image → preview coordinates).
class _FoundPainter extends CustomPainter {
  _FoundPainter({
    required this.imageSize,
    required this.socBox,
    required this.odoBox,
    required this.socLocked,
    required this.odoLocked,
    this.tempBox,
    this.glassBox,
    this.socText,
    this.odoText,
    this.tempText,
    this.socProgress = 0,
    this.odoProgress = 0,
  });

  final Size? imageSize;

  /// The cluster's glass the reader found; outlined so the owner sees the
  /// scanner has the screen.
  final Rect? glassBox;

  /// The number being read beside each field ("68%", "4 818 km").
  final String? socText, odoText, tempText;

  /// How close each number is to locking (0..1).
  final double socProgress, odoProgress;
  final Rect? socBox;
  final Rect? odoBox;

  /// QA 142: where the battery temperature was read.
  final Rect? tempBox;
  final bool socLocked;
  final bool odoLocked;

  @override
  void paint(Canvas canvas, Size size) {
    final image = imageSize;
    if (image == null || image.width <= 0 || image.height <= 0) return;
    final sx = size.width / image.width;
    final sy = size.height / image.height;
    final glass = glassBox;
    if (glass != null) {
      final rect = Rect.fromLTRB(
        glass.left * sx,
        glass.top * sy,
        glass.right * sx,
        glass.bottom * sy,
      ).inflate(4);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(14)),
        Paint()
          ..color = LuxeColors.platinumHi.withValues(alpha: 0.55)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
    void outline(
      Rect? box,
      bool locked,
      String label, {
      String? value,
      double? progress,
    }) {
      if (box == null) return;
      final rect = Rect.fromLTRB(
        box.left * sx,
        box.top * sy,
        box.right * sx,
        box.bottom * sy,
      ).inflate(6);
      // QA 159: drawn where the number really is, named; platinum while it
      // is being confirmed (champagne is for cautions).
      final color = locked ? LuxeColors.emerald : LuxeColors.platinumHi;
      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(10));
      canvas.drawRRect(rrect, Paint()..color = color.withValues(alpha: 0.14));
      canvas.drawRRect(
        rrect,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      final shown = value == null ? label : '$label  $value';
      final text = TextPainter(
        text: TextSpan(
          text: locked ? '$shown ✓' : shown,
          style: const TextStyle(
            color: LuxeColors.background,
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.6,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final pill = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          rect.left,
          rect.top - text.height - 6,
          text.width + 12,
          text.height + 4,
        ),
        const Radius.circular(99),
      );
      canvas.drawRRect(pill, Paint()..color = color.withValues(alpha: 0.92));
      text.paint(canvas, Offset(pill.left + 6, pill.top + 2));
      // Votes so far: a thin bar under the box fills as frames agree.
      if (progress != null && !locked && progress > 0) {
        final track = Rect.fromLTWH(
          rect.left + 8,
          rect.bottom + 4,
          rect.width - 16,
          3,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(track, const Radius.circular(2)),
          Paint()..color = LuxeColors.hairline,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              track.left,
              track.top,
              track.width * progress.clamp(0.0, 1.0),
              3,
            ),
            const Radius.circular(2),
          ),
          Paint()..color = LuxeColors.platinumHi,
        );
      }
    }

    outline(socBox, socLocked, '% PIN', value: socText, progress: socProgress);
    outline(odoBox, odoLocked, 'ODO', value: odoText, progress: odoProgress);
    outline(tempBox, false, '°C PIN', value: tempText);
  }

  @override
  bool shouldRepaint(_FoundPainter old) =>
      old.glassBox != glassBox ||
      old.socText != socText ||
      old.odoText != odoText ||
      old.tempText != tempText ||
      old.socProgress != socProgress ||
      old.odoProgress != odoProgress ||
      old.socBox != socBox ||
      old.odoBox != odoBox ||
      old.tempBox != tempBox ||
      old.socLocked != socLocked ||
      old.odoLocked != odoLocked ||
      old.imageSize != imageSize;
}

/// Profile/debug builds only: what the scanner saw, written to the app's
/// own files folder (`Android/data/<app>/files/ocr`) and pulled with adb
/// while tuning (QA 131). Release builds write nothing.
class _ScanLog {
  IOSink? _sink;
  String? _dir;
  int _samples = 0;
  final _onceKeys = <String>{};

  bool get _enabled => !kReleaseMode && Platform.isAndroid;

  Future<void> open() async {
    if (!_enabled) return;
    try {
      final base = await getExternalStorageDirectory();
      if (base == null) return;
      final dir = Directory('${base.path}/ocr');
      await dir.create(recursive: true);
      _dir = dir.path;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      _sink = File('${dir.path}/scan-$stamp.txt').openWrite();
    } on Object {
      _sink = null;
    }
  }

  void line(String text) {
    try {
      _sink?.writeln('${DateTime.now().toIso8601String()} $text');
    } on Object {
      // Diagnostics never break the scan.
    }
  }

  void once(String key, String text) {
    if (_onceKeys.add(key)) line(text);
  }

  /// Every 15th frame (at most 5): the luminance plane as a PGM image.
  void sample(CameraImage image, int frame) {
    final dir = _dir;
    if (dir == null || _samples >= 5 || frame % 15 != 0) return;
    _samples++;
    final plane = image.planes.first;
    final w = image.width, h = image.height;
    if (plane.bytes.length < w * h) return;
    final header = 'P5\n$w $h\n255\n'.codeUnits;
    final stamp = DateTime.now().millisecondsSinceEpoch;
    File(
      '$dir/frame-$stamp.pgm',
    ).writeAsBytes([...header, ...plane.bytes.sublist(0, w * h)]).ignore();
    // The same frame in colour (NV21 chroma), for the colour bench of the
    // dashboard model (28/11/2026). Converted off the camera thread.
    if (Platform.isAndroid && plane.bytes.length >= w * h * 3 ~/ 2) {
      final bytes = Uint8List.fromList(plane.bytes);
      final stride = plane.bytesPerRow;
      Isolate.run(
        () {
          final rgb = RgbImage.crop(
            bytes,
            width: w,
            height: h,
            bytesPerRow: stride,
            rotation: 0,
            bgra: false,
            roi: (left: 0, top: 0, right: 1, bottom: 1),
            maxSide: math.max(w, h),
          );
          return <int>[...'P6 $w $h 255 '.codeUnits, ...rgb.pixels];
        },
      ).then((ppm) => File('$dir/frame-$stamp.ppm').writeAsBytes(ppm)).ignore();
    }
  }

  /// Keeps a copy of a still capture before it is read and deleted.
  Future<void> keep(String path) async {
    final dir = _dir;
    if (dir == null) return;
    try {
      await File(
        path,
      ).copy('$dir/still-${DateTime.now().millisecondsSinceEpoch}.jpg');
    } on Object {
      // Diagnostics only.
    }
  }

  Future<void> close() async {
    try {
      await _sink?.flush();
      await _sink?.close();
    } on Object {
      // Diagnostics only.
    }
    _sink = null;
  }
}

/// One camera frame handed to the seven-segment reader in an isolate.
/// What one frame read, boxes in upright full-frame coordinates.
typedef _FrameRead = ({
  DashboardLayoutReading reading,
  bool hasDigits,
  double? glassShare,
  String? source,
  Rect? glassBox,
  ScanLight? light,
  bool? sawGlass,
});

class _FrameJob {
  const _FrameJob({
    required this.bytes,
    required this.width,
    required this.height,
    required this.bytesPerRow,
    required this.rotation,
    required this.bgra,
    this.roi,
    this.window,
    this.templateId,
    this.yoloAddress,
    this.yoloSize,
    this.yoloColor = false,
    this.track,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final int bytesPerRow;
  final int rotation;
  final bool bgra;

  /// The guide window (fractions of the upright frame); null = all of it.
  final Rect? roi;

  /// QA 142: the template's glass as fractions of the crop, and which
  /// template (by id: plain data crosses into the isolate).
  final Rect? window;
  final String? templateId;

  /// The detector loaded on the scanner (its interpreter, by address, so
  /// the frame isolate can run it), or null.
  final int? yoloAddress;
  final int? yoloSize;

  /// The model reads colour: cut the same window in RGB as well.
  final bool yoloColor;

  /// The glass of the last frames (fractions of the upright frame): read
  /// a tight cut of it first, one pass.
  final Rect? track;

  /// The guide window for a training sample: grey, and colour when the
  /// frame carried it (iOS, or Android with the NV21 chroma rows).
  ({GrayImage gray, RgbImage? color}) _sampleImages() {
    final gray = _crop().image;
    final hasColor = bgra || bytes.length >= bytesPerRow * height * 3 ~/ 2;
    return (gray: gray, color: hasColor ? _colorCrop() : null);
  }

  RgbImage _colorCrop() {
    final r = roi ?? const Rect.fromLTRB(0, 0, 1, 1);
    return RgbImage.crop(
      bytes,
      width: width,
      height: height,
      bytesPerRow: bytesPerRow,
      rotation: rotation,
      bgra: bgra,
      roi: (left: r.left, top: r.top, right: r.right, bottom: r.bottom),
      maxSide: roi == null ? 960 : SevenSegmentReader.frameSide,
    );
  }

  /// The detector on a tight cut of [track], scaled so the glass fills
  /// the model's input; null when it lost the glass or read no number
  /// (the frame is then read the full way).
  _FrameRead? _readTracked(
    int address,
    int size,
    Rect track,
    double? lastOdoKm,
  ) {
    try {
      final tight = GrayImage.crop(
        bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
        rotation: rotation,
        bgra: bgra,
        roi: track,
        maxSide: size,
        upscale: true,
      );
      final color = yoloColor
          ? RgbImage.crop(
              bytes,
              width: width,
              height: height,
              bytesPerRow: bytesPerRow,
              rotation: rotation,
              bgra: bgra,
              roi: (
                left: track.left,
                top: track.top,
                right: track.right,
                bottom: track.bottom,
              ),
              maxSide: size,
              upscale: true,
            )
          : null;
      final y = YoloDashboardReader.readOnce(
        address,
        size,
        tight.image,
        lastOdoKm: lastOdoKm,
        color: color,
      );
      final g = y.glass;
      if (g == null || !y.hasNumber) return null;
      Rect? box(DetBox? b) => b == null
          ? null
          : tight.toFrame(Rect.fromLTRB(b.x0, b.y0, b.x1, b.y1));
      final glass = box(g)!;
      // The guide window's width in frame pixels, for the zoom logic.
      final quarter = rotation == 90 || rotation == 270;
      final upW = (quarter ? height : width).toDouble();
      final r = roi ?? const Rect.fromLTRB(0, 0, 1, 1);
      final w = window;
      final windowPx = (w == null ? 1.0 : w.width) * r.width * upW;
      return (
        reading: DashboardLayoutReading(
          soc: y.soc,
          odoKm: y.odoKm?.toDouble(),
          socBox: box(y.socBox),
          odoBox: box(y.odoBox),
          socConfident: y.soc != null,
          odoConfident: y.odoKm != null,
          tempC: y.tempC,
          tempBox: box(y.tempBox),
          tempConfident: y.tempC != null,
          socConf: y.socConf,
          odoConf: y.odoConf,
          tempConf: y.tempConf,
        ),
        hasDigits: true,
        glassShare: windowPx <= 0 ? null : glass.width / windowPx,
        source: 'yolo-track',
        glassBox: glass,
        light: ScanLight.of(tight.image, Rect.fromLTRB(g.x0, g.y0, g.x1, g.y1)),
        sawGlass: true,
      );
    } on Object {
      return null;
    }
  }

  GrayCrop _crop({int maxSide = SevenSegmentReader.frameSide}) =>
      GrayImage.crop(
        bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
        rotation: rotation,
        bgra: bgra,
        roi: roi ?? const Rect.fromLTRB(0, 0, 1, 1),
        maxSide: roi == null ? 960 : maxSide,
      );

  /// The frame's reading, boxes in upright full-frame coordinates (QA 135:
  /// the guide window at full resolution, several thresholds, consensus).
  /// QA 159: the glass is cut again from the camera frame when it is small
  /// in the guide window; [glassShare] is its width over the window's.
  static Future<_FrameRead> read(_FrameJob job, double? lastOdoKm) async {
    try {
      return await Isolate.run(() {
        final address = job.yoloAddress, size = job.yoloSize;
        final tracked = job.track;
        if (address != null && size != null && tracked != null) {
          final hit = job._readTracked(address, size, tracked, lastOdoKm);
          if (hit != null) return hit;
        }
        final crop = job._crop();
        Rect? yoloGlass;
        bool? sawGlass;
        if (address != null && size != null) {
          // The owner's detector first; the 7-segment reader when it read
          // no number in this frame.
          YoloReading? y;
          try {
            y = YoloDashboardReader.readInIsolate(
              address,
              size,
              crop.image,
              lastOdoKm: lastOdoKm,
              color: job.yoloColor ? job._colorCrop() : null,
            );
          } on Object {
            // A detector error must not cost the frame: 7 segments read it.
            y = null;
          }
          yoloGlass = y?.glass == null
              ? null
              : Rect.fromLTRB(
                  y!.glass!.x0,
                  y.glass!.y0,
                  y.glass!.x1,
                  y.glass!.y1,
                );
          sawGlass = yoloGlass != null;
          if (y != null && y.hasNumber) {
            final g = y.glass;
            final win = job.window;
            Rect? box(DetBox? b) => b == null
                ? null
                : crop.toFrame(Rect.fromLTRB(b.x0, b.y0, b.x1, b.y1));
            return (
              reading: DashboardLayoutReading(
                soc: y.soc,
                odoKm: y.odoKm?.toDouble(),
                socBox: box(y.socBox),
                odoBox: box(y.odoBox),
                socConfident: y.soc != null,
                odoConfident: y.odoKm != null,
                tempC: y.tempC,
                tempBox: box(y.tempBox),
                tempConfident: y.tempC != null,
                socConf: y.socConf,
                odoConf: y.odoConf,
                tempConf: y.tempConf,
              ),
              hasDigits: true,
              glassShare: g == null || win == null || win.width <= 0
                  ? null
                  : g.w / (win.width * crop.image.width),
              source: 'yolo',
              glassBox: box(g),
              light: ScanLight.of(crop.image, yoloGlass),
              sawGlass: true,
            );
          }
        }
        final template = DashboardTemplate.byId(job.templateId);
        final w = job.window;
        final window = w == null
            ? null
            : Rect.fromLTRB(
                w.left * crop.image.width,
                w.top * crop.image.height,
                w.right * crop.image.width,
                w.bottom * crop.image.height,
              );
        final quarter = job.rotation == 90 || job.rotation == 270;
        final upW = (quarter ? job.height : job.width).toDouble();
        final upH = (quarter ? job.width : job.height).toDouble();
        Recut? recut(Rect box, int side) {
          final frame = crop.toFrame(box);
          final again = GrayImage.crop(
            job.bytes,
            width: job.width,
            height: job.height,
            bytesPerRow: job.bytesPerRow,
            rotation: job.rotation,
            bgra: job.bgra,
            roi: Rect.fromLTRB(
              frame.left / upW,
              frame.top / upH,
              frame.right / upW,
              frame.bottom / upH,
            ),
            maxSide: side,
            upscale: true,
          );
          return (
            image: again.image,
            origin: Offset(
              (again.left - crop.left) * crop.scale,
              (again.top - crop.top) * crop.scale,
            ),
            scale: again.scale / crop.scale,
          );
        }

        final scan = SevenSegmentReader.scanFrame(
          crop.image,
          template: template,
          window: window,
          lastOdoKm: lastOdoKm,
          recut: recut,
        );
        final r = scan.reading;
        final glass = scan.glass;
        final lit = yoloGlass ?? glass;
        return (
          reading: DashboardLayoutReading(
            soc: r.soc,
            odoKm: r.odoKm,
            socBox: r.socBox == null ? null : crop.toFrame(r.socBox!),
            odoBox: r.odoBox == null ? null : crop.toFrame(r.odoBox!),
            socConfident: r.socConfident,
            odoConfident: r.odoConfident,
            socCandidates: r.socCandidates,
            odoCandidates: r.odoCandidates,
            tempC: r.tempC,
            tempBox: r.tempBox == null ? null : crop.toFrame(r.tempBox!),
            tempConfident: r.tempConfident,
          ),
          hasDigits: scan.hasDigits,
          glassShare: glass == null || window == null || window.width <= 0
              ? null
              : glass.width / window.width,
          source: null,
          glassBox: lit == null ? null : crop.toFrame(lit),
          light: ScanLight.of(crop.image, lit),
          sawGlass: sawGlass,
        );
      });
    } on Object {
      return (
        reading: const DashboardLayoutReading(),
        hasDigits: false,
        glassShare: null,
        source: null,
        glassBox: null,
        light: null,
        sawGlass: null,
      );
    }
  }

  /// The guide window as a small grayscale PNG for the image model.
  static Uint8List png(_FrameJob job) =>
      DashboardAiReader.pngFor(job._crop(maxSide: 768).image);
}

/// Battery temperature read on the cluster with its warning (QA 142, the
/// owner's thresholds): from 45 °C "pin nóng", from 55 °C "nguy hiểm".
/// A warning only: charging stays the owner's decision.
class BatteryTempLine extends StatelessWidget {
  const BatteryTempLine({
    super.key,
    required this.tempC,
    this.confirmed = true,
  });

  final int tempC;
  final bool confirmed;

  static const warnAt = 45;
  static const dangerAt = 55;

  static String? warningFor(int tempC) => tempC >= dangerAt
      ? 'Pin quá nóng: không nên sạc. Để xe nguội ở nơi thoáng và đưa xe '
            'đi kiểm tra nếu vẫn nóng.'
      : tempC >= warnAt
      ? 'Pin đang nóng: để nguội khoảng 30 phút trước khi sạc.'
      : null;

  @override
  Widget build(BuildContext context) {
    final warning = warningFor(tempC);
    final color = tempC >= dangerAt
        ? LuxeColors.danger
        : tempC >= warnAt
        ? LuxeColors.champagne
        : LuxeColors.platinumMid;
    return LuxeNotice(
      icon: tempC >= warnAt
          ? Icons.local_fire_department_rounded
          : Icons.thermostat_rounded,
      color: color,
      message:
          'Nhiệt độ pin $tempC °C${confirmed ? '' : ' (đang xác nhận)'}'
          '${warning == null ? '' : '. $warning'}',
    );
  }
}
