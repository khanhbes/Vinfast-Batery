import 'dart:async';

import '../charge_monitor/charge_monitor_screen.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/beta_capabilities.dart';
import '../../core/providers/app_providers.dart';
import '../../core/providers/entitlement_provider.dart';
import '../../core/utils/number_text.dart';
import '../../core/services/guide_registry.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/luxe_expand_route.dart';
import '../../core/widgets/luxe_settings.dart';
import '../../core/widgets/floating_battery_bot.dart';
import '../../data/models/entitlement.dart';
import '../../data/models/maintenance_task_model.dart';
import '../../data/models/vehicle_model.dart';
import '../../data/models/vehicle_learning_status.dart';
import '../../data/repositories/maintenance_repository.dart';
import '../../data/services/range_estimator.dart';
import '../achievements/achievements_screen.dart';
import '../achievements/controllers/achievements_controller.dart';
import '../achievements/models/achievement.dart';
import '../battery_monitor/battery_health_screen.dart';
import '../battery_monitor/charge_habits_screen.dart';
import '../maintenance/maintenance_screen.dart';
import '../more/widgets/luxe_tile_grid.dart';
import '../settings/personal_ai_settings_screen.dart';
import '../smart_charging/night_charging_screen.dart';
import '../tips/tip_library.dart';
import '../tips/tips_screen.dart';
import '../trip_planner/trip_planner_wrapper.dart';
import 'utility_tile_cache.dart';

/// The vehicle's maintenance milestones for the Bảo dưỡng tile (QA 170).
/// The same Firestore query as the Bảo dưỡng screen, so the SDK shares one
/// listener between them.
final utilitiesMaintenanceProvider = StreamProvider.autoDispose
    .family<List<MaintenanceTaskModel>, String>((ref, vehicleId) {
      if (vehicleId.isEmpty) return Stream.value(const []);
      try {
        if (Firebase.apps.isEmpty) return Stream.value(const []);
      } on Object {
        return Stream.value(const []);
      }
      return MaintenanceRepository.watchMaintenanceTasks(vehicleId);
    });

/// QA 170 (owner's choice): a tile shows a number the phone already has.
abstract final class UtilitiesTileText {
  /// "Đi được khoảng 45 km": the range of the Overview (QA 129), only once
  /// the learned model answered (QA 141), else null.
  static String? range(
    VehicleModel? vehicle,
    LearnedModels? learned,
    int? live,
  ) {
    if (vehicle == null || learned == null) return null;
    final estimate = estimateRange(
      vehicle,
      socOverride: live?.toDouble(),
      learned: learned.trip,
    );
    return estimate == null ? null : 'Đi được khoảng ${estimate.km.round()} km';
  }

  /// What the charge estimate learned so far, or null without an answer.
  static String? personalAi(VehicleLearningStatus? status) {
    if (status == null) return null;
    if (!status.consentEnabled) return 'Đang tắt quyền học';
    final tag = status.chargeLearningTag;
    if (tag != null) return tag;
    final learning = status.charge.raw['learning'];
    final charges = learning is Map ? learning['charges'] : null;
    final count = charges is num ? charges.toInt() : 0;
    return count > 0 ? 'Đã học từ $count lần sạc' : null;
  }

  /// The milestone that needs the owner first, or null without one.
  static String? maintenance(
    List<MaintenanceTaskModel>? tasks,
    int? odo, {
    required DateTime now,
  }) {
    final pending = [
      for (final task in tasks ?? const <MaintenanceTaskModel>[])
        if (!task.isCompleted) task,
    ]..sort((a, b) => a.targetOdo.compareTo(b.targetOdo));
    if (pending.isEmpty) return null;
    final km = odo ?? 0;
    final overdue = [
      for (final task in pending)
        if (task.isOverdue(km, now: now)) task,
    ];
    if (overdue.length > 1) return '${overdue.length} mốc đã quá hạn';
    if (overdue.length == 1) return 'Đã quá hạn · ${overdue.single.title}';
    for (final task in pending) {
      if (task.isDueSoon(km, now: now)) {
        return 'Sắp đến hạn · ${task.title}';
      }
    }
    return 'Mốc kế ở ${groupThousands(pending.first.targetOdo)} km';
  }

  /// "Hôm nay: …" from [TipLibrary.today], the same tip as Pinova Bot and
  /// Mẹo nhỏ (QA 164), once the library is loaded.
  static String? todayTip(TipLibrary tips, VehicleModel? vehicle) {
    if (!tips.loaded) return null;
    final tip = tips.today(
      now: DateTime.now(),
      leadAcid: TipLibrary.leadAcidOf(vehicle),
      batteryPercent: vehicle?.hasBatteryData == true
          ? vehicle!.currentBattery
          : null,
    );
    return tip == null ? null : 'Hôm nay: ${tip.title}';
  }
}

/// Tab Tiện ích (QA 140): the features that used to sit in Cài đặt. Tiles
/// outside the plan are greyed and only their tag opens Pinova Premium; each
/// screen still checks the plan itself (PremiumRequired).
class UtilitiesScreen extends ConsumerWidget {
  const UtilitiesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final vehicleContext = ref.watch(vehicleContextProvider);
    final achievements = ref.watch(achievementsControllerProvider);
    // QA 141: a live figure on the tile, not only a description.
    final selectedId = ref.watch(selectedVehicleIdProvider);
    final health = selectedId.isEmpty
        ? null
        : ref.watch(batteryHealthProvider(selectedId)).valueOrNull;
    final verdict = health == null ? null : HealthVerdict.of(health);
    final healthPct = verdict?.pct;
    final vehicle = vehicleContext.vehicle;
    final learned = selectedId.isEmpty
        ? null
        : ref.watch(learnedModelsProvider(selectedId)).valueOrNull;
    // While charging, the live estimate (QA 149), as on the Overview.
    final live = selectedId.isEmpty
        ? null
        : ref.watch(chargingEstimateProvider(selectedId));
    final rangeText = UtilitiesTileText.range(vehicle, learned, live);
    final aiText = UtilitiesTileText.personalAi(learned?.status);
    final maintenanceText = UtilitiesTileText.maintenance(
      selectedId.isEmpty
          ? null
          : ref.watch(utilitiesMaintenanceProvider(selectedId)).valueOrNull,
      vehicle?.hasOdoData == true ? vehicle!.currentOdo : null,
      now: DateTime.now(),
    );
    // QA 171 C4: the last line each page found, kept on the phone.
    String? cached(String tile) => selectedId.isEmpty
        ? null
        : ref
              .watch(
                utilityTileCacheProvider((vehicleId: selectedId, tile: tile)),
              )
              .valueOrNull;
    // A locked tile keeps today's description (QA 171 C4).
    final nightAllowed = ref
        .watch(entitlementProvider)
        .allows(PremiumFeature.nightCharging);
    final habitsText = cached(UtilityTileCache.habits);
    final monitorText = cached(UtilityTileCache.monitor);
    final nightText = nightAllowed ? cached(UtilityTileCache.night) : null;
    final tips = TipLibrary.instance;
    if (!tips.loaded) unawaited(tips.load());

    void push(Widget page) => Navigator.push(
      context,
      LuxeExpandRoute<void>(
        builder: (_) => page,
        origin: LuxeExpandOrigin.take(),
      ),
    );

    /// The vehicle the feature works on, or a hint to pick one.
    String? vehicleId() {
      final id = ref.read(selectedVehicleIdProvider);
      if (id.isEmpty) {
        AppPopup.showWarning('Hãy chọn xe trước');
        return null;
      }
      return id;
    }

    return Theme(
      data: LuxeTheme.of(context),
      child: Stack(
        fit: StackFit.expand,
        children: [
          const LuxeBackdrop(),
          ListView(
            padding: const EdgeInsets.fromLTRB(
              16,
              10,
              16,
              FloatingBatteryBot.clearance,
            ),
            children: [
              const LuxeSectionLabel('PIN & SẠC', dense: true),
              LuxeReveal(
                child: LuxeTileGrid(
                  compact: true,
                  tiles: [
                    LuxeTile(
                      key: GuideRegistry.keyUtilitiesHealth,
                      icon: Icons.battery_charging_full_rounded,
                      title: 'Sức khỏe pin',
                      value: healthPct == null
                          ? 'Dung lượng còn lại và dấu hiệu chai'
                          : verdict!.relative
                          ? 'Giữ ${healthPct.round()}% so với lúc đầu'
                          : 'Còn khoảng ${healthPct.round()}% '
                                'dung lượng',
                      onTap: () {
                        final id = vehicleId();
                        if (id != null) {
                          BatteryHealthScreen.open(context, ref, id);
                        }
                      },
                    ),
                    LuxeTile(
                      key: const ValueKey('utilities-habits'),
                      icon: Icons.insights_rounded,
                      title: 'Thói quen sạc',
                      value:
                          habitsText ??
                          'Đánh giá cách sạc, biểu đồ và lịch gợi ý',
                      onTap: () {
                        final id = vehicleId();
                        if (id != null) ChargeHabitsScreen.open(context, id);
                      },
                    ),
                    // QA 168: anomalies while charging, scores, settings.
                    LuxeTile(
                      key: const ValueKey('utilities-charge-monitor'),
                      icon: Icons.shield_rounded,
                      title: 'Giám sát sạc',
                      value: monitorText ?? 'Bất thường, điểm từng lần sạc',
                      onTap: () {
                        final id = vehicleId();
                        if (id != null) ChargeMonitorScreen.open(context, id);
                      },
                    ),
                    LuxeTile(
                      key: GuideRegistry.keyUtilitiesNight,
                      icon: Icons.nights_stay_rounded,
                      title: 'Sạc đêm an toàn',
                      value: nightText ?? 'Tới 80–90% đúng giờ thức dậy',
                      lockedBy: PremiumFeature.nightCharging,
                      onTap: () => NightChargingScreen.open(
                        context,
                        ref,
                        vehicleId: ref.read(selectedVehicleIdProvider),
                        // QA 170 R-02: no reading yet is unknown, not 100%.
                        currentSoc:
                            vehicleContext.vehicle?.hasBatteryData == true
                            ? vehicleContext.vehicle!.currentBattery.toDouble()
                            : null,
                        currentOdoKm: vehicleContext.vehicle?.currentOdo
                            .toDouble(),
                      ),
                    ),
                  ],
                ),
              ),
              const LuxeSectionLabel('XE, AI & MẸO', dense: true),
              LuxeReveal(
                index: 1,
                // The tip of the day arrives with the tip library.
                child: ListenableBuilder(
                  listenable: tips,
                  builder: (context, _) => LuxeTileGrid(
                    compact: true,
                    tiles: [
                      // QA 170: moved here so no tile sits alone in a row.
                      if (BetaCapabilities.tripPlanner)
                        LuxeTile(
                          key: const ValueKey('utilities-trip-planner'),
                          icon: Icons.alt_route_rounded,
                          title: 'Lộ trình',
                          value:
                              rangeText ??
                              'Chọn điểm đến, ước tính pin cần dùng',
                          lockedBy: PremiumFeature.tripEstimate,
                          onTap: () => push(const TripPlannerWrapper()),
                        ),
                      // QA 138: open on every plan (the owner's data, its
                      // switch and "delete"); only training is Ultra.
                      LuxeTile(
                        key: const ValueKey('utilities-personal-ai'),
                        icon: Icons.model_training_rounded,
                        title: 'AI cá nhân',
                        value:
                            aiText ??
                            'Dữ liệu đã thu thập, quyền học và Huấn luyện',
                        onTap: () {
                          final id = vehicleId();
                          if (id != null) {
                            push(PersonalAiSettingsScreen(vehicleId: id));
                          }
                        },
                      ),
                      LuxeTile(
                        key: const ValueKey('utilities-maintenance'),
                        icon: Icons.build_circle_rounded,
                        title: 'Bảo dưỡng',
                        value: maintenanceText ?? 'Lịch theo ODO',
                        onTap: () => push(const MaintenanceScreen()),
                      ),
                      LuxeTile(
                        key: const ValueKey('utilities-achievements'),
                        icon: Icons.workspace_premium_rounded,
                        title: 'Thành tựu',
                        value:
                            '${achievements.unlockedCount}/${achievementCatalog.length} huy hiệu',
                        accent: achievements.rank.rarity.accent,
                        onTap: () => push(const AchievementsScreen()),
                      ),
                      // QA 163 (owner's choice): every tip for riding and
                      // charging. QA 170: the last, odd tile, so it spans the
                      // row and shows the tip of the day (QA 164: one tip).
                      LuxeTile(
                        key: const ValueKey('utilities-tips'),
                        icon: Icons.lightbulb_rounded,
                        title: 'Mẹo nhỏ',
                        value:
                            UtilitiesTileText.todayTip(tips, vehicle) ??
                            'Đi xe tiết kiệm, sạc đúng cách, giữ pin bền',
                        onTap: () => push(const TipsScreen()),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
