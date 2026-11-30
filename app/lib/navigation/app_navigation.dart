import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/providers/app_providers.dart';
import '../core/services/assistant_context_coordinator.dart';
import '../core/theme/luxe_theme.dart';
import '../core/widgets/offline_dock.dart';
import '../core/widgets/app_navigation_bar.dart';
import '../core/widgets/app_popup.dart';
import '../core/widgets/app_tab_stack.dart';
import '../core/widgets/vehicle_switcher.dart';
import '../core/widgets/global_charging_pill.dart';
import '../core/widgets/floating_battery_bot.dart';
import '../features/smart_charging/night_nudge_scheduler.dart';
import '../features/notifications/notification_center_screen.dart';
import '../core/services/guide_registry.dart';
import '../core/services/dashboard_preferences_service.dart';
import '../core/services/guide_tour_coordinator.dart';
import '../core/widgets/coach_mark_overlay.dart';
import '../features/overview/widgets/dashboard_customization_sheet.dart';
import '../features/overview/overview_screen.dart';
import '../features/charge/charge_screen.dart';
import '../features/more/more_screen.dart';
import '../features/utilities/utilities_screen.dart';
import '../core/services/screen_tour.dart';
import '../features/premium/plan_tag.dart';
import '../core/theme/plan_style.dart';
import '../core/services/auth_service.dart';
import '../features/auth/auth_gate.dart';
import '../features/settings/privacy_consent.dart';

final guideTourCoordinatorProvider = Provider<GuideTourCoordinator>((ref) {
  final coordinator = GuideTourCoordinator();
  ref.onDispose(coordinator.dispose);
  return coordinator;
});

/// Unified App Navigation — PLAN1 sync
/// - Unified AppBar với notification bell
/// - Riverpod tab state (thay GlobalKey)
/// - Pull-to-refresh coordinator
class AppNavigation extends ConsumerStatefulWidget {
  const AppNavigation({super.key});

  @override
  ConsumerState<AppNavigation> createState() => _AppNavigationState();

  /// Navigate to a tab ([AppTab]: Tổng quan, Sạc pin, Tiện ích, Cài đặt).
  /// Dùng context để truy cập Riverpod
  static void navigateToTab(BuildContext context, int index) {
    if (index >= 0 && index < AppTab.count) {
      // Sử dụng ProviderScope container để update state
      ProviderScope.containerOf(
        context,
        listen: false,
      ).read(currentTabProvider.notifier).state = index;
    }
  }

  /// Reveal the authenticated root shell from a pushed help route. Selecting
  /// a hidden tab alone leaves Guide/BatteryBot obscuring the destination.
  /// This helper only navigates; it never dispatches charging operations.
  static bool openTab(BuildContext context, int index) {
    if (!context.mounted || index < 0 || index >= AppTab.count) return false;
    navigateToTab(context, index);
    Navigator.of(context).popUntil((route) => route.isFirst);
    return true;
  }

  static bool replayOverviewTour(BuildContext context) {
    final coordinator = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(guideTourCoordinatorProvider);
    if (!openTab(context, 0)) return false;
    coordinator.replay();
    return true;
  }
}

class _AppNavigationState extends ConsumerState<AppNavigation> {
  // Tab screens — wrap với RefreshIndicator
  late final List<Widget> _screens;
  StreamSubscription<User?>? _authSubscription;
  String? _boundUid;
  bool _guideShown = false;
  late final GuideTourCoordinator _guide;
  DashboardPreferencesService? _guidePreferences;

  @override
  void initState() {
    super.initState();
    final uid = FirebaseAuth.instance.currentUser?.uid;
    _boundUid = uid;
    _guide = ref.read(guideTourCoordinatorProvider);
    _guide.dismissOverlay = CoachMarkOverlay.dismissActive;
    _guide.entryIsActive = CoachMarkOverlay.isActive;
    _guide.activateAccount(uid);
    _guide.onReplay = () {
      // QA 135: replaying the guide also brings back each screen's guide.
      unawaited(ScreenTour.reset());
      unawaited(_tryShowFirstRunGuide(manual: true));
    };
    _guidePreferences = ref.read(dashboardPreferencesProvider);
    _guidePreferences!.addListener(_onGuidePreferencesChanged);
    if (uid != null) {
      unawaited(ref.read(dashboardPreferencesProvider).initializeForUser(uid));
      unawaited(ref.read(activeChargingSessionProvider).bindUser(uid));
    }
    _authSubscription = FirebaseAuth.instance.userChanges().listen((user) {
      final nextUid = user?.uid;
      if (nextUid == _boundUid) return;
      _boundUid = nextUid;
      _guide.activateAccount(nextUid);
      _guideShown = false;
      if (nextUid != null && mounted) {
        unawaited(
          ref.read(dashboardPreferencesProvider).initializeForUser(nextUid),
        );
        unawaited(ref.read(activeChargingSessionProvider).bindUser(nextUid));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(_tryShowFirstRunGuide());
          _askPrivacy();
        });
      }
    });
    _screens = [
      // Overview and Charge (with its History) own their refresh
      // indicators. Wrapping them here created two pull-to-refresh spinners.
      OverviewScreen(), // AppTab.overview
      ChargeScreen(), // AppTab.charge: Sạc AI | Theo giờ | Lịch sử
      UtilitiesScreen(), // AppTab.utilities (QA 140)
      _RefreshableTab(child: MoreScreen()), // AppTab.settings
    ];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_tryShowFirstRunGuide());
      _askPrivacy();
    });
  }

  /// QA 140: an account that has not accepted the current privacy policy is
  /// asked once after sign-in (the guide waits behind the sheet).
  String? _privacyAskedFor;

  void _askPrivacy() {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || _privacyAskedFor == uid || !mounted) return;
    _privacyAskedFor = uid;
    unawaited(
      PrivacyConsent.askIfNeeded(context, onSignOut: _signOutAfterRefusal),
    );
  }

  Future<void> _signOutAfterRefusal() async {
    // QA 143: sign-out unmounts the shell; reset through the container.
    final container = ProviderScope.containerOf(context, listen: false);
    final navigator = Navigator.of(context, rootNavigator: true);
    await AuthService().signOut();
    container.read(selectedVehicleIdProvider.notifier).state = '';
    container.read(currentTabProvider.notifier).state = AppTab.overview;
    if (!navigator.mounted) return;
    unawaited(
      navigator.pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const AuthGate()),
        (_) => false,
      ),
    );
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    _guidePreferences?.removeListener(_onGuidePreferencesChanged);
    _guide.cancel();
    _guide.onReplay = null;
    super.dispose();
  }

  void _onGuidePreferencesChanged() {
    if (mounted) unawaited(_tryShowFirstRunGuide());
  }

  Future<void> _tryShowFirstRunGuide({bool manual = false}) async {
    // QA 170 R-10 (owner's choice): the Overview's "Việc tiếp theo" card
    // points at the first thing to do; the 4-step tour opens only when asked
    // for (Xem lại hướng dẫn).
    if (!manual) return;
    if (!mounted) return;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    final preferences = ref.read(dashboardPreferencesProvider);
    await preferences.initializeForUser(uid);
    // QA 135: also once on every install (a reinstall shows it again).
    final installReplay = !await ScreenTour.seen(
      ScreenTour.overviewInstall,
      uid: uid,
    );
    if (!mounted ||
        _boundUid != uid ||
        FirebaseAuth.instance.currentUser?.uid != uid ||
        preferences.uid != uid ||
        (!manual &&
            (_guideShown ||
                (!preferences.shouldAutoShow(GuideRegistry.overviewTourId) &&
                    !installReplay)))) {
      return;
    }
    bool sameAccount() =>
        mounted &&
        _boundUid == uid &&
        FirebaseAuth.instance.currentUser?.uid == uid &&
        preferences.uid == uid;
    _guide.request(
      uid: uid,
      manual: manual,
      ready: () =>
          sameAccount() &&
          ModalRoute.of(context)?.isCurrent == true &&
          ref.read(currentTabProvider) == 0 &&
          !AppPopup.safetyNoticeVisible &&
          GuideRegistry.getOverviewTourSteps().every(
            (step) => step.anchorKey.currentContext != null,
          ),
      show: () {
        if (!sameAccount()) return null;
        final entry = CoachMarkOverlay.show(
          context: context,
          overlay: Navigator.of(context).overlay,
          steps: GuideRegistry.getOverviewTourSteps(),
          showDontShowAgain: !manual,
          onFinish: () {
            unawaited(
              ScreenTour.markSeen(ScreenTour.overviewInstall, uid: uid),
            );
            if (!manual && sameAccount()) {
              unawaited(
                preferences.markTourCompleted(GuideRegistry.overviewTourId),
              );
            }
          },
          onSkip: () {
            unawaited(
              ScreenTour.markSeen(ScreenTour.overviewInstall, uid: uid),
            );
            if (!manual && sameAccount()) {
              unawaited(
                preferences.markTourDismissed(GuideRegistry.overviewTourId),
              );
            }
          },
          onDontShowAgain: (dontShow) {
            if (!manual && dontShow && sameAccount()) {
              unawaited(
                preferences.markTourDismissed(GuideRegistry.overviewTourId),
              );
            }
          },
        );
        if (entry != null) _guideShown = true;
        return entry;
      },
    );
  }

  /// QA 135: the first visit of a tab shows its guide (after Overview's).
  void _maybeScreenTour(int tab) {
    final (String? id, List<CoachMarkStep> steps) = switch (tab) {
      AppTab.charge
          when ref.read(chargeSectionProvider) == ChargeSection.history =>
        (ScreenTour.history, GuideRegistry.historyTourSteps()),
      AppTab.charge => (ScreenTour.charge, GuideRegistry.chargeTourSteps()),
      AppTab.utilities => (
        ScreenTour.utilities,
        GuideRegistry.utilitiesTourSteps(),
      ),
      AppTab.settings => (
        ScreenTour.settings,
        GuideRegistry.settingsTourSteps(),
      ),
      _ => (null, const <CoachMarkStep>[]),
    };
    if (id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(currentTabProvider) == tab) {
        unawaited(ScreenTour.maybeShow(context, id, steps));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // Restore the last selected vehicle once at the app shell boundary so all
    // tabs share the same vehicle context before rendering scoped data.
    ref.watch(vehicleContextRestoreProvider);
    final currentIndex = ref.watch(currentTabProvider);
    ref.listen<int>(currentTabProvider, (previous, next) {
      if (previous != next) _maybeScreenTour(next);
    });
    // Lịch sử is a section of Sạc pin now; its guide shows on first open.
    ref.listen<ChargeSection>(chargeSectionProvider, (previous, next) {
      if (previous != next && next == ChargeSection.history) {
        _maybeScreenTour(AppTab.charge);
      }
    });

    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarColor: AppNavigationBar.railColor,
        systemNavigationBarIconBrightness: Brightness.light,
        systemNavigationBarDividerColor: AppNavigationBar.railColor,
      ),
    );

    return PopScope(
      canPop: currentIndex == 0,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && currentIndex != 0) {
          ref.read(currentTabProvider.notifier).state = 0;
        }
      },
      child: Scaffold(
        backgroundColor: LuxeColors.background,
        appBar: _buildUnifiedAppBar(context, currentIndex),
        // QA 161: "Ngoại tuyến · cập nhật lúc …" under the bar on every tab.
        body: OfflineStamped(
          child: Stack(
            children: [
              NotificationListener<ScrollNotification>(
                onNotification: (scrollInfo) {
                  final bot = ref.read(assistantContextCoordinatorProvider);
                  final vertical = scrollInfo.metrics.axis == Axis.vertical;
                  if (scrollInfo is UserScrollNotification) {
                    if (scrollInfo.direction == ScrollDirection.reverse) {
                      bot.setDocked(true);
                      if (vertical) bot.setScrollingAway(true);
                    } else if (scrollInfo.metrics.pixels <= 20) {
                      bot.setDocked(false);
                      bot.setScrollingAway(false);
                    } else if (scrollInfo.direction ==
                        ScrollDirection.forward) {
                      // QA 151: mid-page it comes back tucked into the edge
                      // (it used to return full size over the cards); only
                      // the top of the page gives it its full button.
                      bot.setDocked(true);
                      bot.setScrollingAway(false);
                    }
                  } else if (scrollInfo is ScrollEndNotification && vertical) {
                    bot.setScrollingAway(false);
                  }
                  return false;
                },
                child: AppTabStack(index: currentIndex, children: _screens),
              ),
              const FloatingBatteryBot(),
              const NightNudgeHost(),
              FirstReadingGuideTrigger(
                onReady: (steps) => unawaited(
                  ScreenTour.maybeShow(context, ScreenTour.charge, steps),
                ),
              ),
            ],
          ),
        ),
        // QA 149: the charging pill sits in its own strip above the tabs
        // instead of floating over the page (it covered the Overview's
        // middle card).
        bottomNavigationBar: OfflineDockInset(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const GlobalChargingPill(),
              AppNavigationBar(
                selectedIndex: currentIndex,
                onSelected: (index) {
                  if (currentIndex != index) {
                    HapticFeedback.selectionClick();
                  }
                  AppPopup.clearShownErrors();
                  ref.read(currentTabProvider.notifier).state = index;
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Unified AppBar cho tất cả tabs — PLAN1
  PreferredSizeWidget _buildUnifiedAppBar(
    BuildContext context,
    int currentIndex,
  ) {
    final tabTitles = ['Tổng quan', 'Sạc pin', 'Tiện ích', 'Cài đặt'];
    const energyMode = true;

    final titleSwap = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 360);

    return AppBar(
      backgroundColor: LuxeColors.background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleSpacing: 20,
      // The title crossfades and rises with the tab, like the content below.
      title: AnimatedSwitcher(
        duration: titleSwap,
        switchInCurve: LuxeMotion.enter,
        switchOutCurve: LuxeMotion.exit,
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.centerLeft,
          children: [...previous, ?current],
        ),
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.25),
              end: Offset.zero,
            ).animate(animation),
            child: child,
          ),
        ),
        child: FittedBox(
          key: ValueKey('shell-title-$currentIndex'),
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                tabTitles[currentIndex],
                maxLines: 1,
                softWrap: false,
                style: const TextStyle(
                  color: LuxeColors.text,
                  fontSize: 22,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.4,
                ),
              ),
              // QA 136: the plan's tag on the Overview title.
              if (currentIndex == 0) ...[
                const SizedBox(width: 8),
                const CurrentPlanTag(key: ValueKey('overview-plan-tag')),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (currentIndex == 0) ...[
          _GlassAction(
            key: GuideRegistry.keyCustomizeDashboard,
            tooltip: 'Tùy chỉnh Tổng quan',
            // QA 169: sliders read as settings; this rearranges the page.
            icon: Icons.dashboard_customize_rounded,
            onTap: () => DashboardCustomizationSheet.show(context),
          ),
          const SizedBox(width: 6),
        ],
        VehicleSwitcher(key: GuideRegistry.keyVehicleSwitcher),
        // Notification bell with badge
        // Shared provider (Task 125): the Notification Center invalidates it
        // after read/delete, so the badge drops at once instead of a new
        // one-shot stream on every app-bar rebuild.
        Consumer(
          builder: (context, ref, _) {
            final uid = FirebaseAuth.instance.currentUser?.uid;
            final unreadCount = uid == null
                ? 0
                : ref.watch(unreadCountProvider(uid)).valueOrNull ?? 0;
            return NotificationBell(
              unreadCount: unreadCount,
              energyMode: energyMode,
              onTap: () => _openNotificationCenter(context),
            );
          },
        ),
        const SizedBox(width: 14),
      ],
    );
  }

  void _openNotificationCenter(BuildContext context) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => NotificationCenterScreen()),
    );
  }
}

/// Widget wrap tab content với pull-to-refresh — PLAN1
class _RefreshableTab extends ConsumerWidget {
  final Widget child;

  const _RefreshableTab({required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final refreshCoordinator = ref.watch(appRefreshCoordinatorProvider);

    return RefreshIndicator(
      onRefresh: () => refreshCoordinator.refreshAll(),
      color: context.planAccent,
      backgroundColor: LuxeColors.raised,
      displacement: 60,
      child: child,
    );
  }
}

/// Round glass action in the shell bar (48dp target, hairline rim).
class _GlassAction extends StatelessWidget {
  const _GlassAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.iconColor = LuxeColors.platinum,
    this.badge,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final Color iconColor;
  final Widget? badge;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: Material(
      type: MaterialType.transparency,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Ink(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: LuxeColors.glass,
            border: Border.all(color: LuxeColors.hairline),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(icon, size: 21, color: iconColor),
              // QA 171 B1: out at the corner, so a wider badge ('99+') covers
              // little of the bell.
              if (badge != null) Positioned(top: 5, right: 4, child: badge!),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Notification bell with an emerald unread badge that pops in once.
class NotificationBell extends StatelessWidget {
  final int unreadCount;
  final bool energyMode;
  final VoidCallback onTap;

  const NotificationBell({
    super.key,
    required this.unreadCount,
    required this.energyMode,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final pop = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 320);
    return Semantics(
      button: true,
      label: unreadCount > 0 ? 'Thông báo, $unreadCount chưa đọc' : 'Thông báo',
      excludeSemantics: true,
      onTap: onTap,
      child: _GlassAction(
        icon: unreadCount > 0
            ? Icons.notifications_rounded
            : Icons.notifications_none_rounded,
        iconColor: unreadCount > 0 ? LuxeColors.text : LuxeColors.platinum,
        tooltip: unreadCount > 0
            ? '$unreadCount thông báo mới'
            : 'Trung tâm thông báo',
        onTap: onTap,
        badge: AnimatedScale(
          duration: pop,
          curve: Curves.easeOutBack,
          scale: unreadCount > 0 ? 1 : 0,
          // QA 171 B1: a fixed small size anchored at the top-right corner
          // ('99+' fits by shrinking, never by growing over the bell).
          child: Container(
            width: unreadCount > 99 ? 18 : 16,
            height: 16,
            padding: const EdgeInsets.symmetric(horizontal: 2),
            decoration: BoxDecoration(
              color: context.planAccent,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: LuxeColors.background, width: 1.5),
              boxShadow: [
                BoxShadow(color: context.planAccentGlow, blurRadius: 8),
              ],
            ),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  unreadCount > 99 ? '99+' : '$unreadCount',
                  // QA 171 B1: the badge keeps its size at large text (it
                  // grew over the bell at ×2).
                  textScaler: TextScaler.noScaling,
                  style: const TextStyle(
                    color: Color(0xFF04140D),
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                    height: 1.1,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// QA 171 A7: the first reading saved from inside the Sạc pin tab brings the
/// guide's targets in; the guide starts then, not on the next visit.
///
/// The vehicle changes while the reading sheet is still on top and before the
/// dial is laid out, so a single check right then found a route above the tab
/// or missing targets and gave up. From the change on this waits (about 3
/// seconds, every 250 ms) until no route covers the shell and every target of
/// the Charge guide is laid out, then calls [onReady] once. It stops when the
/// owner leaves the tab; the entry check covers the next visit.
class FirstReadingGuideTrigger extends ConsumerStatefulWidget {
  const FirstReadingGuideTrigger({super.key, required this.onReady});

  final void Function(List<CoachMarkStep> steps) onReady;

  static const interval = Duration(milliseconds: 250);
  static const maxTicks = 12;

  @override
  ConsumerState<FirstReadingGuideTrigger> createState() =>
      _FirstReadingGuideTriggerState();
}

class _FirstReadingGuideTriggerState
    extends ConsumerState<FirstReadingGuideTrigger> {
  Timer? _retry;

  void _start() {
    _retry?.cancel();
    var ticks = 0;
    _retry = Timer.periodic(FirstReadingGuideTrigger.interval, (timer) {
      if (!mounted ||
          ref.read(currentTabProvider) != AppTab.charge ||
          ++ticks > FirstReadingGuideTrigger.maxTicks) {
        timer.cancel();
        return;
      }
      if (ModalRoute.of(context)?.isCurrent == false) return;
      final steps = GuideRegistry.chargeTourSteps();
      final laidOut = steps.every((step) {
        final box = step.anchorKey.currentContext?.findRenderObject();
        return box is RenderBox && box.hasSize;
      });
      if (!laidOut) return;
      timer.cancel();
      widget.onReady(steps);
    });
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(
      vehicleContextProvider.select(
        (context) => context.vehicle?.hasBatteryData == true,
      ),
      (previous, next) {
        if (previous == false &&
            next &&
            ref.read(currentTabProvider) == AppTab.charge) {
          _start();
        }
      },
    );
    return const SizedBox.shrink();
  }
}
