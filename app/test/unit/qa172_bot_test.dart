import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/utils/emergency_text.dart';
import 'package:vinfast_battery/core/utils/secret_text.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/features/ai/models/function_call_action.dart';
import 'package:vinfast_battery/features/ai/services/app_assistant_host.dart';
import 'package:vinfast_battery/features/ai/services/assistant_api.dart';
import 'package:vinfast_battery/features/ai/services/hybrid_assistant_engine.dart';
import 'package:vinfast_battery/features/ai/services/local_chat_engine.dart';

/// QA 172: Pinova Bot, the confirmed fixes (secret filter, SOS, two actions
/// in one turn, the vehicles the server checks).
Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('../web/tests/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

List<String> _list(Map<String, dynamic> data, String key) =>
    (data[key] as List).cast<String>();

class _Api extends AssistantApi {
  _Api(this.turns);
  final List<AssistantTurn> turns;

  @override
  Future<AssistantTurn> chat({
    required String message,
    required List<Map<String, String>> history,
    required Map<String, dynamic> context,
  }) async => turns.removeAt(0);
}

class _Local implements LocalChatEngine {
  final asked = <String>[];
  final confirmed = <(String, bool)>[];

  @override
  Future<LocalChatReply> reply(String message) async {
    asked.add(message);
    return LocalChatReply(
      'local proposal',
      action: FunctionCallAction(
        callId: 'local-${asked.length}',
        toolName: 'start_timed_charging',
        cardData: const ActionConfirmationCardData(
          title: 'Bật sạc',
          description: 'x',
        ),
      ),
    );
  }

  @override
  Future<Map<String, dynamic>> confirm(String callId, bool confirmed) async {
    this.confirmed.add((callId, confirmed));
    return confirmed
        ? {'success': true, 'status': 'verified'}
        : {'success': false, 'status': 'cancelled'};
  }

  @override
  void cancel() {}
  @override
  void dispose() {}
}

class _Host implements AssistantActionHost {
  final prepared = <String>[];
  final navigated = <String>[];
  final applied = <String>[];

  @override
  Map<String, dynamic> context() => {'vehicleId': 'v1'};

  @override
  Future<bool> navigate(String screen, {String? sessionId}) async {
    navigated.add(screen);
    return true;
  }

  @override
  Future<bool> prepare(String name, Map<String, dynamic> args) async {
    prepared.add(name);
    return true;
  }

  @override
  Future<AssistantUndo?> apply(String name, Map<String, dynamic> args) async {
    applied.add(name);
    return null;
  }
}

void main() {
  group('shared vectors with the server', () {
    test('secret values are refused, help questions are not', () {
      final vectors = _fixture('secret_text_vectors.json');
      for (final text in _list(vectors, 'secret')) {
        expect(SecretText.contains(text), isTrue, reason: text);
        expect(BatteryBotLocalEngine.isSensitive(text), isTrue, reason: text);
      }
      for (final text in _list(vectors, 'notSecret')) {
        expect(SecretText.contains(text), isFalse, reason: text);
        expect(BatteryBotLocalEngine.isSensitive(text), isFalse, reason: text);
      }
      // The app also keeps emails out of the chat.
      expect(BatteryBotLocalEngine.isSensitive('email mình là a@b.vn'), isTrue);
    });

    test('danger now gets the safety steps, a question or dust does not', () {
      final vectors = _fixture('emergency_text_vectors.json');
      for (final text in _list(vectors, 'emergency')) {
        expect(EmergencyText.matches(text), isTrue, reason: text);
      }
      for (final text in _list(vectors, 'notEmergency')) {
        expect(EmergencyText.matches(text), isFalse, reason: text);
      }
    });
  });

  group('two actions in one turn', () {
    late _Local local;
    late _Host host;

    HybridAssistantEngine build(List<AssistantTurn> turns) {
      local = _Local();
      host = _Host();
      return HybridAssistantEngine(
        api: _Api(turns),
        local: local,
        host: host,
        uidResolver: () => 'u1',
      );
    }

    test('the data card comes first, the charge card after it', () async {
      final engine = build([
        const AssistantTurn(
          reply: 'Mình cập nhật pin rồi chuẩn bị sạc 30 phút.',
          actions: [
            // An older server may send the charge first.
            AssistantAction('start_timed_charging', {'minutes': 30}),
            AssistantAction('update_battery_level', {'percent': 40}),
          ],
        ),
      ]);
      final first = await engine.reply('pin đang 40%, sạc 30 phút');
      expect(first.action!.toolName, 'app_update_battery_level');
      expect(first.text, 'Mình cập nhật pin rồi chuẩn bị sạc 30 phút.');
      expect(local.asked, isEmpty); // the charge waits for the first card

      final result = await engine.confirm(first.action!.callId, true);
      expect(result['status'], 'verified');
      expect(host.applied, ['update_battery_level']);
      final next = result['next'] as LocalChatReply;
      expect(next.action!.callId, 'local-1');
      expect(next.text, 'local proposal');
      expect(local.asked, ['bật sạc 30 phút']);
    });

    test('a screen opens only after the card before it is done', () async {
      final engine = build([
        const AssistantTurn(
          reply: 'Mình cập nhật pin rồi mở tab Sạc.',
          actions: [
            AssistantAction('update_battery_level', {'percent': 40}),
            AssistantAction('prepare_target_charging', {'percent': 80}),
          ],
        ),
        const AssistantTurn(
          reply: 'Lần 2',
          actions: [
            AssistantAction('update_battery_level', {'percent': 40}),
            AssistantAction('prepare_target_charging', {'percent': 80}),
          ],
        ),
      ]);
      final cancelled = await engine.reply('pin 40%, sạc đến 80%');
      expect(host.prepared, isEmpty);
      final kept = await engine.confirm(cancelled.action!.callId, false);
      expect(kept['status'], 'cancelled');
      expect(kept.containsKey('next'), isFalse);
      expect(host.prepared, isEmpty); // "Hủy" keeps the owner in the chat

      final done = await engine.reply('pin 40%, sạc đến 80%');
      final result = await engine.confirm(done.action!.callId, true);
      expect(host.prepared, ['prepare_target_charging']);
      expect(result.containsKey('next'), isFalse); // the screen says it all
    });

    test('a new chat drops the waiting action', () async {
      final engine = build([
        const AssistantTurn(
          reply: 'ok',
          actions: [
            AssistantAction('update_battery_level', {'percent': 40}),
            AssistantAction('start_timed_charging', {'minutes': 30}),
          ],
        ),
      ]);
      final first = await engine.reply('pin 40%, sạc 30 phút');
      engine.startConversation(const []);
      final result = await engine.confirm(first.action!.callId, true);
      expect(result.containsKey('next'), isFalse);
      expect(local.asked, isEmpty);
    });
  });

  test('the server gets name, model and plate of every vehicle', () {
    final list = AppAssistantActionHost.vehicleList([
      VehicleModel(
        vehicleId: 'a',
        currentOdo: 0,
        vehicleName: 'VinFast Klara S',
        vinfastModelName: 'Klara S',
        nickname: 'Xe của mẹ',
        licensePlate: ' 29M1-889.25 ',
      ),
      VehicleModel(vehicleId: 'b', currentOdo: 0, vehicleName: 'Evo Grand'),
      VehicleModel(
        vehicleId: 'c',
        currentOdo: 0,
        vehicleName: 'Feliz',
        isArchived: true,
      ),
    ]);
    expect(list, [
      {'name': 'Xe của mẹ', 'model': 'Klara S', 'plate': '29M1-889.25'},
      {'name': 'Evo Grand', 'model': 'Evo Grand'},
    ]);
  });
}
