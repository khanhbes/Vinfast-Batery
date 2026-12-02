import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vinfast_battery/core/constants/app_constants.dart';
import 'package:vinfast_battery/features/ai/bot_release.dart';
import 'package:vinfast_battery/features/ai/models/bot_feedback.dart';
import 'package:vinfast_battery/features/ai/models/function_call_action.dart';
import 'package:vinfast_battery/features/ai/services/assistant_api.dart';
import 'package:vinfast_battery/features/ai/services/chat_api_service.dart';
import 'package:vinfast_battery/features/ai/services/hybrid_assistant_engine.dart';
import 'package:vinfast_battery/features/ai/services/local_chat_engine.dart';

/// QA 173 (GĐ2, owner's choice 01/12/2026): 👍/👎 reach the server with the
/// turn's technical numbers, the words only on a 👎 the owner chose to send
/// them with; what became of a card goes into the next turn's history.
const _question = 'Pin còn 37% thì đi Đà Lạt được không?';
const _answer = 'Với 37% pin bạn đi được khoảng 30 km.';
const _meta = BotTurnMeta(
  source: 'gemini',
  turnId: 'a1b2c3d4e5f60718',
  botVersion: '3.5.0',
  promptVersion: 'pinova-v3',
  tools: ['get_charger_status'],
  actions: ['navigate'],
  timingsMs: {'model1': 1500, 'total': 2100},
);

class _Api extends AssistantApi {
  _Api(this.turns);
  final List<AssistantTurn> turns;
  final histories = <List<Map<String, String>>>[];

  @override
  Future<AssistantTurn> chat({
    required String message,
    required List<Map<String, String>> history,
    required Map<String, dynamic> context,
  }) async {
    histories.add(List.of(history));
    if (turns.isEmpty) throw const AssistantUnavailable('network');
    return turns.removeAt(0);
  }
}

class _Local implements LocalChatEngine {
  _Local({this.confirmResult});
  final Map<String, dynamic>? confirmResult;

  @override
  Future<LocalChatReply> reply(String message) async => const LocalChatReply(
    'local proposal',
    action: FunctionCallAction(
      callId: 'local-1',
      toolName: 'start_timed_charging',
      cardData: ActionConfirmationCardData(title: 'Bật sạc', description: 'x'),
    ),
  );

  @override
  Future<Map<String, dynamic>> confirm(String callId, bool confirmed) async =>
      confirmResult ??
      {
        'success': true,
        'status': 'verified',
        'data': {'success': true, 'message': 'ok'},
      };

  @override
  void cancel() {}
  @override
  void dispose() {}
}

class _Host implements AssistantActionHost {
  _Host({this.fail = false});
  final bool fail;

  @override
  Map<String, dynamic> context() => {'vehicleId': 'v1'};

  @override
  Future<bool> navigate(String screen, {String? sessionId}) async => true;

  @override
  Future<bool> prepare(String name, Map<String, dynamic> args) async => true;

  @override
  Future<AssistantUndo?> apply(String name, Map<String, dynamic> args) async {
    if (fail) throw const AssistantActionError('ODO mới nhỏ hơn số cũ.');
    return null;
  }
}

AssistantTurn _turn(String reply, {List<AssistantAction> actions = const []}) =>
    AssistantTurn(reply: reply, actions: actions, meta: _meta);

HybridAssistantEngine _engine(_Api api, {_Local? local, _Host? host}) =>
    HybridAssistantEngine(
      api: api,
      local: local ?? _Local(),
      host: host ?? _Host(),
      uidResolver: () => 'u1',
    );

class _MetaEngine implements LocalChatEngine {
  @override
  Future<LocalChatReply> reply(String message) async =>
      const LocalChatReply(_answer, meta: _meta);
  @override
  Future<Map<String, dynamic>> confirm(String callId, bool confirmed) async =>
      const {};
  @override
  void cancel() {}
  @override
  void dispose() {}
}

void main() {
  group('payload', () {
    test('👍 carries the numbers and never words', () {
      final body = BotFeedback.payload(
        messageId: 'msg-local-1',
        rating: 'like',
        meta: _meta,
        question: _question,
        answer: _answer,
      )!;
      expect(body, {
        'messageId': 'msg-local-1',
        'rating': 'up',
        'appBotVersion': PinovaBotRelease.current,
        'source': 'gemini',
        'turnId': 'a1b2c3d4e5f60718',
        'botVersion': '3.5.0',
        'promptVersion': 'pinova-v3',
        'tools': ['get_charger_status'],
        'actions': ['navigate'],
        'timingsMs': {'model1': 1500, 'total': 2100},
        'share': false,
      });
    });

    test('👎 carries the words only when given, cut to size', () {
      final plain = BotFeedback.payload(
        messageId: 'm',
        rating: 'dislike',
        meta: _meta,
      )!;
      expect(plain['share'], isFalse);
      expect(plain.containsKey('question'), isFalse);
      expect(plain.containsKey('answer'), isFalse);
      final shared = BotFeedback.payload(
        messageId: 'm',
        rating: 'dislike',
        question: ' $_question ',
        answer: 'Pin còn 37%. ' * 400,
      )!;
      expect(shared['share'], isTrue);
      expect(shared['question'], _question);
      expect((shared['answer'] as String).length, BotFeedback.maxAnswer);
      expect(shared.containsKey('turnId'), isFalse); // no meta: no numbers
      expect(BotFeedback.payload(messageId: 'm', rating: 'meh'), isNull);
    });

    test('a secret or an email in the words keeps both back', () {
      for (final question in [
        'mật khẩu của mình là Minh@123456',
        'email mình là an@pinova.vn',
      ]) {
        final body = BotFeedback.payload(
          messageId: 'm',
          rating: 'dislike',
          question: question,
          answer: _answer,
        )!;
        expect(body['share'], isFalse, reason: question);
        expect(body.containsKey('question'), isFalse);
        expect(body.containsKey('answer'), isFalse);
      }
    });
  });

  group('server turn', () {
    setUp(() => AppConstants.setCustomApiBaseUrl('https://api.example.test'));
    tearDown(() => AppConstants.setCustomApiBaseUrl(''));

    test('the turn id, tools and times come back with the answer', () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'success': true,
            'data': {
              'reply': _answer,
              'actions': [
                {
                  'name': 'navigate',
                  'args': {'screen': 'history'},
                },
              ],
              'source': 'gemini',
              'turnId': 'a1b2c3d4e5f60718',
              'botVersion': '3.5.0',
              'promptVersion': 'pinova-v3',
              'tools': ['get_charger_status'],
              'timingsMs': {'model1': 1500, 'total': 2100},
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final api = AssistantApi(
        client: client,
        tokenResolver: () async => 'token',
        streamReplies: false,
      );
      final turn = await api.chat(
        message: _question,
        history: const [],
        context: const {},
      );
      final meta = turn.meta!;
      expect(meta.turnId, 'a1b2c3d4e5f60718');
      expect(meta.botVersion, '3.5.0');
      expect(meta.promptVersion, 'pinova-v3');
      expect(meta.tools, ['get_charger_status']);
      expect(meta.actions, ['navigate']);
      expect(meta.timingsMs, {'model1': 1500, 'total': 2100});
    });
  });

  group('feedback request', () {
    setUp(() => AppConstants.setCustomApiBaseUrl('https://api.example.test'));
    tearDown(() => AppConstants.setCustomApiBaseUrl(''));

    test('goes to /api/assistant/feedback with the turn numbers', () async {
      final requests = <http.Request>[];
      final service = ChatApiService(
        localOnly: true,
        localEngine: _MetaEngine(),
        uidResolver: () => 'u1',
        tokenResolver: () async => 'token',
        client: MockClient((request) async {
          requests.add(request);
          final body = jsonDecode(request.body) as Map;
          return http.Response(
            jsonEncode({
              'success': true,
              'data': {'status': 'received', 'messageId': body['messageId']},
            }),
            200,
          );
        }),
      );
      addTearDown(service.dispose);
      final response = service.streamChat(message: _question);
      expect(await response.stream.join(), _answer);
      final id = await response.messageIdCompleter.future;

      expect(
        await service.sendFeedback(sessionId: 's', messageId: id, rating: 'like'),
        isTrue,
      );
      expect(
        await service.sendFeedback(
          sessionId: 's',
          messageId: id,
          rating: 'dislike',
          question: _question,
          answer: _answer,
        ),
        isTrue,
      );
      expect(requests, hasLength(2));
      expect(requests.first.url.path, '/api/assistant/feedback');
      expect(requests.first.headers['Authorization'], 'Bearer token');
      final up = jsonDecode(requests.first.body) as Map<String, dynamic>;
      expect(up['rating'], 'up');
      expect(up['turnId'], 'a1b2c3d4e5f60718');
      expect(up['tools'], ['get_charger_status']);
      expect(up['share'], isFalse);
      expect(up.containsKey('question'), isFalse);
      final down = jsonDecode(requests.last.body) as Map<String, dynamic>;
      expect(down['rating'], 'down');
      expect(down['share'], isTrue);
      expect(down['question'], _question);
      expect(down['answer'], _answer);
    });

    test('a reply that does not acknowledge this message is a failure', () async {
      final service = ChatApiService(
        localOnly: true,
        localEngine: _MetaEngine(),
        uidResolver: () => 'u1',
        tokenResolver: () async => 'token',
        client: MockClient(
          (_) async => http.Response(
            '{"success":true,"data":{"status":"received","messageId":"other"}}',
            200,
          ),
        ),
      );
      addTearDown(service.dispose);
      expect(
        await service.sendFeedback(sessionId: 's', messageId: 'm', rating: 'like'),
        isFalse,
      );
    });
  });

  group('card results in the next turn', () {
    test('a confirmed card is in the history sent next', () async {
      final api = _Api([
        _turn(
          'Mình cập nhật pin 40% nhé.',
          actions: const [
            AssistantAction('update_battery_level', {'percent': 40}),
          ],
        ),
        _turn('ok'),
      ]);
      final engine = _engine(api);
      final first = await engine.reply('pin đang 40%');
      expect(first.meta?.turnId, 'a1b2c3d4e5f60718');
      await engine.confirm(first.action!.callId, true);
      await engine.reply('rồi sao');
      expect(api.histories.last.last, {
        'role': 'action',
        'tool': 'update_battery_level',
        'status': 'confirmed',
      });
    });

    test('cancelled, failed and unverified cards say so', () async {
      Future<String?> statusAfter({
        required bool confirmed,
        _Local? local,
        _Host? host,
        AssistantAction action = const AssistantAction(
          'update_odometer',
          {'km': 1200},
        ),
      }) async {
        final api = _Api([
          _turn('Thẻ đây.', actions: [action]),
          _turn('ok'),
        ]);
        final engine = _engine(api, local: local, host: host);
        final card = await engine.reply('cập nhật giúp mình');
        await engine.confirm(card.action!.callId, confirmed);
        await engine.reply('tiếp');
        final last = api.histories.last.last;
        return last['role'] == 'action' ? last['status'] : null;
      }

      expect(await statusAfter(confirmed: false), 'cancelled');
      expect(
        await statusAfter(confirmed: true, host: _Host(fail: true)),
        'failed',
      );
      expect(
        await statusAfter(
          confirmed: true,
          action: const AssistantAction('stop_charging', {}),
          local: _Local(
            confirmResult: {
              'success': false,
              'status': 'unknown',
              'data': {'success': false, 'message': 'x'},
            },
          ),
        ),
        'unknown',
      );
    });

    test('basic mode says where its answer came from', () async {
      // No server turn: the engine answers on the phone.
      final basic = await _engine(_Api([])).reply('xin chào');
      expect(basic.meta?.source, 'basic');
    });
  });
}
