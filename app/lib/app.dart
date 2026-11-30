import 'core/services/dev_view.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/widgets/offline_dock.dart';
import 'core/services/settings_service.dart';
import 'core/providers/appearance_provider.dart';
import 'core/providers/entitlement_provider.dart';
import 'core/theme/luxe_theme.dart';
import 'core/theme/plan_style.dart';
import 'features/premium/plan_transition_overlay.dart';
import 'core/widgets/app_popup.dart';
import 'data/services/notification_accent.dart';
import 'data/services/notification_service.dart';
import 'data/services/push_notification_service.dart';
import 'features/ai/services/learning_flow.dart';
import 'features/auth/auth_gate.dart';
import 'features/smart_charging/night_charging_screen.dart';
import 'features/support/help_center_screen.dart';
import 'navigation/app_navigation.dart';
import 'core/providers/app_providers.dart';
import 'l10n/app_localizations.dart';
import 'core/providers/firebase_ready_provider.dart';
import 'data/models/entitlement.dart';

class VinFastBatteryApp extends StatefulWidget {
  const VinFastBatteryApp({super.key});

  @override
  State<VinFastBatteryApp> createState() => _VinFastBatteryAppState();
}

class _VinFastBatteryAppState extends State<VinFastBatteryApp> {
  final SettingsService _settings = SettingsService();

  @override
  void initState() {
    super.initState();
    NotificationService().setTapHandler(_openNotification);
    PushNotificationService.instance.setDeepLinkHandler(_openPushNotification);
    // initialize() sẽ notifyListeners() ngay sau khi đọc xong prefs,
    // AnimatedBuilder dưới đây tự rebuild — không cần setState ở đây.
    _settings.initialize();
  }

  void _openPushNotification(Map<String, dynamic> data) {
    if (data['event'] == 'support_reply') {
      // QA 135: the Pinova team answered a support ticket.
      _openNotification(
        'support/${Uri.encodeComponent(data['ticketId']?.toString() ?? '')}',
      );
      return;
    }
    final sessionId = data['sessionId']?.toString();
    final vehicleId = data['vehicleId']?.toString();
    if (sessionId == null || sessionId.isEmpty) return;
    _openNotification(
      'smart_charge/session/${Uri.encodeComponent(vehicleId ?? '')}/${Uri.encodeComponent(sessionId)}',
    );
  }

  void _openNotification(String payload) {
    if (payload.startsWith('support/')) {
      final ticketId = Uri.decodeComponent(payload.substring(8));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final context = AppPopup.navigatorKey.currentContext;
        if (context == null) return;
        HelpCenterScreen.open(context, ticketId: ticketId);
      });
      return;
    }
    if (payload.startsWith('learning/')) {
      // Task 127: "enough data to train" opens AI cá nhân for that vehicle.
      final vehicleId = Uri.decodeComponent(payload.substring(9));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final context = AppPopup.navigatorKey.currentContext;
        if (context == null || vehicleId.isEmpty) return;
        TrainingReadiness.openSettings(context, vehicleId);
      });
      return;
    }
    if (payload.startsWith('night_charge/')) {
      // QA 171 A5: the 21:00 notification opens the night charging screen.
      final vehicleId = Uri.decodeComponent(payload.substring(13));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final context = AppPopup.navigatorKey.currentContext;
        if (context == null || vehicleId.isEmpty) return;
        final container = ProviderScope.containerOf(context, listen: false);
        final vehicle = container.read(vehicleProvider(vehicleId)).valueOrNull;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => NightChargingScreen(
              vehicleId: vehicleId,
              currentSoc: vehicle?.hasBatteryData == true
                  ? vehicle!.currentBattery.toDouble()
                  : null,
              currentOdoKm: vehicle?.currentOdo.toDouble(),
            ),
          ),
        );
      });
      return;
    }
    if (!payload.startsWith('smart_charge/')) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = AppPopup.navigatorKey.currentContext;
      if (context == null) return;
      final parts = payload.split('/');
      // V4 payload: smart_charge/session/<vehicleId>/<sessionId>. Legacy
      // payloads without a vehicle never guess a default vehicle; they open
      // the history tab and let the user choose the correct context.
      if (parts.length >= 2 && parts[1].startsWith('current')) {
        // Ongoing-charge notification: the Charge tab (Task 126).
        AppNavigation.navigateToTab(context, 1);
        return;
      }
      if (parts.length >= 4 && parts[1] == 'session') {
        final vehicleId = Uri.decodeComponent(parts[2]);
        final sessionId = Uri.decodeComponent(parts.sublist(3).join('/'));
        if (vehicleId.isNotEmpty && sessionId.isNotEmpty) {
          try {
            final container = ProviderScope.containerOf(context, listen: false);
            container.read(pendingSmartChargeTargetProvider.notifier).state = (
              vehicleId: vehicleId,
              sessionId: sessionId,
            );
          } on Object {
            // If the shell is not mounted yet, history still remains the safe
            // destination instead of silently selecting another vehicle.
          }
        }
      }
      AppNavigation.navigateToTab(context, 2);
    });
  }

  @override
  Widget build(BuildContext context) {
    // Lắng nghe SettingsService để theme & locale áp dụng ngay lập tức
    // mỗi khi user đổi cài đặt — không yêu cầu restart.
    return AnimatedBuilder(
      animation: _settings,
      builder: (context, _) => Consumer(builder: _app),
    );
  }

  Widget _app(BuildContext context, WidgetRef ref, Widget? _) {
    // LUXE is dark only (Task 117). QA 136: one theme per plan; Ultra's
    // moving colours run from one clock above the navigator.
    // The account is read only once Firebase is up (see firebaseReadyProvider).
    final ready = ref.watch(firebaseReadyProvider);
    final tier = ready
        ? ref.watch(entitlementProvider.select((plan) => plan.tier))
        : PlanTier.free;
    final effects =
        !ready ||
        ref.watch(appearanceProvider.select((look) => look.ultraEffects));
    final theme = LuxeTheme.data(tier: tier);
    // QA 140: Android notifications take the plan's tint too.
    if (ready) unawaited(NotificationAccent.setTier(tier));
    return MaterialApp(
      title: 'Pinova',
      debugShowCheckedModeBanner: false,
      theme: theme,
      darkTheme: theme,
      themeMode: ThemeMode.dark,

      // Localization support (Vietnamese/English per PLAN1)
      locale: _settings.getLocale(),
      supportedLocales: const [Locale('vi'), Locale('en')],
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],

      scaffoldMessengerKey: AppPopup.messengerKey,
      navigatorKey: AppPopup.navigatorKey,
      // QA 161: the offline card follows the top route (above the tabs,
      // lower on other pages, hidden under sheets).
      navigatorObservers: [OfflineDock.observer],
      // QA 140: no ambient colour flow across the app (the Premium page has
      // its own); Ultra's effects stay on interaction and real activity.
      builder: (context, child) => PlanMotionHost(
        running: false,
        effects:
            PlanStyle.forTier(tier).isUltra &&
            effects &&
            !MediaQuery.disableAnimationsOf(context),
        // QA 140: a short animation once when the plan changes.
        // QA 161: one floating offline card over every page.
        child: OfflineDock(
          // QA 165: every screen reads "Chế độ develop" from here.
          child: DevViewScope(
            child: ready
                ? PlanTransitionHost(child: child ?? const SizedBox.shrink())
                : child ?? const SizedBox.shrink(),
          ),
        ),
      ),
      home: const AuthGate(),
    );
  }
}
