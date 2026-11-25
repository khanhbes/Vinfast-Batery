import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/widgets/luxe_submit_button.dart';
import 'package:vinfast_battery/features/smart_charging/shelly_needed.dart';

Widget _host(Widget child, double scale) => MaterialApp(
  theme: LuxeTheme.data(),
  home: MediaQuery(
    data: MediaQueryData(
      size: const Size(320, 900),
      textScaler: TextScaler.linear(scale),
    ),
    child: Scaffold(
      body: Padding(padding: const EdgeInsets.all(16), child: child),
    ),
  ),
);

void main() {
  for (final scale in [1.0, 2.0]) {
    testWidgets('R-12: the no-plug line fits 320 dp ×$scale', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        _host(const ShellyNeededLine(what: 'Giám sát sạc'), scale),
      );
      expect(find.textContaining('Giám sát sạc cần ổ cắm'), findsOneWidget);
      expect(find.textContaining('mua riêng'), findsOneWidget);
      final learn = find.byKey(const ValueKey('shelly-needed-learn'));
      expect(tester.getSize(learn).height, greaterThanOrEqualTo(48));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'R-04: a long wait says what it waits for, then that it is slow',
    (tester) async {
      await tester.pumpWidget(
        _host(
          const LuxeWaitText(first: 'Đang lưu…', after2s: 'Đang lưu xe…'),
          1,
        ),
      );
      expect(find.text('Đang lưu…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Đang lưu xe…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      expect(find.text(LuxeWaitText.slow), findsOneWidget);
    },
  );
}
