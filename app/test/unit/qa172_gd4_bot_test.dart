import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/providers/app_state_providers.dart';
import 'package:vinfast_battery/core/services/assistant_context_coordinator.dart';
import 'package:vinfast_battery/core/widgets/bot_face.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/data/models/maintenance_task_model.dart';
import 'package:vinfast_battery/data/models/user_notification.dart';
import 'package:vinfast_battery/data/models/vehicle_model.dart';
import 'package:vinfast_battery/features/ai/bot_release.dart';
import 'package:vinfast_battery/features/ai/services/app_assistant_host.dart';
import 'package:vinfast_battery/features/ai/services/event_suggestions.dart';
import 'package:vinfast_battery/features/ai/services/local_chat_engine.dart';
import 'package:vinfast_battery/features/ai/services/offline_knowledge.dart';
import 'package:vinfast_battery/features/ai/services/suggestion_service.dart';
import 'package:vinfast_battery/features/maintenance/vinfast_service_catalog.dart';
import 'package:vinfast_battery/features/premium/premium_screen.dart';
import 'package:vinfast_battery/features/tips/tip.dart';

/// QA 172 GĐ4: the screens Pinova Bot opens, the maintenance rule, the
/// basic mode's guide (all shared with the server through
/// `web/tests/fixtures/`), and the bubbles about real events.
Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('../web/tests/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

List<Map<String, dynamic>> _cases(Map<String, dynamic> data, String key) =>
    (data[key] as List).cast<Map<String, dynamic>>();

OfflineKnowledge _guide() =>
    OfflineKnowledge.fromJson(File(OfflineKnowledge.asset).readAsStringSync());

List<Tip> _tips() => [
  for (final raw
      in (jsonDecode(File('assets/tips/tips_vi.json').readAsStringSync())
              as Map)['tips']
          as List)
    ?Tip.fromMap(raw),
];

final _now = DateTime(2026, 12, 1, 8);

UserNotification _inbox(
  String id, {
  required String title,
  String message = '',
  Map<String, dynamic>? payload,
  Duration age = const Duration(minutes: 10),
  NotificationStatus status = NotificationStatus.unread,
}) => UserNotification(
  id: id,
  userId: 'u1',
  type: NotificationType.system,
  title: title,
  message: message,
  status: status,
  createdAt: _now.subtract(age),
  payload: payload,
);

UserNotification _alarm({String vehicleId = 'car'}) => _inbox(
  'u1_sc_s1_anomaly_power_high',
  title: 'Báo động khi sạc',
  message: 'Công suất cao bất thường, ổ cắm đã ngắt',
  payload: {
    'sessionId': 's1',
    'kind': 'power_high',
    'level': 'alarm',
    'vehicleId': vehicleId,
  },
);

UserNotification _warning() => _inbox(
  'u1_sc_s1_anomaly_voltage',
  title: 'Cảnh báo khi sạc',
  message: 'Điện áp 196 V, thấp hơn vùng khuyến nghị.',
  payload: {
    'sessionId': 's1',
    'kind': 'voltage',
    'level': 'warning',
    'vehicleId': 'car',
  },
);

UserNotification _ended(
  String session, {
  String state = 'completed',
  num? energyWh = 1200,
  String vehicleId = 'car',
  String title = 'Pin đã đầy',
}) => _inbox(
  'u1_sc_${session}_$state',
  title: title,
  payload: {
    'sessionId': session,
    'vehicleId': vehicleId,
    'state': state,
    'stopReason': 'battery_full',
    'energyWh': ?energyWh,
  },
);

MaintenanceTaskModel _task(
  String id,
  String title,
  int targetOdo, {
  DateTime? scheduledDate,
  bool done = false,
}) => MaintenanceTaskModel(
  taskId: id,
  vehicleId: 'car',
  title: title,
  targetOdo: targetOdo,
  scheduledDate: scheduledDate,
  isCompleted: done,
);

void main() {
  group('navigate: one list of screens with the server', () {
    final screens = _cases(_fixture('assistant_screens.json'), 'screens');
    final vehicle = VehicleModel(
      vehicleId: 'car',
      currentOdo: 4830,
      vehicleName: 'Feliz S',
    );
    PremiumFeature feature(Object? id) =>
        PremiumFeature.values.firstWhere((item) => item.id == id);

    test('every screen opens its tab or its page', () {
      expect(screens.map((item) => item['screen']).toSet(), hasLength(24));
      for (final item in screens) {
        final screen = item['screen'] as String;
        final page = AppAssistantActionHost.pageFor(
          screen,
          vehicle,
          allows: (_) => true,
        );
        if (item['opens'] == 'tab') {
          expect(
            AppAssistantActionHost.opensTab(screen),
            isTrue,
            reason: screen,
          );
          expect(page, isNull, reason: screen);
        } else {
          expect(
            AppAssistantActionHost.opensTab(screen),
            isFalse,
            reason: screen,
          );
          expect(page.runtimeType.toString(), item['page'], reason: screen);
        }
      }
    });

    test('a vehicle screen needs a vehicle; a plan screen shows Premium', () {
      for (final item in screens.where((item) => item['opens'] == 'page')) {
        final screen = item['screen'] as String;
        final none = AppAssistantActionHost.pageFor(
          screen,
          null,
          allows: (_) => true,
        );
        expect(none == null, item['needsVehicle'] == true, reason: screen);
        final locked = AppAssistantActionHost.pageFor(
          screen,
          vehicle,
          allows: (asked) =>
              item['feature'] == null || asked != feature(item['feature']),
        );
        if (item['feature'] == null) {
          expect(locked.runtimeType.toString(), item['page'], reason: screen);
        } else {
          expect(locked, isA<PremiumScreen>(), reason: screen);
        }
      }
      expect(
        AppAssistantActionHost.pageFor('unknown', vehicle, allows: (_) => true),
        isNull,
      );
      expect(AppAssistantActionHost.opensTab('unknown'), isFalse);
    });
  });

  group('Bảo dưỡng: one rule with the server', () {
    final data = _fixture('maintenance_vectors.json');

    test('the thresholds', () {
      expect(MaintenanceTaskModel.dueSoonKm, data['dueSoonKm']);
      expect(MaintenanceTaskModel.dueSoonDays, data['dueSoonDays']);
    });

    for (final item in _cases(data, 'urgency')) {
      test('due: ${item['name']}', () {
        final raw = item['task'] as Map<String, dynamic>;
        final scheduled = raw['scheduledDate'] as String?;
        final task = _task(
          't',
          'Bảo dưỡng',
          raw['targetOdo'] as int,
          scheduledDate: scheduled == null ? null : DateTime.parse(scheduled),
          done: raw['isCompleted'] == true,
        );
        final now = DateTime.parse(item['now'] as String);
        expect(
          task.urgency(item['odo'] as int, now: now).name,
          item['urgency'],
        );
        // Without an ODO the bubble judges the appointment only, like
        // the server's get_maintenance.
        final bubble = EventSuggestions.fromMilestone(
          task,
          odoKm: null,
          now: now,
        );
        final told = switch (item['withoutOdo']) {
          'overdue' || 'dueSoon' => 'mt:t:${item['withoutOdo']}',
          _ => null,
        };
        expect(bubble?.id, told);
      });
    }

    for (final item in _cases(data, 'proposed')) {
      test('the Feliz handbook visit at ${item['odo']} km', () {
        expect(
          VinFastSchedule.proposed(
            currentOdo: item['odo'] as int,
            lastDoneOdo: item['lastDoneOdo'] as int?,
          ),
          item['visit'],
        );
      });
    }
  });

  group('basic mode: the server\'s guide on the phone', () {
    final vectors = _fixture('assistant_knowledge_vectors.json');
    final guide = _guide();
    final tips = _tips();

    test('the asset carries the server\'s thresholds', () {
      final raw =
          jsonDecode(File(OfflineKnowledge.asset).readAsStringSync()) as Map;
      expect(raw['minScore'], OfflineKnowledge.minScore);
      expect(raw['minShare'], OfflineKnowledge.minShare);
      expect(guide.entries.length, greaterThan(30));
      expect(tips, isNotEmpty);
    });

    for (final item in _cases(vectors, 'fold')) {
      test('folds ${jsonEncode(item['text'])}', () {
        expect(OfflineKnowledge.fold(item['text'] as String), item['folded']);
      });
    }

    for (final item in _cases(vectors, 'knowledge')) {
      test('finds the guide for "${item['query']}"', () {
        final found = guide.search(
          item['query'] as String,
          limit: item['limit'] as int,
        );
        expect([for (final entry in found) entry.id], item['ids']);
      });
    }

    for (final item in _cases(vectors, 'tips')) {
      test('finds the tips for "${item['query']}" (${item['chemistry']})', () {
        final found = OfflineKnowledge.searchTips(
          item['query'] as String,
          tips,
          chemistry: item['chemistry'] as String?,
        );
        expect([for (final tip in found) tip.id], item['ids']);
      });
    }

    AppKnowledgeRepository repository({String? chemistry}) =>
        AppKnowledgeRepository(
          guide: () async => guide,
          tips: () async => tips,
          chemistry: () => chemistry,
        );

    String title(String id) =>
        guide.entries.firstWhere((entry) => entry.id == id).title;

    test('answers with the best entry of the guide', () async {
      final reply = await repository().answer('Giám sát sạc là gì?');
      expect(reply, startsWith('**${title('charge-monitor')}**\n'));
      expect(reply, isNot(contains(title('charge-locked'))));
    });

    test(
      'a question for tips gets the ones of the vehicle\'s battery',
      () async {
        const question = 'Có mẹo nào cho ắc quy chì không';
        final reply = await repository(chemistry: 'Lead-acid').answer(question);
        final best =
            _cases(
                  vectors,
                  'tips',
                ).firstWhere((item) => item['query'] == question)['ids']
                as List;
        final tip = tips.firstWhere((tip) => tip.id == best.first);
        expect(tip.appliesTo, 'leadAcid');
        expect(reply, contains('Mẹo: **${tip.title}**'));
        // A lithium vehicle never hears the lead-acid tip.
        final lithium = await repository(chemistry: 'LFP').answer(question);
        expect(lithium, isNot(contains(tip.title)));
      },
    );

    test('the basic mode knows its own limits', () async {
      final reply = await repository().answer(
        'Pinova Bot làm được gì khi mất mạng',
      );
      expect(reply, startsWith('**'));
      expect(
        guide.search('Pinova Bot làm được gì khi mất mạng').map((e) => e.id),
        contains('basic-mode'),
      );
    });

    test(
      'nothing in the guide or a guide that cannot be read: the fixed answers',
      () async {
        final broken = AppKnowledgeRepository(
          guide: () async => throw StateError('no asset'),
          tips: () async => throw StateError('no tips'),
        );
        expect(
          await broken.answer('thời tiết hôm nay thế nào'),
          AppKnowledgeRepository.outsideScope,
        );
        expect(await repository().answer('bao nhiêu'), isNot(startsWith('**')));
      },
    );

    test('an entry, then a tip, as the chat shows them', () {
      final entry = guide.entries.first;
      final tip = tips.first;
      expect(
        AppKnowledgeRepository.compose([entry], [tip]),
        '**${entry.title}**\n${entry.body}\n\nMẹo: **${tip.title}**\n${tip.body}',
      );
    });
  });

  group('event bubbles: what to tell', () {
    final tasks = [
      _task('due', 'Thay lốp sau', 9000, scheduledDate: DateTime(2026, 12, 5)),
      _task('late', 'Thay má phanh', 4800),
      _task('far', 'Bảo dưỡng định kỳ', 10000),
      _task('done', 'Bảo dưỡng 1 000 km', 1000, done: true),
    ];

    EventSuggestion? pick(
      Set<String> told, {
      bool charging = false,
      List<UserNotification>? inbox,
    }) => EventSuggestions.pick(
      now: _now,
      told: told,
      charging: charging,
      vehicleId: 'car',
      odoKm: 4830,
      inbox: inbox ?? [_ended('s2'), _warning(), _alarm()],
      tasks: tasks,
    );

    test('the most urgent first, each once', () {
      final told = <String>{};
      final said = <EventSuggestion>[];
      for (var event = pick(told); event != null; event = pick(told)) {
        said.add(event);
        told.add(event.id);
      }
      expect(
        [for (final event in said) event.screen],
        [
          'charge_monitor',
          'charge_monitor',
          'session_detail',
          'maintenance',
          'maintenance',
        ],
      );
      expect(
        said[0].text,
        'Giám sát sạc vừa có báo động về công suất. Bạn muốn xem chi tiết không?',
      );
      expect(
        said[1].text,
        'Giám sát sạc vừa có cảnh báo về điện áp. Bạn muốn xem chi tiết không?',
      );
      expect(said[0].mood, BatteryBotMood.worried);
      expect(said[2].text, 'Pin đã đầy. Bạn muốn xem lại phiên sạc này không?');
      expect(said[2].sessionId, 's2');
      expect(said[2].mood, BatteryBotMood.celebrating);
      expect(
        said[3].text,
        'Mốc "Thay má phanh" đã quá hạn (quá 30 km). Bạn muốn mở Bảo dưỡng không?',
      );
      expect(
        said[4].text,
        'Mốc "Thay lốp sau" sắp đến hạn (hẹn ngày 05/12). Bạn muốn mở Bảo dưỡng không?',
      );
    });

    test('no word on a finished charge while the vehicle charges', () {
      final event = pick({_alarm().id, _warning().id}, charging: true);
      expect(event?.screen, 'maintenance');
      expect(pick({}, charging: true)?.id, _alarm().id);
    });

    test(
      'a charge under 30 Wh, a stopped one, old, read or another vehicle\'s: nothing',
      () {
        final skipped = [
          _ended('a', energyWh: 12),
          _ended('b', state: 'cancelled'),
          _inbox(
            'u1_sc_c_completed',
            title: 'Pin đã đầy',
            age: const Duration(hours: 13),
            payload: {
              'sessionId': 'c',
              'state': 'completed',
              'vehicleId': 'car',
            },
          ),
          _inbox(
            'u1_sc_d_completed',
            title: 'Pin đã đầy',
            status: NotificationStatus.read,
            payload: {
              'sessionId': 'd',
              'state': 'completed',
              'vehicleId': 'car',
            },
          ),
          _ended('e', vehicleId: 'other'),
          _alarm(vehicleId: 'other'),
          _inbox('u1_promo', title: 'Ưu đãi'),
        ];
        for (final item in skipped) {
          expect(
            EventSuggestions.fromInbox(
              item,
              now: _now,
              charging: false,
              vehicleId: 'car',
            ),
            isNull,
            reason: item.id,
          );
        }
        final interrupted = EventSuggestions.fromInbox(
          _ended('f', state: 'interrupted', title: 'Xe chưa nhận điện'),
          now: _now,
          charging: false,
          vehicleId: 'car',
        );
        expect(interrupted?.mood, BatteryBotMood.worried);
        expect(interrupted?.text, startsWith('Xe chưa nhận điện.'));
      },
    );

    test('a milestone due today, and no km without an ODO', () {
      final today = _task(
        't',
        'Kiểm tra phanh',
        9000,
        scheduledDate: DateTime(2026, 12, 1, 15),
      );
      expect(
        EventSuggestions.fromMilestone(today, odoKm: 4830, now: _now)?.text,
        'Mốc "Kiểm tra phanh" sắp đến hạn (hẹn hôm nay). Bạn muốn mở Bảo dưỡng không?',
      );
      expect(
        EventSuggestions.fromMilestone(
          _task('k', 'Phanh', 4800),
          odoKm: null,
          now: _now,
        ),
        isNull,
      );
      // A long name the owner typed is not repeated in a small bubble.
      final long = _task(
        'l',
        'Thay dầu hộp số và kiểm tra toàn bộ hệ thống điện',
        4800,
      );
      expect(
        EventSuggestions.fromMilestone(long, odoKm: 4830, now: _now)?.text,
        'Một mốc bảo dưỡng đã quá hạn (quá 30 km). Bạn muốn mở Bảo dưỡng không?',
      );
    });

    test('every warning a bubble names is in the words of Giám sát sạc', () {
      final kinds = {
        'power_high': 'công suất',
        'temperature_rise': 'nhiệt độ ổ cắm',
        'device_voltage': 'điện áp',
        'idle_midway': 'xe ngừng nhận điện giữa chừng',
        'energy_excess': 'điện năng đã nạp',
      };
      for (final MapEntry(key: kind, value: about) in kinds.entries) {
        final event = EventSuggestions.fromInbox(
          _inbox(
            'u1_sc_s9_anomaly_$kind',
            title: 'Báo động khi sạc',
            payload: {'sessionId': 's9', 'kind': kind, 'level': 'alarm'},
          ),
          now: _now,
          charging: true,
          vehicleId: 'car',
        );
        expect(event?.text, contains('báo động về $about.'), reason: kind);
      }
      final unknown = EventSuggestions.fromInbox(
        _inbox(
          'u1_sc_s9_anomaly_new_kind',
          title: 'Cảnh báo khi sạc',
          payload: {'sessionId': 's9', 'kind': 'new_kind', 'level': 'warning'},
        ),
        now: _now,
        charging: false,
        vehicleId: 'car',
      );
      expect(
        unknown?.text,
        'Giám sát sạc vừa có cảnh báo. Bạn muốn xem chi tiết không?',
      );
    });
  });

  group('event bubbles: when to speak', () {
    late DateTime now;
    late AssistantContextCoordinator coordinator;
    late SuggestionService limiter;
    late EventBubbles bubbles;
    var tab = AppTab.overview;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      now = _now;
      tab = AppTab.overview;
      coordinator = AssistantContextCoordinator(clock: () => now);
      limiter = SuggestionService(uidResolver: () => 'u1', clock: () => now);
      bubbles = EventBubbles(
        coordinator: coordinator,
        limiter: limiter,
        log: EventSuggestionLog('u1'),
        clock: () => now,
      );
    });

    tearDown(() {
      coordinator.dispose();
      limiter.dispose();
    });

    Future<EventSuggestion?> tell({
      bool charging = false,
      List<UserNotification>? inbox,
      List<MaintenanceTaskModel> tasks = const [],
    }) async {
      final event = await bubbles.tell(
        currentTab: () => tab,
        charging: charging,
        vehicleId: 'car',
        odoKm: 4830,
        inbox: inbox ?? [_ended('s2'), _warning(), _alarm()],
        tasks: tasks,
      );
      return event;
    }

    test('one bubble, then 30 minutes of quiet', () async {
      final first = await tell();
      expect(first?.id, _alarm().id);
      expect(coordinator.isBubbleVisible, isTrue);
      expect(coordinator.bubbleScreen, 'charge_monitor');
      expect(await tell(), isNull, reason: 'never over a bubble');
      coordinator.dismissBubble();
      now = now.add(const Duration(minutes: 29));
      expect(await tell(), isNull);
      now = now.add(const Duration(minutes: 2));
      final second = await tell();
      expect(second?.id, _warning().id);
      coordinator.dismissBubble();
      now = now.add(const Duration(minutes: 31));
      final third = await tell();
      expect(third?.screen, 'session_detail');
      expect(coordinator.bubbleSessionId, 's2');
    });

    test('never on the Sạc pin tab, and the event waits', () async {
      tab = AppTab.charge;
      expect(await tell(), isNull);
      expect(coordinator.isBubbleVisible, isFalse);
      expect(await EventSuggestionLog('u1').told(), isEmpty);
      tab = AppTab.utilities;
      expect((await tell())?.id, _alarm().id);
    });

    test('a tip bubble 20 minutes ago holds the event back', () async {
      coordinator.showBubble('Mẹo hôm nay', tipId: 'x');
      coordinator.dismissBubble();
      now = now.add(const Duration(minutes: 20));
      expect(await tell(), isNull);
      now = now.add(const Duration(minutes: 11));
      expect(await tell(), isNotNull);
    });

    test('at most 5 a day, shared with the chat\'s suggestions', () async {
      final inbox = [for (var i = 0; i < 8; i++) _ended('s$i')];
      final told = <String>[];
      for (var i = 0; i < 6; i++) {
        final event = await tell(inbox: inbox);
        if (event != null) told.add(event.id);
        coordinator.dismissBubble();
        now = now.add(const Duration(minutes: 31));
      }
      expect(told, hasLength(5));
      expect(await limiter.canShowProactiveBubble(), isFalse);
      // The next day: the charges are old news, a milestone still counts.
      now = DateTime(2026, 12, 2, 8);
      expect(await tell(inbox: inbox), isNull);
      final late = await tell(
        inbox: inbox,
        tasks: [_task('late', 'Thay má phanh', 4800)],
      );
      expect(late?.id, 'mt:late:overdue');
    });

    test(
      'a suggestion card in the chat counts toward the same limit',
      () async {
        await limiter.recordSuggestionShown();
        now = now.add(const Duration(minutes: 10));
        expect(await tell(), isNull);
        now = now.add(const Duration(minutes: 25));
        expect(await tell(), isNotNull);
      },
    );

    test('what was told stays told on this phone, per account', () async {
      await tell();
      final log = EventSuggestionLog('u1');
      expect(await log.told(), {_alarm().id});
      expect(await EventSuggestionLog('u2').told(), isEmpty);
      for (var i = 0; i < EventSuggestionLog.keep + 5; i++) {
        await log.add('e$i');
      }
      final kept = await log.told();
      expect(kept, hasLength(EventSuggestionLog.keep));
      expect(kept, contains('e${EventSuggestionLog.keep + 4}'));
      expect(kept, isNot(contains(_alarm().id)));
    });
  });

  test('Pinova Bot 3.5.0 on both sides with its notes', () {
    final server = File('../web/assistant/engine.py').readAsStringSync();
    expect(PinovaBotRelease.current, '3.5.0');
    expect(
      server,
      contains('BOT_SERVER_VERSION = "${PinovaBotRelease.current}"'),
    );
    final notes = PinovaBotRelease.releases.first;
    expect(notes.version, PinovaBotRelease.current);
    for (final line in notes.changes) {
      expect(line, isNot(contains('~')));
    }
  });
}
