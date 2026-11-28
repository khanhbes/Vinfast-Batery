import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/features/ai/dashboard_scan_screen.dart';

/// 28/11/2026: the scanner freezes on what it read and asks; the chip
/// under the title names the reader. 320 dp, text ×1 and ×2.
Widget _app(Widget home, double scale) => MaterialApp(
  theme: LuxeTheme.data(),
  builder: (context, page) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: page!,
  ),
  home: Scaffold(backgroundColor: Colors.black, body: home),
);

void main() {
  for (final scale in [1.0, 2.0]) {
    testWidgets('both read: use or scan again x$scale', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var used = 0, again = 0;
      await tester.pumpWidget(
        _app(
          Align(
            alignment: Alignment.bottomCenter,
            child: DashboardScanPanel(
              socLocked: 68,
              odoLocked: 4818,
              confirming: true,
              onConfirm: () => used++,
              onRescan: () => again++,
              onCapture: () {},
              onGallery: () {},
              onManual: () {},
            ),
          ),
          scale,
        ),
      );
      expect(find.byKey(const ValueKey('scan-confirm-note')), findsOneWidget);
      // While confirming, only the two choices act.
      expect(find.byKey(const ValueKey('scan-capture')), findsNothing);
      final use = tester.getSize(find.byKey(const ValueKey('scan-confirm')));
      expect(use.height, greaterThanOrEqualTo(48));
      await tester.ensureVisible(find.byKey(const ValueKey('scan-confirm')));
      await tester.tap(find.byKey(const ValueKey('scan-confirm')));
      await tester.ensureVisible(find.byKey(const ValueKey('scan-rescan')));
      await tester.tap(find.byKey(const ValueKey('scan-rescan')));
      expect((used, again), (1, 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('reader chip opens its detail x$scale', (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var open = false;
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => Center(
              child: ScanReaderChip(
                label: scanReaderShort(
                  ScanReaderState.ready,
                  version: 'yolo26s-20261127-v1',
                ),
                detail: open
                    ? scanReaderDetail(
                        ScanReaderState.ready,
                        version: 'yolo26s-20261127-v1',
                        yoloFrames: 4,
                        frames: 5,
                        msSum: 1000,
                      )
                    : null,
                onTap: () => setState(() => open = !open),
              ),
            ),
          ),
          scale,
        ),
      );
      expect(find.text('YOLO v1'), findsOneWidget);
      expect(find.byKey(const ValueKey('scan-reader-detail')), findsNothing);
      expect(
        tester.getSize(find.byKey(const ValueKey('scan-reader'))).height,
        greaterThanOrEqualTo(48),
      );
      await tester.tap(find.byKey(const ValueKey('scan-reader')));
      await tester.pump();
      expect(find.byKey(const ValueKey('scan-reader-detail')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
