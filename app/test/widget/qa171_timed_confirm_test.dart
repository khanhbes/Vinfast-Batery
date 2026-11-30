import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/widgets/luxe_settings.dart';
import 'package:vinfast_battery/features/ai/widgets/start_charge_confirmation_sheet.dart';
import 'package:vinfast_battery/features/ai/widgets/timed_charging_section_v2.dart';

/// QA 171: the Theo giờ confirmation follows the clock.
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TimedChargingSectionV2.forgetRememberedLength();
  });

  testWidgets('the sheet minutes follow the clock', (tester) async {
    var left = const Duration(minutes: 11);
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        home: Scaffold(
          body: StartChargeConfirmationSheet(
            currentSoc: 50,
            targetSoc: 60,
            estimatedMinutes: 11,
            stopTime: '14:40',
            isAiMode: false,
            remainingNow: () => left,
            endSocFor: (remaining) => 50 + remaining.inMinutes,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('11 phút'), findsOneWidget);
    expect(find.text('61%'), findsOneWidget);
    left = const Duration(minutes: 9, seconds: 20);
    await tester.pump(const Duration(seconds: 15));
    expect(find.text('10 phút'), findsOneWidget);
    expect(find.text('59%'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the dialog minutes follow the clock', (tester) async {
    var minutes = 10;
    await tester.pumpWidget(
      MaterialApp(
        theme: LuxeTheme.data(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showLuxeConfirm(
              context,
              title: 'Pin đang đầy',
              message: 'Vẫn bật sạc 10 phút?',
              liveMessage: () => 'Vẫn bật sạc $minutes phút?',
              confirmLabel: 'Vẫn sạc',
            ),
            child: const Text('mở'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await tester.pumpAndSettle();
    expect(find.text('Vẫn bật sạc 10 phút?'), findsOneWidget);
    minutes = 8;
    await tester.pump(const Duration(seconds: 15));
    expect(find.text('Vẫn bật sạc 8 phút?'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  group('the Theo giờ screen', () {
    testWidgets('a default stop time stays derived from the clock', (
      tester,
    ) async {
      var now = DateTime(2026, 11, 30, 14, 0);
      await tester.binding.setSurfaceSize(const Size(412, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: LuxeTheme.data(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: TimedChargingSectionV2(
                onStart: (stopAt, sending) async {},
                onOff: () {},
                readyForControl: true,
                clock: () => now,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Sạc 2 giờ'), findsOneWidget);
      now = DateTime(2026, 11, 30, 15, 59);
      await tester.pump(const Duration(seconds: 31));
      // The end follows the clock (rounded up to 5 minutes): still two hours.
      expect(find.textContaining('Sạc 2 giờ'), findsOneWidget);
      expect(find.textContaining('ít nhất 5 phút'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('a picked stop time that has passed', () {
    late DateTime now;

    Future<void> pump(WidgetTester tester, DateTime start) async {
      now = start;
      await tester.binding.setSurfaceSize(const Size(412, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: LuxeTheme.data(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: TimedChargingSectionV2(
                onStart: (stopAt, sending) async {},
                onOff: () {},
                readyForControl: true,
                clock: () => now,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> earlier(WidgetTester tester, int times) async {
      for (var i = 0; i < times; i++) {
        await tester.tap(find.byKey(const ValueKey('timed-end-minus')));
        await tester.pump();
      }
    }

    testWidgets('goes back to the default, not to "ngày mai"', (tester) async {
      await pump(tester, DateTime(2026, 11, 30, 20, 43));
      await earlier(tester, 12); // down to the soonest the section allows
      expect(find.textContaining('ngày mai'), findsNothing);
      expect(find.text('20:50'), findsOneWidget);
      now = DateTime(2026, 11, 30, 20, 51);
      await tester.pump(const Duration(seconds: 31));
      expect(find.textContaining('ngày mai'), findsNothing);
      expect(find.textContaining('tối đa 7 giờ'), findsNothing);
      // The default again (the remembered length from now), valid.
      expect(find.textContaining('ít nhất 5 phút'), findsNothing);
      expect(find.textContaining('Sạc '), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a pick after midnight keeps "ngày mai"', (tester) async {
      await pump(tester, DateTime(2026, 11, 30, 23, 40));
      await earlier(tester, 6); // 01:40 → 00:10
      expect(find.textContaining('00:10'), findsWidgets);
      expect(find.textContaining('ngày mai'), findsWidgets);
      now = DateTime(2026, 11, 30, 23, 41);
      await tester.pump(const Duration(seconds: 31));
      expect(find.textContaining('00:10'), findsWidgets);
      expect(find.textContaining('ngày mai'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    });
  });

  test('the confirmation re-checks the stop time before sending', () {
    // Source-level: the whole start flow needs the full screen and a plug.
    final source = File(
      'lib/features/ai/smart_charging_control_screen.dart',
    ).readAsStringSync();
    expect('tooShort()'.allMatches(source).length, greaterThanOrEqualTo(3));
    expect(source, contains('Chọn giờ ngắt muộn hơn.'));
    expect(source, contains('TimedChargingSectionV2.minLength'));
  });
}
