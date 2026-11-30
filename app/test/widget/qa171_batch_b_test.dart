import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vinfast_battery/core/theme/luxe_theme.dart';
import 'package:vinfast_battery/core/theme/plan_style.dart';
import 'package:vinfast_battery/core/widgets/luxe_kit.dart';
import 'package:vinfast_battery/data/models/entitlement.dart';
import 'package:vinfast_battery/features/ai/widgets/history_luxe_widgets.dart';
import 'package:vinfast_battery/features/ai/widgets/luxe_soc_dial.dart';
import 'package:vinfast_battery/navigation/app_navigation.dart';

/// QA 171 batch B/C1: one "selected" look per kind of control, and large
/// text in the dial, the Lịch sử day header and the notification bell.
Widget _app(
  Widget child, {
  PlanTier tier = PlanTier.free,
  double scale = 1,
  double width = 412,
}) => MaterialApp(
  theme: LuxeTheme.data(tier: tier),
  builder: (context, page) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
    child: page!,
  ),
  home: Scaffold(
    body: Center(
      child: SizedBox(width: width, child: child),
    ),
  ),
);

double _luminance(Color c) {
  double channel(double v) =>
      v <= 0.03928 ? v / 12.92 : _pow((v + 0.055) / 1.055, 2.4);
  return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b);
}

double _pow(double x, double y) => x <= 0 ? 0 : _exp(y * _ln(x));

double _ln(double x) {
  // Newton on exp is enough for a contrast check.
  var y = 0.0;
  for (var i = 0; i < 60; i++) {
    final e = _exp(y);
    y += 2 * (x - e) / (x + e);
  }
  return y;
}

double _exp(double x) {
  var term = 1.0;
  var sum = 1.0;
  for (var i = 1; i < 80; i++) {
    term *= x / i;
    sum += term;
  }
  return sum;
}

double _contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  const tiers = [PlanTier.free, PlanTier.pro, PlanTier.ultra];

  group('C1 segmented control', () {
    for (final tier in tiers) {
      testWidgets('thumb is solid in the plan colours (${tier.id})', (
        tester,
      ) async {
        await tester.pumpWidget(
          _app(
            LuxeSegmented<int>(
              segments: const [(0, 'Một'), (1, 'Hai')],
              selected: 1,
              onChanged: (_) {},
            ),
            tier: tier,
          ),
        );
        await tester.pump();
        final plan = PlanStyle.forTier(tier);
        final thumbs = tester
            .widgetList<DecoratedBox>(find.byType(DecoratedBox))
            .map((box) => box.decoration)
            .whereType<BoxDecoration>()
            .where((d) => d.gradient is LinearGradient)
            .map((d) => (d.gradient! as LinearGradient).colors)
            .toList();
        expect(thumbs, contains(plan.accentColors));
        final label = tester.widget<AnimatedDefaultTextStyle>(
          find
              .ancestor(
                of: find.text('Hai'),
                matching: find.byType(AnimatedDefaultTextStyle),
              )
              .first,
        );
        expect(label.style.color, PlanColors.ink);
        for (final text in ['Một', 'Hai']) {
          expect(tester.getSize(find.text(text)).height, lessThanOrEqualTo(48));
        }
        final tap = tester.getSize(
          find.ancestor(of: find.text('Một'), matching: find.byType(InkWell)),
        );
        expect(tap.height, greaterThanOrEqualTo(48));
      });
    }

    test('PlanColors.ink reads on every stop of every plan (4.5:1)', () {
      for (final tier in tiers) {
        for (final stop in PlanStyle.forTier(tier).accentColors) {
          expect(
            _contrast(PlanColors.ink, stop),
            greaterThanOrEqualTo(4.5),
            reason: '${tier.id} $stop',
          );
        }
      }
    });

    testWidgets('Xe này / Tất cả xe is the same control, 48 dp', (
      tester,
    ) async {
      bool? chosen;
      await tester.pumpWidget(
        _app(
          HistoryScopeToggle(allVehicles: false, onChanged: (v) => chosen = v),
        ),
      );
      expect(find.byType(LuxeSegmented<bool>), findsOneWidget);
      final tap = tester.getSize(
        find.ancestor(
          of: find.text('Tất cả xe'),
          matching: find.byType(InkWell),
        ),
      );
      expect(tap.height, greaterThanOrEqualTo(48));
      await tester.tap(find.text('Tất cả xe'));
      expect(chosen, isTrue);
    });
  });

  group('C1 filter chip', () {
    for (final tier in tiers) {
      testWidgets('selected and unselected look (${tier.id})', (tester) async {
        await tester.pumpWidget(
          _app(
            Row(
              children: [
                LuxeFilterChip(
                  label: 'Đang chọn',
                  selected: true,
                  onTap: () {},
                ),
                LuxeFilterChip(
                  label: 'Không chọn',
                  selected: false,
                  onTap: () {},
                ),
              ],
            ),
            tier: tier,
            width: 600,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        final accent = PlanStyle.forTier(tier).accent;
        BoxDecoration decorationOf(String label) {
          final container = tester.widget<AnimatedContainer>(
            find.ancestor(
              of: find.text(label),
              matching: find.byType(AnimatedContainer),
            ),
          );
          return container.decoration! as BoxDecoration;
        }

        final on = decorationOf('Đang chọn');
        expect(on.color, accent.withValues(alpha: 0.22));
        expect((on.border! as Border).top.color, accent.withValues(alpha: 0.6));
        final off = decorationOf('Không chọn');
        expect(off.color, LuxeColors.glass);
        expect((off.border! as Border).top.color, LuxeColors.hairline);
        for (final label in ['Đang chọn', 'Không chọn']) {
          final size = tester.getSize(
            find.ancestor(
              of: find.text(label),
              matching: find.byType(AnimatedContainer),
            ),
          );
          expect(size.height, greaterThanOrEqualTo(48));
        }
        expect(
          find.byKey(const ValueKey('filter-chip-check')),
          tier == PlanTier.free ? findsOneWidget : findsNothing,
        );
        final selectedWeight = tester
            .widget<Text>(find.text('Đang chọn'))
            .style!
            .fontWeight;
        expect(selectedWeight, FontWeight.w600);
      });
    }
  });

  group('B1 large text', () {
    for (final width in [320.0, 412.0]) {
      testWidgets('dial text stays in the ring at x2, ${width.toInt()} dp', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(Size(width, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          _app(
            SingleChildScrollView(
              child: LuxeSocDial(
                current: 31,
                target: 85,
                onCurrentChanged: (_) {},
                onTargetChanged: (_) {},
              ),
            ),
            scale: 2,
            width: width,
          ),
        );
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.takeException(), isNull);
        final dial = tester.getRect(find.byType(LuxeSocDial));
        final number = tester.widget<Text>(find.text('31').first);
        expect(number.style!.fontSize, 48);
        // The scale used inside is capped at 1.3.
        final context = tester.element(find.text('31').first);
        expect(MediaQuery.textScalerOf(context).scale(14), 14 * 1.3);
        for (final text in tester.widgetList<Text>(find.byType(Text))) {
          expect(text.data, isNotNull);
        }
        final rendered = tester.getRect(find.text('31').first);
        expect(dial.contains(rendered.center), isTrue);
      });

      testWidgets(
        'the ring and its numbers grow with the text, ${width.toInt()} dp',
        (tester) async {
          await tester.binding.setSurfaceSize(Size(width, 1200));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          Future<double> numberHeight(double scale) async {
            await tester.pumpWidget(
              _app(
                SingleChildScrollView(
                  child: LuxeSocDial(
                    current: 31,
                    target: 85,
                    onCurrentChanged: (_) {},
                    onTargetChanged: (_) {},
                  ),
                ),
                scale: scale,
                width: width,
              ),
            );
            await tester.pump(const Duration(milliseconds: 600));
            expect(tester.takeException(), isNull);
            final ring = tester.getRect(find.byType(LuxeSocDial));
            expect(ring.width, lessThanOrEqualTo(width));
            return tester.getRect(find.text('31').first).height;
          }

          final normal = await numberHeight(1.0);
          final large = await numberHeight(2.0);
          if (width >= 400) {
            expect(large / normal, greaterThanOrEqualTo(1.25));
          } else {
            expect(large, greaterThanOrEqualTo(normal));
          }
        },
      );

      testWidgets('day header wraps, not truncated, x2, ${width.toInt()} dp', (
        tester,
      ) async {
        await tester.pumpWidget(
          _app(
            const HistoryDayHeader(
              label: 'Thứ Sáu, 27/11',
              totalWh: 2280,
              count: 1,
            ),
            scale: 2,
            width: width,
          ),
        );
        final title = find.text('THỨ SÁU, 27/11');
        final summary = find.textContaining('1 phiên');
        expect(title, findsOneWidget);
        expect(summary, findsOneWidget);
        for (final finder in [title, summary]) {
          final text = tester.widget<Text>(finder);
          expect(text.overflow, isNot(TextOverflow.ellipsis));
          expect(text.maxLines, isNull);
        }
        expect(
          tester.getTopLeft(summary).dy,
          greaterThan(tester.getBottomLeft(title).dy - 1),
          reason: 'two lines',
        );
        expect(tester.takeException(), isNull);
      });

      for (final count in [7, 120]) {
        testWidgets(
          'bell badge ($count) stays inside the button, right of the icon '
          'centre at x2, ${width.toInt()} dp',
          (tester) async {
            await tester.pumpWidget(
              _app(
                Center(
                  child: NotificationBell(
                    unreadCount: count,
                    energyMode: true,
                    onTap: () {},
                  ),
                ),
                scale: 2,
                width: width,
              ),
            );
            await tester.pump(const Duration(milliseconds: 500));
            final icon = tester.getRect(
              find.byIcon(Icons.notifications_rounded),
            );
            final button = tester.getRect(find.byType(Ink).first);
            final badge = tester.getRect(
              find
                  .ancestor(
                    of: find.text(count > 99 ? '99+' : '$count'),
                    matching: find.byType(Container),
                  )
                  .first,
            );
            expect(
              button.contains(badge.topLeft) &&
                  button.contains(badge.bottomRight),
              isTrue,
              reason: 'badge $badge outside button $button',
            );
            expect(badge.left, greaterThanOrEqualTo(icon.center.dx));
          },
        );
      }
    }
  });

  group('B2 no Material Switch left', () {
    test('app/lib has no Switch( other than LuxeSwitch(', () {
      final offenders = <String>[];
      final pattern = RegExp(r'(?<![A-Za-z0-9_])Switch\(');
      for (final file in Directory('lib').listSync(recursive: true)) {
        if (file is! File || !file.path.endsWith('.dart')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (pattern.hasMatch(lines[i]) &&
              !lines[i].trimLeft().startsWith('//')) {
            offenders.add('${file.path}:${i + 1}');
          }
        }
      }
      expect(offenders, isEmpty);
    });

    test('the Aurora row is a LuxeSwitch with its own label', () {
      final source = File(
        'lib/features/settings/appearance_screen.dart',
      ).readAsStringSync();
      expect(source, contains("semanticLabel: 'Màu Aurora chuyển động'"));
    });
  });
}
