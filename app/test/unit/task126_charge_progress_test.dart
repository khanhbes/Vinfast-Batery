import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/data/services/charge_estimator.dart';
import 'package:vinfast_battery/data/services/charge_progress_notification.dart';

void main() {
  final now = DateTime.utc(2026, 10, 16, 3, 0);
  Map<String, dynamic> push({
    String soc = '40.0',
    String power = '440',
    String remaining = '8509',
    String mode = 'target',
    DateTime? sentAt,
  }) => {
    'event': 'smart_charge_progress',
    'sessionId': 's1',
    'soc': soc,
    'targetSoc': '80',
    'stopMode': mode,
    'powerW': power,
    'remainingSeconds': remaining,
    'ceilingAt': now.add(const Duration(hours: 4)).toIso8601String(),
    'sentAt': (sentAt ?? now).toIso8601String(),
  };

  test('target charge: %, power, finish time and a countdown', () {
    final content = ChargeProgressContent.from(push(), now)!;
    expect(content.title, 'Đang sạc · 40% → 80%');
    expect(content.subText, 'Pin ước tính');
    expect(content.body, contains('440 W'));
    expect(content.body, contains('đạt 80% khoảng'));
    expect(content.progress, 40);
    expect(content.finishAt, now.add(const Duration(seconds: 8509)));
  });

  test('a push that waited in the queue counts from when it was sent', () {
    final sent = now.subtract(const Duration(minutes: 3));
    final content = ChargeProgressContent.from(push(sentAt: sent), now)!;
    expect(content.finishAt, sent.add(const Duration(seconds: 8509)));
    expect(content.body, contains('cập nhật'));
  });

  test('scooter not drawing power says so; unknown % is never invented', () {
    final idle = ChargeProgressContent.from(push(power: '2'), now)!;
    expect(idle.body, contains('Xe chưa nhận điện'));
    expect(idle.title, startsWith('Ổ bật'));
    final unknown = ChargeProgressContent.from(
      push(soc: '', mode: 'timer', remaining: ''),
      now,
    )!;
    expect(unknown.title, 'Đang sạc');
    expect(unknown.subText, isNull);
    expect(unknown.progress, isNull);
    expect(unknown.finishAt, isNull);
    expect(unknown.body, contains('tự ngắt lúc'));
  });

  test('to 100%: "đầy khoảng", then waits for the charger', () {
    final full = ChargeProgressContent.charging(
      soc: 11,
      target: 100,
      targetMode: true,
      powerW: 432,
      endsAt: now.add(const Duration(hours: 5, minutes: 33)),
      now: now,
    );
    expect(full.title, 'Đang sạc · 11% → 100%');
    expect(full.body, '432 W · đầy khoảng ${formatClock(full.finishAt!)}');
    expect(full.progress, 11);
    final tail = ChargeProgressContent.charging(
      soc: 99,
      target: 100,
      targetMode: true,
      powerW: 120,
      now: now,
    );
    expect(tail.body, '120 W · chờ bộ sạc báo đầy');
  });

  test('timed charge names when the plug timer ends', () {
    final timed = ChargeProgressContent.charging(
      soc: 40,
      target: 80,
      targetMode: false,
      powerW: 440,
      endsAt: now.add(const Duration(hours: 2)),
      now: now,
    );
    expect(timed.title, 'Đang sạc · 40%');
    expect(timed.body, '440 W · tự ngắt lúc ${formatClock(timed.finishAt!)}');
  });

  test('idle: Sạc AI is cut after 3 minutes, timed after 10', () {
    final ends = now.add(const Duration(minutes: 15));
    final timed = ChargeProgressContent.charging(
      soc: 49,
      target: 54,
      targetMode: false,
      powerW: 3,
      endsAt: ends,
      now: now,
    );
    expect(timed.body, contains('máy chủ tự tắt nếu kéo dài 10 phút'));
    final ai = ChargeProgressContent.charging(
      soc: 49,
      target: 80,
      targetMode: true,
      powerW: 3,
      now: now,
    );
    expect(ai.body, contains('máy chủ tự tắt nếu kéo dài 3 phút'));
  });

  test('other events are not progress', () {
    expect(ChargeProgressContent.from({'event': 'smart_charge'}, now), isNull);
  });

  test('a connection gap says the charge continues on the device timer', () {
    final content = ChargeProgressContent.from({
      ...push(),
      'link': 'lost',
    }, now)!;
    expect(content.title, 'Đang sạc · 40% → 80%');
    expect(content.body, contains('Tạm mất kết nối với ổ'));
    expect(content.body, contains('tự tắt muộn nhất'));
    expect(content.finishAt, isNull);
  });
}
