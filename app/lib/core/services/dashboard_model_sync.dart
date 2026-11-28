import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../constants/app_constants.dart';

/// The dashboard detector the server has active (the owner's YOLO26-s).
@immutable
class DashboardModelInfo {
  const DashboardModelInfo({
    required this.version,
    required this.sha256,
    required this.bytes,
    required this.path,
    this.imgsz = 640,
    this.classes = const [],
    this.input = 'gray',
  });

  factory DashboardModelInfo.fromMap(Map<String, dynamic> map) =>
      DashboardModelInfo(
        version: map['version']?.toString() ?? '',
        sha256: map['sha256']?.toString() ?? '',
        bytes: (map['bytes'] as num?)?.toInt() ?? 0,
        path: map['path']?.toString() ?? '',
        imgsz: (map['imgsz'] as num?)?.toInt() ?? 640,
        classes: [for (final c in (map['classes'] as List? ?? const [])) '$c'],
        input: map['input']?.toString() == 'rgb' ? 'rgb' : 'gray',
      );

  final String version;
  final String sha256;
  final int bytes;
  final String path;
  final int imgsz;
  final List<String> classes;

  /// What the model was benched on: 'gray' (default) or 'rgb' frames.
  final String input;

  Map<String, dynamic> toMap() => {
    'version': version,
    'sha256': sha256,
    'bytes': bytes,
    'path': path,
    'imgsz': imgsz,
    'classes': classes,
    'input': input,
  };
}

/// A model on the phone, checked against its checksum when it was saved.
@immutable
class LocalDashboardModel {
  const LocalDashboardModel(this.info, this.file);
  final DashboardModelInfo info;
  final File file;
}

/// Keeps the active dashboard detector on the phone.
///
/// The owner uploads and activates a version on the web; phones check at
/// most once a day (or when the scanner opens without a model), download it
/// on Wi-Fi (on mobile data only while the scanner is open), check its
/// SHA-256 and keep it with the previous one. Without a model the scanner
/// reads with the 7-segment reader as before. Nothing here is required for
/// a scan to work.
class DashboardModelSync {
  DashboardModelSync({
    http.Client? client,
    Future<String?> Function()? token,
    Future<Directory> Function()? directory,
    Future<bool> Function()? onWifi,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _token = token ?? _firebaseToken,
       _directory = directory ?? getApplicationSupportDirectory,
       _onWifi = onWifi ?? _wifi,
       _now = now ?? DateTime.now;

  static final DashboardModelSync instance = DashboardModelSync();

  final http.Client _client;
  final Future<String?> Function() _token;
  final Future<Directory> Function() _directory;
  final Future<bool> Function() _onWifi;
  final DateTime Function() _now;

  static const checkEvery = Duration(hours: 24);
  static const _folder = 'scan_models';
  Future<LocalDashboardModel?>? _running;

  static Future<String?> _firebaseToken() async => Firebase.apps.isEmpty
      ? null
      : FirebaseAuth.instance.currentUser?.getIdToken();

  static Future<bool> _wifi() async {
    try {
      final result = await Connectivity().checkConnectivity();
      return result == ConnectivityResult.wifi ||
          result == ConnectivityResult.ethernet;
    } on Object {
      return false;
    }
  }

  Future<Directory> _root() async {
    final dir = Directory('${(await _directory()).path}/$_folder');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  Future<Map<String, dynamic>> _state() async {
    try {
      final file = File('${(await _root()).path}/state.json');
      if (!file.existsSync()) return {};
      return Map<String, dynamic>.from(
        jsonDecode(await file.readAsString()) as Map,
      );
    } on Object {
      return {};
    }
  }

  Future<void> _saveState(Map<String, dynamic> state) async {
    final file = File('${(await _root()).path}/state.json');
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(state), flush: true);
    await tmp.rename(file.path);
  }

  /// The model on the phone, or null (then the 7-segment reader reads).
  Future<LocalDashboardModel?> current() async {
    final state = await _state();
    final raw = state['current'];
    if (raw is! Map) return null;
    final info = DashboardModelInfo.fromMap(Map<String, dynamic>.from(raw));
    final file = File('${(await _root()).path}/${info.version}/model.tflite');
    if (!file.existsSync() || file.lengthSync() != info.bytes) return null;
    return LocalDashboardModel(info, file);
  }

  /// Checks the server and downloads a new version when it may.
  /// [userWaiting]: the scanner is open (mobile data allowed, no daily wait).
  Future<LocalDashboardModel?> ensure({bool userWaiting = false}) {
    final running = _running;
    if (running != null) return running;
    final next = _ensure(userWaiting).whenComplete(() => _running = null);
    _running = next;
    return next;
  }

  Future<LocalDashboardModel?> _ensure(bool userWaiting) async {
    final have = await current();
    final state = await _state();
    final last = DateTime.tryParse('${state['checkedAt'] ?? ''}');
    if (!userWaiting &&
        have != null &&
        last != null &&
        _now().difference(last) < checkEvery) {
      return have;
    }
    if (!userWaiting && have != null && !await _onWifi()) return have;
    final DashboardModelInfo? info;
    try {
      info = await _active();
    } on Object {
      return have;
    }
    state['checkedAt'] = _now().toUtc().toIso8601String();
    if (info == null) {
      await _saveState(state);
      return have;
    }
    if (have != null && have.info.version == info.version) {
      await _saveState(state);
      return have;
    }
    if (!userWaiting && !await _onWifi()) return have;
    final saved = await _download(info);
    if (saved == null) return have;
    final latest = await _state();
    latest['checkedAt'] = state['checkedAt'];
    if (latest['current'] is Map) latest['previous'] = latest['current'];
    latest['current'] = info.toMap();
    await _saveState(latest);
    await _prune({
      info.version,
      if (latest['previous'] is Map)
        '${(latest['previous'] as Map)['version']}',
    });
    return LocalDashboardModel(info, saved);
  }

  Future<Map<String, String>?> _headers() async {
    final String? token;
    try {
      token = await _token().timeout(const Duration(seconds: 12));
    } on Object {
      return null;
    }
    return token == null ? null : {'Authorization': 'Bearer $token'};
  }

  Future<DashboardModelInfo?> _active() async {
    final uri = AppConstants.tryBuildApiUri('/api/scan/model');
    final headers = await _headers();
    if (uri == null || headers == null) throw StateError('unconfigured');
    final response = await _client
        .get(uri, headers: {...headers, 'Accept': 'application/json'})
        .timeout(const Duration(seconds: 20));
    if (response.statusCode == 204) return null;
    if (response.statusCode != 200) throw StateError('http');
    final body = jsonDecode(response.body) as Map;
    final info = DashboardModelInfo.fromMap(
      Map<String, dynamic>.from(body['data'] as Map),
    );
    if (info.version.isEmpty || info.sha256.length != 64 || info.bytes <= 0) {
      throw StateError('bad');
    }
    return info;
  }

  Future<File?> _download(DashboardModelInfo info) async {
    final uri = AppConstants.tryBuildApiUri(info.path);
    final headers = await _headers();
    if (uri == null || headers == null) return null;
    final dir = Directory('${(await _root()).path}/${info.version}');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final target = File('${dir.path}/model.tflite');
    final tmp = File('${target.path}.part');
    IOSink? sink;
    try {
      final request = http.Request('GET', uri)..headers.addAll(headers);
      final response = await _client
          .send(request)
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) return null;
      sink = tmp.openWrite();
      final digest = AccumulatorSink<Digest>();
      final hasher = sha256.startChunkedConversion(digest);
      var count = 0;
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 30),
      )) {
        count += chunk.length;
        if (count > info.bytes) return null;
        hasher.add(chunk);
        sink.add(chunk);
      }
      hasher.close();
      await sink.close();
      sink = null;
      if (count != info.bytes ||
          digest.events.single.toString() != info.sha256) {
        return null;
      }
      if (target.existsSync()) target.deleteSync();
      await tmp.rename(target.path);
      return target;
    } on Object {
      return null;
    } finally {
      await sink?.close();
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } on Object {
          // Left for the next prune.
        }
      }
    }
  }

  Future<void> _prune(Set<String> keep) async {
    try {
      for (final entry in (await _root()).listSync()) {
        if (entry is Directory &&
            !keep.contains(
              entry.uri.pathSegments.where((s) => s.isNotEmpty).last,
            )) {
          entry.deleteSync(recursive: true);
        }
      }
    } on Object {
      // A busy file is removed next time.
    }
  }
}

/// Collects the single digest of a chunked hash.
class AccumulatorSink<T> implements Sink<T> {
  final events = <T>[];
  @override
  void add(T event) => events.add(event);
  @override
  void close() {}
}
