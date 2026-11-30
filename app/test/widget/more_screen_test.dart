import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vinfast_battery/core/constants/beta_capabilities.dart';
import 'package:vinfast_battery/features/more/more_screen.dart';

void main() {
  testWidgets('MoreScreen renders Driver Profile Hub sections properly', (
    tester,
  ) async {
    // QA 135 added the Premium banner under the profile card.
    await tester.binding.setSurfaceSize(const Size(412, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: Scaffold(body: MoreScreen())),
      ),
    );

    // Allow entrance animations to settle
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byKey(const ValueKey('more-premium-banner')), findsOneWidget);

    // Section headers
    expect(find.text('PHƯƠNG TIỆN & SẠC'), findsOneWidget);
    expect(
      find.text(
        BetaCapabilities.advancedAi ? 'HỆ THỐNG & TRÍ TUỆ AI' : 'HỆ THỐNG',
      ),
      findsOneWidget,
    );
    expect(find.text('HỖ TRỢ & TÀI KHOẢN'), findsOneWidget);

    // Key action tiles
    expect(find.text('Xe của tôi'), findsOneWidget);
    expect(find.text('Ổ Shelly'), findsOneWidget);
    expect(
      find.text('Trợ lý AI & Dự báo Pin'),
      BetaCapabilities.advancedAi ? findsOneWidget : findsNothing,
    );
    // QA 140: features moved to Tiện ích; Cài đặt keeps settings only.
    for (final moved in ['Lộ trình', 'Bảo dưỡng', 'Thành tựu', 'AI cá nhân']) {
      expect(find.text(moved), findsNothing, reason: moved);
    }
    // QA 171 C15: the page is gone; its rows are in this tab.
    expect(find.text('Cài đặt hệ thống'), findsNothing);
    expect(find.text('Hướng dẫn sử dụng'), findsOneWidget);
    expect(find.textContaining('Cứu hộ 24/7'), findsNothing);
    expect(find.text('Trung tâm thông báo'), findsOneWidget);

    // Sign out button & branding footer
    // QA 170 R-20: one Bot entry; Giao diện and Thông báo đẩy one level up.
    expect(find.text('Pinova Bot'), findsOneWidget);
    expect(find.text('Giao diện'), findsOneWidget);
    expect(find.text('Thông báo đẩy'), findsOneWidget);
    expect(find.text('Pinova Bot đang nhớ gì'), findsNothing);
    // QA 141: the version comes from the installed package (none in tests).
    await tester.scrollUntilVisible(
      find.text('Hệ sinh thái quản lý & tối ưu năng lượng xe điện'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Đăng xuất tài khoản'), findsOneWidget);
  });
}
