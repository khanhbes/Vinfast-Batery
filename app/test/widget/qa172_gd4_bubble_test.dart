import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/services/assistant_context_coordinator.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/widgets/bot_face.dart';
import 'package:vinfast_battery/core/widgets/floating_battery_bot.dart';
import 'package:vinfast_battery/features/ai/services/app_assistant_host.dart';
import 'package:vinfast_battery/features/ai/services/hybrid_assistant_engine.dart';

/// QA 172 GĐ4: a bubble about a real event (Giám sát sạc, a finished
/// charge, a milestone) opens its screen the way the Bot's `navigate` does.
class _Host implements AssistantActionHost {
  final opened = <(String, String?)>[];

  @override
  Future<bool> navigate(String screen, {String? sessionId}) async {
    opened.add((screen, sessionId));
    return true;
  }

  @override
  Map<String, dynamic> context() => const {};

  @override
  Future<bool> prepare(String name, Map<String, dynamic> args) async => false;

  @override
  Future<AssistantUndo?> apply(String name, Map<String, dynamic> args) async =>
      null;
}

// The longest bubbles EventSuggestions writes: a milestone name of 40
// letters at most, the longest kind of warning.
const _longest =
    'Mốc "Bảo dưỡng định kỳ 10 000 km ở đại lý" sắp đến hạn (hẹn ngày '
    '05/12). Bạn muốn mở Bảo dưỡng không?';
const _warning =
    'Giám sát sạc vừa có báo động về xe ngừng nhận điện giữa chừng. '
    'Bạn muốn xem chi tiết không?';
const _short = 'Pin đã đầy. Bạn muốn xem lại phiên sạc này không?';

/// Real text metrics: the test font (Ahem) draws every letter as wide as
/// it is tall, about twice Roboto (same loader as qa171_batch_a_test).
Future<bool> _loadRoboto(WidgetTester tester) async {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) return false;
  final dir = '$root/bin/cache/artifacts/material_fonts';
  final files = [
    for (final name in ['Regular', 'Medium', 'Bold'])
      File('$dir/Roboto-$name.ttf'),
  ];
  if (!files.every((file) => file.existsSync())) return false;
  await tester.runAsync(() async {
    final loader = FontLoader('Roboto');
    for (final file in files) {
      loader.addFont(
        Future.value(ByteData.sublistView(file.readAsBytesSync())),
      );
    }
    await loader.load();
  });
  return true;
}

Future<(AssistantContextCoordinator, _Host)> _pump(
  WidgetTester tester, {
  required double scale,
}) async {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final coordinator = AssistantContextCoordinator();
  final host = _Host();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        assistantContextCoordinatorProvider.overrideWith((ref) => coordinator),
        assistantActionHostProvider.overrideWithValue(host),
      ],
      child: MaterialApp(
        theme: LuxeTheme.data(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const Scaffold(body: Stack(children: [FloatingBatteryBot()])),
      ),
    ),
  );
  return (coordinator, host);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final scale in [1.0, 2.0]) {
    for (final said in [_longest, _warning]) {
      testWidgets('an event bubble fits 320 dp at text ×$scale: '
          '${said.substring(0, 12)}', (tester) async {
        if (!await _loadRoboto(tester)) {
          markTestSkipped('Roboto is not in the Flutter SDK cache');
          return;
        }
        final (coordinator, _) = await _pump(tester, scale: scale);
        coordinator.showBubble(
          said,
          duration: const Duration(seconds: 10),
          screen: 'maintenance',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        final rect = tester.getRect(find.text(said));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(320));
        // The whole bubble stays on a 640 dp screen, under the status bar.
        expect(rect.top, greaterThanOrEqualTo(24));
        coordinator.dismissBubble();
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('an event bubble at 320 dp, text ×$scale', (tester) async {
      final (coordinator, host) = await _pump(tester, scale: scale);
      coordinator.showBubble(
        _longest,
        mood: BatteryBotMood.worried,
        duration: const Duration(seconds: 10),
        screen: 'charge_monitor',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);

      final text = find.text(_longest);
      expect(text, findsOneWidget);
      final rect = tester.getRect(text);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(320));
      expect(
        tester.getSize(find.byTooltip('Đóng gợi ý Pinova Bot')).height,
        greaterThanOrEqualTo(48),
      );
      final tapArea = find
          .ancestor(of: text, matching: find.byType(GestureDetector))
          .first;
      expect(tester.getSize(tapArea).height, greaterThanOrEqualTo(48));

      await tester.tap(text);
      await tester.pump();
      expect(host.opened, [('charge_monitor', null)]);
      expect(coordinator.isBubbleVisible, isFalse);
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets(
    'a one-line bubble is still a 48 dp target and opens the charge',
    (tester) async {
      final (coordinator, host) = await _pump(tester, scale: 1.0);
      coordinator.showBubble(
        _short,
        mood: BatteryBotMood.celebrating,
        duration: const Duration(seconds: 10),
        screen: 'session_detail',
        sessionId: 's2',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final tapArea = find
          .ancestor(
            of: find.text(_short),
            matching: find.byType(GestureDetector),
          )
          .first;
      expect(tester.getSize(tapArea).height, greaterThanOrEqualTo(48));
      // The edge of the area, not the words, opens it too.
      await tester.tapAt(
        tester.getRect(tapArea).bottomLeft + const Offset(4, -3),
      );
      await tester.pump();
      expect(host.opened, [('session_detail', 's2')]);
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets('a bubble without a screen still opens the chat, not a page', (
    tester,
  ) async {
    final (coordinator, host) = await _pump(tester, scale: 1.0);
    coordinator.showBubble('Xin chào', duration: const Duration(seconds: 10));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(coordinator.bubbleScreen, isNull);
    expect(host.opened, isEmpty);
    coordinator.dismissBubble();
    await tester.pump(const Duration(seconds: 1));
  });
}
