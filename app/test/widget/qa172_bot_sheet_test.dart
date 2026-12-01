import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/widgets/app_popup.dart';
import 'package:vinfast_battery/features/ai/assistant_sheet.dart';
import 'package:vinfast_battery/features/ai/models/function_call_action.dart';
import 'package:vinfast_battery/features/ai/services/chat_api_service.dart';
import 'package:vinfast_battery/features/ai/services/local_chat_engine.dart';
import 'package:vinfast_battery/features/ai/services/suggestion_service.dart';

/// QA 172: "pin đang 40%, sạc đến 80%" asks for two things; the second
/// card shows as the next Pinova Bot message once the first is confirmed.
class _QuietSuggestions extends SuggestionService {
  @override
  Future<bool> canShowProactiveBubble() async => false;
}

class _TwoActionChat extends ChatApiService {
  final confirmed = <String>[];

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
      onFunctionCall?.call(
        const FunctionCallAction(
          callId: 'first-1',
          toolName: 'app_update_battery_level',
          args: {'percent': 40},
          cardData: ActionConfirmationCardData(
            title: 'Cập nhật pin 40%',
            description: 'Pin của xe đang chọn thành 40%.',
          ),
        ),
      );
      stream.add('Mình cập nhật pin rồi đặt mục tiêu sạc.');
      await stream.close();
    });
    return ChatStreamResponse(
      stream: stream.stream,
      messageIdCompleter: Completer<String>()..complete('server-message'),
      sessionIdCompleter: Completer<String>()..complete(sessionId ?? 'session'),
      functionCallCompleter: Completer<FunctionCallAction?>()..complete(null),
    );
  }

  @override
  Future<Map<String, dynamic>> confirmAction({
    required String sessionId,
    required String callId,
    required String toolName,
    required Map<String, dynamic> args,
    required bool confirmed,
  }) async {
    this.confirmed.add(callId);
    return {
      'success': true,
      'status': 'verified',
      'message': 'Đã cập nhật.',
      'data': {'success': true, 'message': 'Đã cập nhật.'},
      'next': const LocalChatReply(
        'Còn một việc nữa bạn nhờ. Bạn kiểm tra rồi xác nhận nhé.',
        action: FunctionCallAction(
          callId: 'next-1',
          toolName: 'app_set_target_soc',
          args: {'percent': 80},
          cardData: ActionConfirmationCardData(
            title: 'Đặt mục tiêu 80%',
            description: 'Mục tiêu sạc của xe đang chọn thành 80%.',
          ),
        ),
      ),
    };
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    AppPopup.resetForTesting();
  });
  tearDown(AppPopup.resetForTesting);

  testWidgets('the second card follows the first once it is confirmed', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _TwoActionChat();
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
      'pin đang 40%, sạc đến 80%',
    );
    await tester.tap(find.byKey(const Key('assistant_send_button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Cập nhật pin 40%'), findsOneWidget);
    expect(find.text('Đặt mục tiêu 80%'), findsNothing);

    final confirm = find.byKey(const Key('action_card_confirm_button'));
    await tester.ensureVisible(confirm);
    await tester.pump();
    await tester.tap(confirm);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(api.confirmed, ['first-1']);
    final next = find.text('Đặt mục tiêu 80%');
    await tester.scrollUntilVisible(
      next,
      100,
      scrollable: find.byType(Scrollable).last,
    );
    expect(next, findsOneWidget);
    expect(
      find.text('Còn một việc nữa bạn nhờ. Bạn kiểm tra rồi xác nhận nhé.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
