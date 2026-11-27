import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vinfast_battery/core/constants/app_constants.dart';
import 'package:vinfast_battery/core/services/dashboard_model_sync.dart';

/// The phone keeps the owner's active dashboard detector: checked by
/// SHA-256, the previous one kept, nothing used that did not verify.
void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('scan_models_');
    AppConstants.setCustomApiBaseUrl('https://api.test');
  });
  tearDown(() {
    AppConstants.setCustomApiBaseUrl(null);
    dir.deleteSync(recursive: true);
  });

  final v1 = List<int>.generate(4096, (i) => i % 251);
  final v2 = List<int>.generate(5000, (i) => (i * 7) % 253);

  DashboardModelSync sync(
    Map<String, Object?> Function() active,
    Map<String, List<int>> files, {
    bool wifi = true,
    List<String>? calls,
    DateTime? now,
  }) {
    final client = MockClient((request) async {
      calls?.add(request.url.path);
      if (request.url.path == '/api/scan/model') {
        final body = active();
        if (body.isEmpty) return http.Response('', 204);
        return http.Response(jsonEncode({'success': true, 'data': body}), 200);
      }
      final data = files[request.url.path];
      return data == null
          ? http.Response('{}', 404)
          : http.Response.bytes(data, 200);
    });
    return DashboardModelSync(
      client: client,
      token: () async => 'token',
      directory: () async => dir,
      onWifi: () async => wifi,
      now: () => now ?? DateTime.utc(2026, 11, 27, 10),
    );
  }

  Map<String, Object?> info(String version, List<int> bytes, {String? sha}) => {
    'version': version,
    'sha256': sha ?? sha256.convert(bytes).toString(),
    'bytes': bytes.length,
    'path': '/api/scan/model/$version/tflite',
    'imgsz': 640,
  };

  test('no active model: nothing kept, the scanner reads as before', () async {
    final s = sync(() => {}, {});
    expect(await s.ensure(), isNull);
    expect(await s.current(), isNull);
  });

  test('downloads the active model and keeps it with the previous', () async {
    var active = info('v1', v1);
    final s = sync(() => active, {
      '/api/scan/model/v1/tflite': v1,
      '/api/scan/model/v2/tflite': v2,
    });
    expect((await s.ensure())!.info.version, 'v1');
    active = info('v2', v2);
    final got = await s.ensure(userWaiting: true);
    expect(got!.info.version, 'v2');
    expect(got.file.readAsBytesSync(), v2);
    final dirs = Directory('${dir.path}/scan_models')
        .listSync()
        .whereType<Directory>()
        .map((d) => d.uri.pathSegments.where((p) => p.isNotEmpty).last)
        .toSet();
    expect(dirs, {'v1', 'v2'});
  });

  test('a file that does not match its checksum is never used', () async {
    final s = sync(() => info('v1', v1, sha: 'a' * 64), {
      '/api/scan/model/v1/tflite': v1,
    });
    expect(await s.ensure(userWaiting: true), isNull);
    expect(await s.current(), isNull);
  });

  test('on mobile data it waits unless the scanner is open', () async {
    final calls = <String>[];
    final s = sync(() => info('v1', v1), {'/api/scan/model/v1/tflite': v1},
        wifi: false, calls: calls);
    expect(await s.ensure(), isNull);
    expect(calls.where((c) => c.endsWith('/tflite')), isEmpty);
    expect((await s.ensure(userWaiting: true))!.info.version, 'v1');
  });

  test('checks once a day', () async {
    final calls = <String>[];
    final s = sync(() => info('v1', v1), {'/api/scan/model/v1/tflite': v1},
        calls: calls);
    await s.ensure();
    await s.ensure();
    expect(calls.where((c) => c == '/api/scan/model'), hasLength(1));
  });
}
