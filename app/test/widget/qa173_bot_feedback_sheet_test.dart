import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/widgets/app_popup.dart';
import 'package:vinfast_battery/features/ai/assistant_sheet.dart';
import 'package:vinfast_battery/features/ai/models/function_call_action.dart';
import 'package:vinfast_battery/features/ai/services/chat_api_service.dart';
import 'package:vinfast_battery/features/ai/services/suggestion_service.dart';
import 'package:vinfast_battery/features/ai/widgets/bot_feedback_sheet.dart';

/// QA 173 (GĐ2, owner's choice 01/12/2026): 👎 asks whether the question
/// and the answer go along (off by default); the privacy lines are always
/// shown, at 320 dp with text x1 and x2.
const _question = 'Pin còn 37% thì đi Đà Lạt được không?';
const _answer = 'Với 37% pin bạn đi được khoảng 30 km.';

Future<void> _host(
  WidgetTester tester,
  double scale,
  void Function(bool) onResult,
) async {
  await tester.binding.setSurfaceSize(const Size(320, 640));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: LuxeTheme.data(),
      builder: (context, page) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(scale),
          disableAnimations: true,
        ),
        child: page!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () async =>
                  onResult(await showBotDislikeSheet(context)),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
}

class _QuietSuggestions extends SuggestionService {
  @override
  Future<bool> canShowProactiveBubble() async => false;
}

class _RatedChat extends ChatApiService {
  final sent = <Map<String, Object?>>[];

  @override
  ChatStreamResponse streamChat({
    required String message,
    String? sessionId,
    String? userId,
    Map<String, dynamic>? vehicleContext,
    Map<String, dynamic>? behaviorProfile,
    void Function(FunctionCallAction)? onFunctionCall,
    void Function(Map<String, dynamic>)? onToolCall,
    void Function(Map<String, dynamic>)? onToolResult,
    void Function(Map<String, dynamic>)? onRichCard,
    void Function(String)? onTextReplace,
  }) {
    final stream = StreamController<String>();
    scheduleMicrotask(() async {
      stream.add(_answer);
      await stream.close();
    });
    return ChatStreamResponse(
      stream: stream.stream,
      messageIdCompleter: Completer<String>()..complete('msg-local-1'),
      sessionIdCompleter: Completer<String>()..complete(sessionId ?? 's'),
      functionCallCompleter: Completer<FunctionCallAction?>()..complete(null),
    );
  }

  @override
  Future<bool> sendFeedback({
    required String sessionId,
    required String messageId,
    required String rating,
    String? question,
    String? answer,
  }) async {
    sent.add({
      'messageId': messageId,
      'rating': rating,
      'question': question,
      'answer': answer,
    });
    return true;
  }
}

Future<_RatedChat> _askOnce(WidgetTester tester) async {
  tester.view.physicalSize = const Size(412, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final api = _RatedChat();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        chatApiServiceProvider.overrideWithValue(api),
        suggestionServiceProvider.overrideWithValue(_QuietSuggestions()),
      ],
      child: MaterialApp(
        navigatorKey: AppPopup.navigatorKey,
        home: const Scaffold(body: InteractiveAssistantSheet()),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 250));
  await tester.enterText(
    find.byKey(const Key('assistant_input_field')),
    _question,
  );
  await tester.tap(find.byKey(const Key('assistant_send_button')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return api;
}

Future<void> _rate(WidgetTester tester, IconData icon) async {
  final button = find.byIcon(icon).last;
  await tester.ensureVisible(button);
  await tester.pump();
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    AppPopup.resetForTesting();
  });
  tearDown(AppPopup.resetForTesting);

  for (final scale in [1.0, 2.0]) {
    testWidgets('the 👎 sheet at 320 dp x$scale: words off, privacy shown', (
      tester,
    ) async {
      final results = <bool>[];
      await _host(tester, scale, results.add);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final text in [
        BotDislikeSheet.title,
        BotDislikeSheet.sends,
        BotDislikeSheet.shareLabel,
        BotDislikeSheet.keeps,
      ]) {
        await tester.ensureVisible(find.text(text));
        expect(find.text(text), findsOneWidget);
      }
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
      final share = find.byKey(const Key('bot_feedback_share'));
      final send = find.byKey(const Key('bot_feedback_send'));
      expect(tester.getSize(share).height, greaterThanOrEqualTo(48));
      await tester.ensureVisible(send);
      expect(tester.getSize(send).height, greaterThanOrEqualTo(48));
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(results, [false]);

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(share);
      await tester.tap(share);
      await tester.pump();
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
      await tester.ensureVisible(send);
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(results, [false, true]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('closing the sheet keeps the words back', (tester) async {
    final results = <bool>[];
    await _host(tester, 1, results.add);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bot_feedback_share')));
    await tester.pump();
    await tester.tapAt(const Offset(160, 8)); // the dimmed area above
    await tester.pumpAndSettle();
    expect(results, [false]);
  });

  testWidgets('👎 sends the question and answer only when ticked', (
    tester,
  ) async {
    final api = await _askOnce(tester);
    await _rate(tester, Icons.thumb_down_alt_rounded);
    expect(find.text(BotDislikeSheet.keeps), findsOneWidget);
    await tester.tap(find.byKey(const Key('bot_feedback_send')));
    await tester.pumpAndSettle();
    expect(api.sent.single, {
      'messageId': 'msg-local-1',
      'rating': 'dislike',
      'question': null,
      'answer': null,
    });

    // 👍 then 👎 again, this time with the words.
    await _rate(tester, Icons.thumb_up_alt_rounded);
    expect(api.sent.last['rating'], 'like');
    expect(api.sent.last['question'], isNull);
    await _rate(tester, Icons.thumb_down_alt_rounded);
    await tester.tap(find.byKey(const Key('bot_feedback_share')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('bot_feedback_send')));
    await tester.pumpAndSettle();
    expect(api.sent.last, {
      'messageId': 'msg-local-1',
      'rating': 'dislike',
      'question': _question,
      'answer': _answer,
    });
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
