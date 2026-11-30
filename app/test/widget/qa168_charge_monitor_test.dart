import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/services/dev_view.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/features/charge_monitor/charge_monitor_screen.dart';

/// QA 168 (owner's choice): Giám sát sạc in Tiện ích — status, the vehicle's
/// normal, recent events, scores (Pro) and warning settings per vehicle.
Map<String, dynamic> _view({
  bool full = true,
  int evaluated = 12,
  bool global = true,
  Map<String, dynamic>? settings,
}) => {
  'full': full,
  'settings':
      settings ??
      {
        'warnings': true,
        'sensitivity': 'balanced',
        'kinds': {'power': true, 'voltage': true},
        'quietHours': null,
      },
  'status': {
    'evaluated': evaluated,
    'required': 10,
    'learning': evaluated < 10,
    'globalEnabled': global,
    'warningsLive': global && evaluated >= 10,
    'charging': false,
  },
  'reference': {
    'powerW': 447.95,
    'standbyW': 3.8,
    'riseC': 12.0,
    'sessions': 10,
  },
  'events': [
    {
      'kind': 'power_low',
      'level': 'warning',
      'message': 'Công suất sạc 405 W, thấp hơn mức thường của xe (448 W).',
      'shadow': false,
      'action': 'notified',
      'sessionId': 's1',
      'at': '2026-11-18T10:00:00Z',
    },
    {
      'kind': 'voltage',
      'level': 'warning',
      'message': 'Điện áp 196 V, ngoài vùng khuyến nghị 200–250 V.',
      'shadow': true,
      'sessionId': 's2',
      'at': '2026-11-17T10:00:00Z',
    },
  ],
  if (full)
    'scores': {
      'items': [
        {
          'sessionId': 's1',
          'at': '2026-11-18T10:00:00Z',
          'score': 70,
          'label': 'Khá',
        },
        {
          'sessionId': 's3',
          'at': '2026-11-14T10:00:00Z',
          'score': 92,
          'label': 'Tốt',
        },
      ],
      'average': 81,
      'components': {
        'normal': 95,
        'habits': 75,
        'efficiency': 100,
        'monitoring': 90,
      },
    },
};

Future<List<ChargeMonitorSettings>> _pump(
  WidgetTester tester,
  Map<String, dynamic> map, {
  double scale = 1,
}) async {
  final saved = <ChargeMonitorSettings>[];
  await tester.binding.setSurfaceSize(Size(320, scale == 1 ? 3600 : 7600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: LuxeTheme.data(),
        builder: (context, page) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: page!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            child: MonitorBody(
              view: ChargeMonitorView.fromMap(map),
              vehicleId: 'v',
              saver: (s) async => saved.add(s),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 900));
  return saved;
}

void main() {
  tearDown(() => DevView.instance.debugSet(unlocked: false, on: false));

  for (final scale in [1.0, 2.0]) {
    testWidgets('Giám sát sạc at 320 dp ×$scale', (tester) async {
      await _pump(tester, _view(), scale: scale);
      expect(find.text('Trạng thái bảo vệ'), findsOneWidget);
      expect(find.text('Luôn bật'), findsOneWidget);
      expect(find.text('Đang gửi cho bạn'), findsOneWidget);
      expect(find.text('448 W'), findsOneWidget);
      expect(find.textContaining('405 W'), findsOneWidget);
      expect(find.textContaining('196 V'), findsNothing); // shadow
      expect(find.text('81'), findsOneWidget);
      expect(find.text('Cài đặt cảnh báo'), findsOneWidget);
      // The score bars are drawn, not 0 wide (2.2.6+249 on the phone).
      final bar = find.descendant(
        of: find.bySemanticsLabel('Lần sạc 2, điểm 70'),
        matching: find.byType(DecoratedBox),
      );
      expect(tester.getSize(bar.first).width, greaterThan(8));
      expect(tester.getSize(bar.first).height, greaterThan(40));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('learning and the owner switch read clearly', (tester) async {
    await _pump(tester, _view(evaluated: 4));
    expect(find.text('Cần 10 lần sạc qua ổ Shelly · đã có 4'), findsOneWidget);
    // QA 170 R-55: the settings say nothing is sent yet.
    expect(find.textContaining('Cần 10 lần sạc qua ổ Shelly · đã có 4. Báo động'), findsOneWidget);
    await _pump(tester, _view(global: false));
    expect(find.text('Cảnh báo sắp có, đang chạy ngầm'), findsOneWidget);
  });

  testWidgets('settings save per change', (tester) async {
    final saved = await _pump(tester, _view());
    await tester.tap(find.text('Nhạy'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(saved.last.sensitivity, 'high');
    await tester.tap(
      find.bySemanticsLabel('Điện áp ngoài vùng khuyến nghị').last,
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(saved.last.kind('voltage'), isFalse);
    expect(saved.last.toMap()['quietHours'], isNull);
    await tester.tap(find.bySemanticsLabel('Nhận cảnh báo').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(saved.last.warnings, isFalse);
    expect(find.text('Bạn đã tắt cảnh báo'), findsOneWidget);
  });

  testWidgets('free plans see everything but the scores', (tester) async {
    await _pump(tester, _view(full: false));
    expect(find.textContaining('405 W'), findsOneWidget);
    expect(find.text('Cài đặt cảnh báo'), findsOneWidget);
    expect(find.text('81'), findsNothing);
  });

  testWidgets('develop mode lists shadow events', (tester) async {
    DevView.instance.debugSet(unlocked: true, on: true);
    await _pump(tester, _view());
    expect(find.textContaining('196 V'), findsOneWidget);
  });

  test('settings round trip', () {
    final s = ChargeMonitorSettings.fromMap({
      'warnings': false,
      'sensitivity': 'low',
      'kinds': {'unstable': false},
      'quietHours': {'start': '22:00', 'end': '06:00'},
    });
    expect(s.kind('unstable'), isFalse);
    expect(s.kind('power'), isTrue);
    expect(s.toMap()['quietHours'], {'start': '22:00', 'end': '06:00'});
    expect(s.copyWith(clearQuiet: true).hasQuiet, isFalse);
  });
}
