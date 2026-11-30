import 'dart:async';

import '../../core/services/dev_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/app_providers.dart';
import '../../core/services/pinova_api.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/charge_confirm_control.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/widgets/luxe_settings.dart';
import '../../core/widgets/luxe_time_picker.dart';
import '../../data/models/entitlement.dart';
import '../../data/models/vehicle_model.dart';
import '../../data/services/charge_estimator.dart';
import '../../data/services/notification_service.dart';
import '../../data/services/shelly_connection_coordinator.dart';
import '../utilities/utility_tile_cache.dart';
import 'night_nudge.dart';
import 'night_nudge_scheduler.dart';
import 'smart_charger_setup_hub_screen.dart';
import '../ai/dashboard_scan_screen.dart';
import '../ai/widgets/edit_current_battery_sheet.dart';
import '../premium/premium_gate.dart';
import '../../core/theme/plan_style.dart';

/// A night plan as `/api/night-charging/<vehicle>` returns it (QA 135).
class NightPlan {
  const NightPlan({
    required this.state,
    required this.targetSoc,
    required this.wakeAt,
    this.startAt,
    this.finishBy,
    this.endsLate = false,
    this.error,
    this.resultSoc,
    this.currentSoc,
  });

  /// QA 170 R-69: the % the plan was made from (the card says it).
  final int? currentSoc;

  /// armed | started | done | cancelled | skipped | missed | failed.
  /// `done` (QA 152): the night charge has ended; [resultSoc] is what it
  /// reached (the owner's reading, else the estimate).
  final String state;
  final int targetSoc;
  final String wakeAt;
  final DateTime? startAt;
  final DateTime? finishBy;
  final bool endsLate;
  final String? error;
  final int? resultSoc;

  bool get armed => state == 'armed';

  static NightPlan? fromMap(Map<String, dynamic>? map) {
    if (map == null || map['state'] == null) return null;
    return NightPlan(
      state: map['state'].toString(),
      targetSoc: (map['targetSoc'] as num?)?.round() ?? 85,
      wakeAt: map['wakeAt']?.toString() ?? '06:30',
      startAt: DateTime.tryParse(map['startAt']?.toString() ?? '')?.toLocal(),
      finishBy: DateTime.tryParse(map['finishBy']?.toString() ?? '')?.toLocal(),
      endsLate: map['endsLate'] == true,
      error: map['error']?.toString(),
      currentSoc: (map['currentSoc'] as num?)?.round(),
      resultSoc: switch (map['result']) {
        {'endSoc': final num soc} => soc.round(),
        _ => null,
      },
    );
  }
}

class NightChargingApi {
  NightChargingApi({PinovaApi? api})
    : _api = api ?? PinovaApi(timeout: const Duration(seconds: 45));
  final PinovaApi _api;

  String _path(String vehicleId) =>
      '/api/night-charging/${Uri.encodeComponent(vehicleId)}';

  /// Null when no plan was ever made (the server answers `data: null`).
  Future<NightPlan?> get(String vehicleId) async =>
      NightPlan.fromMap(await _api.get(_path(vehicleId)));

  Future<NightPlan?> arm(
    String vehicleId, {
    required double currentSoc,
    required int targetSoc,
    required TimeOfDay wake,
  }) async => NightPlan.fromMap(
    await _api.call(
      'PUT',
      _path(vehicleId),
      body: {
        'currentSoc': currentSoc,
        'targetSoc': targetSoc,
        'wakeAt':
            '${wake.hour.toString().padLeft(2, '0')}:${wake.minute.toString().padLeft(2, '0')}',
        'confirmed': true,
      },
    ),
  );

  Future<NightPlan?> cancel(String vehicleId) async =>
      NightPlan.fromMap(await _api.delete(_path(vehicleId)));
}

final nightChargingApiProvider = Provider<NightChargingApi>(
  (ref) => NightChargingApi(),
);

/// Sạc đêm an toàn (QA 135, Ultra): charged to 80–90 % just before the owner
/// wakes, started by the server through the normal ON checks, with stricter
/// night limits (60 °C, unusual power, overtime) and an alarm-style alert.
class NightChargingScreen extends ConsumerStatefulWidget {
  const NightChargingScreen({
    super.key,
    required this.vehicleId,
    this.currentSoc,
    this.currentOdoKm,
    this.initialTarget,
    this.initialWake,
  });

  final String vehicleId;
  final double? currentSoc;
  final double? currentOdoKm;

  /// Pre-filled by Pinova Bot (QA 135); the owner still confirms.
  final int? initialTarget;
  final TimeOfDay? initialWake;

  static Future<void> open(
    BuildContext context,
    WidgetRef ref, {
    required String vehicleId,
    double? currentSoc,
    double? currentOdoKm,
  }) async {
    if (vehicleId.isEmpty) {
      AppPopup.showWarning('Hãy chọn xe trước');
      return;
    }
    if (!PremiumGate.check(context, ref, PremiumFeature.nightCharging)) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => NightChargingScreen(
          vehicleId: vehicleId,
          currentSoc: currentSoc,
          currentOdoKm: currentOdoKm,
        ),
      ),
    );
  }

  @override
  ConsumerState<NightChargingScreen> createState() =>
      _NightChargingScreenState();
}

class _NightChargingScreenState extends ConsumerState<NightChargingScreen> {
  NightPlan? _plan;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  // QA 152: the vehicle's real number. It was clamped to 75, so a scooter
  // at 88% opened this screen as 75% and offered a charge it did not need.
  late double _current = (widget.currentSoc ?? 40).clamp(0, 100).toDouble();

  /// QA 170 R-02: the vehicle has no % yet; the 40 above is only where the
  /// slider starts, so it shows "—" and says nothing about tonight.
  bool get _unknown => widget.currentSoc == null && !_currentConfirmed;

  /// The server takes a plan only from 5% under the target.
  bool get _tooHigh => !_unknown && _current > _target - 5;

  /// QA 148: the plan runs hours from now on this number, so the owner sets it.
  bool _currentConfirmed = false;
  late int _target = (widget.initialTarget ?? 85).clamp(80, 90);
  late TimeOfDay _wake =
      widget.initialWake ?? const TimeOfDay(hour: 6, minute: 30);

  NightChargingApi get _api => ref.read(nightChargingApiProvider);

  /// Where the swipe that books the plan sits (QA 170, "Hẹn lại").
  final _confirmAnchor = GlobalKey();

  /// QA 170 (owner's choice): the last plan's target and wake time again in
  /// one tap, then the % check (QA 148: tonight's number, read on the
  /// gauge). Booking stays the swipe below, like every charge start.
  Future<void> _repeatLast(NightPlan plan) async {
    final reduced = MediaQuery.disableAnimationsOf(context);
    setState(() {
      _target = plan.targetSoc.clamp(80, 90);
      final parts = plan.wakeAt.split(':');
      if (parts.length == 2) {
        _wake = TimeOfDay(
          hour: int.tryParse(parts[0]) ?? _wake.hour,
          minute: int.tryParse(parts[1]) ?? _wake.minute,
        );
      }
    });
    if (!_currentConfirmed && !await _confirmCurrent()) return;
    if (!mounted) return;
    await WidgetsBinding.instance.endOfFrame;
    final anchor = _confirmAnchor.currentContext;
    if (anchor == null || !anchor.mounted) return;
    await Scrollable.ensureVisible(
      anchor,
      alignment: 0.8,
      duration: reduced ? Duration.zero : const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    );
  }

  /// QA 141: when the plan should start and finish, from the learned Wh per
  /// 1 % and charging power (the server picks the real start). Null when
  /// nothing is learned yet.
  String? _startEstimate() {
    final learned = ref
        .watch(learnedModelsProvider(widget.vehicleId))
        .valueOrNull;
    final whPerPct = learned?.whPerPct;
    final powerW = learned?.powerW;
    if (whPerPct == null || powerW == null || _tooHigh || _unknown) {
      return null;
    }
    final minutes = ((_target - _current) * whPerPct / powerW * 60).ceil();
    final now = DateTime.now();
    var wake = DateTime(now.year, now.month, now.day, _wake.hour, _wake.minute);
    if (!wake.isAfter(now)) wake = wake.add(const Duration(days: 1));
    final finish = wake.subtract(const Duration(minutes: 20));
    final start = finish.subtract(Duration(minutes: minutes));
    // QA 170 R-54: not enough night left. The server then starts the plug at
    // once (night.py), so say that before the swipe, not a start time gone by.
    if (!start.isAfter(now)) {
      final done = now.add(Duration(minutes: minutes));
      return 'Không đủ giờ: sẽ bật ngay khi hẹn, '
          'đạt $_target% khoảng ${formatClock(done)}';
    }
    return 'Ước tính bật khoảng ${formatClock(start)}, '
        'đạt $_target% khoảng ${formatClock(finish)}';
  }

  /// QA 152: the evening offer on Tổng quan, the owner's switch.
  bool _nudge = true;

  void _setNudge(bool on) {
    setState(() => _nudge = on);
    // QA 171 A5: the 21:00 notification follows this switch at once.
    final scheduler = ref.read(nightNudgeSchedulerProvider);
    NightNudge.setEnabled(on)
        .catchError((Object _) {})
        .whenComplete(() => scheduler.request(force: true));
    if (on) {
      NotificationService()
          .canNotify()
          .then((allowed) {
            if (!allowed) {
              AppPopup.showMessage(
                'Hãy bật quyền thông báo cho Pinova để nhận nhắc.',
              );
            }
          })
          .catchError((Object _) {});
    }
  }

  /// QA 170 R-69: the last load failed, so "no plan" is not known.
  bool _loadFailed = false;

  /// While a plan is armed or running, read it again each minute so the
  /// card moves from "đã hẹn" to "đang sạc" (and to done) by itself.
  Timer? _refresh;

  void _syncRefresh() {
    final live = _plan != null && (_plan!.armed || _plan!.state == 'started');
    if (live && _refresh == null) {
      _refresh = Timer.periodic(const Duration(minutes: 1), (_) => _load());
    } else if (!live) {
      _refresh?.cancel();
      _refresh = null;
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _load();
    NightNudge.isEnabled()
        .then((on) {
          if (mounted) setState(() => _nudge = on);
        })
        .catchError((Object _) {});
  }

  Future<void> _load() async {
    try {
      final plan = await _api.get(widget.vehicleId);
      await UtilityTileCache.recordNightPlan(widget.vehicleId, plan);
      if (!mounted) return;
      setState(() {
        _plan = plan;
        _loading = false;
        _loadFailed = false;
        if (plan != null && widget.initialTarget == null) {
          _target = plan.targetSoc.clamp(80, 90);
          final parts = plan.wakeAt.split(':');
          if (parts.length == 2 && widget.initialWake == null) {
            _wake = TimeOfDay(
              hour: int.tryParse(parts[0]) ?? 6,
              minute: int.tryParse(parts[1]) ?? 30,
            );
          }
        }
      });
      _syncRefresh();
    } on PinovaApiException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = _plan == null;
        _error = error.notDeployed
            ? 'Máy chủ chưa cập nhật tính năng sạc đêm.'
            : error.offline
            ? 'Cần kết nối mạng để hẹn sạc đêm.'
            : error.message;
      });
    }
  }

  Future<bool> _confirmCurrent() async {
    var confirmed = false;
    await EditCurrentBatterySheet.show(
      context,
      initialPercent: _current,
      savedNote:
          'Sạc đêm tính năng lượng theo số này. Đọc lại trên đồng hồ xe, vì số '
          'đã lưu không trừ phần đã chạy.',
      scan: () async =>
          (await scanDashboard(context, lastOdoKm: widget.currentOdoKm))?.soc,
      onSave: (value) {
        confirmed = true;
        setState(() {
          _currentConfirmed = true;
          _current = value.clamp(0, 100).toDouble();
        });
      },
    );
    return confirmed;
  }

  bool get _shellyMissing {
    final link = ShellyConnectionCoordinator.shared.current;
    return !link.isLinked && link.serverBinding == null;
  }

  Future<void> _arm() async {
    if (!_currentConfirmed && !await _confirmCurrent()) return;
    if (!mounted || _tooHigh) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final plan = await _api.arm(
        widget.vehicleId,
        currentSoc: _current,
        targetSoc: _target,
        wake: _wake,
      );
      await UtilityTileCache.recordNightPlan(widget.vehicleId, plan);
      if (!mounted) return;
      setState(() => _plan = plan);
      unawaited(ref.read(nightNudgeSchedulerProvider).request(force: true));
      AppPopup.showSuccess(
        plan?.state == 'started'
            ? 'Đã bắt đầu sạc đêm'
            : 'Đã hẹn sạc đêm lúc ${_clock(plan?.startAt)}',
      );
    } on PinovaApiException catch (error) {
      if (mounted) {
        setState(
          () => _error = error.offline
              ? 'Cần kết nối mạng để hẹn sạc đêm.'
              : (error.message ?? 'Chưa hẹn được sạc đêm.'),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _cancel() async {
    setState(() => _busy = true);
    try {
      final plan = await _api.cancel(widget.vehicleId);
      await UtilityTileCache.recordNightPlan(widget.vehicleId, plan);
      if (mounted) setState(() => _plan = plan);
      unawaited(ref.read(nightNudgeSchedulerProvider).request(force: true));
    } on PinovaApiException catch (error) {
      AppPopup.showWarning(error.message ?? 'Chưa huỷ được.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _clock(DateTime? at) => at == null
      ? '--:--'
      : '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';

  @override
  // QA 136: however this screen is reached (a tile, Pinova Bot, a
  // notification), outside the plan it shows Pinova Premium instead.
  Widget build(BuildContext context) => PremiumRequired(
    feature: PremiumFeature.nightCharging,
    child: Builder(builder: _screen),
  );

  Widget _screen(BuildContext context) {
    final plan = _plan;
    return LuxeScaffold(
      title: 'Sạc đêm an toàn',
      // QA 170 R-69: pull to read the plan again.
      body: RefreshIndicator(
        color: context.planAccent,
        backgroundColor: LuxeColors.raised,
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
          children: [
            Text(
              DevViewScope.pick(
                context,
                'Sạc vừa đủ trước giờ bạn thức dậy.',
                'Sạc đến mức vừa đủ ngay trước khi bạn thức dậy: pin không nằm '
                    'ở mức cao suốt đêm, và ổ sạc được giám sát chặt hơn ban ngày.',
              ),
              style: LuxeText.body,
            ),
            const SizedBox(height: 16),
            if (_loading)
              Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: CircularProgressIndicator(color: context.planAccent),
                ),
              )
            else if (_loadFailed) ...[
              // QA 170 R-69: a failed read is not "no plan": the form below
              // looked like nothing was booked.
              LuxeNotice(
                key: const ValueKey('night-load-failed'),
                icon: Icons.cloud_off_rounded,
                color: LuxeColors.champagne,
                message:
                    '${_error ?? 'Chưa tải được kế hoạch sạc đêm.'} Kéo xuống '
                    'để thử lại.',
              ),
            ] else ...[
              if (plan != null && (plan.armed || plan.state == 'started'))
                _PlanCard(plan: plan, busy: _busy, onCancel: _cancel)
              else ...[
                if (plan != null && plan.state == 'done')
                  LuxeNotice(
                    key: const ValueKey('night-last-done'),
                    icon: Icons.check_circle_rounded,
                    color: LuxeColors.emerald,
                    message: plan.resultSoc == null
                        ? 'Lần sạc đêm gần nhất đã xong.'
                        : 'Lần sạc đêm gần nhất đã xong, pin khoảng '
                              '${plan.resultSoc}%.',
                  )
                else if (plan != null && plan.state != 'cancelled')
                  LuxeNotice(
                    key: const ValueKey('night-last-state'),
                    icon: Icons.history_rounded,
                    color: LuxeColors.champagne,
                    message: switch (plan.state) {
                      'missed' =>
                        'Lần hẹn trước chưa bật kịp (máy chủ bận). Hãy hẹn lại.',
                      'failed' =>
                        'Lần hẹn trước không bật được sạc. Kiểm tra ổ Shelly.',
                      'skipped' =>
                        'Lần hẹn trước không bật vì lúc đó đang có phiên sạc khác.',
                      _ => 'Lần hẹn trước chưa chạy được. Hãy hẹn lại.',
                    },
                  ),
                if (plan != null) ...[
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    key: const ValueKey('night-repeat-last'),
                    onPressed: _busy ? null : () => _repeatLast(plan),
                    icon: const Icon(Icons.replay_rounded, size: 20),
                    label: Text(
                      'Hẹn lại như lần trước: ${plan.targetSoc}%, '
                      'dậy ${plan.wakeAt}',
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
                const LuxeSectionLabel('Pin hiện tại'),
                // QA 170 R-31 (owner's choice): the same % sheet as the
                // Charge tab (with the gauge scan), not a slider of its own.
                LuxeSettingsGroup(
                  children: [
                    LuxeSettingsRow(
                      key: const ValueKey('night-current'),
                      icon: Icons.battery_std_rounded,
                      title: _unknown ? '—' : '${_current.round()}%',
                      subtitle: _currentConfirmed
                          ? 'Đã xác nhận trên đồng hồ xe'
                          : 'Chạm để nhập hoặc quét đồng hồ xe',
                      onTap: _busy ? null : () => _confirmCurrent(),
                    ),
                  ],
                ),
                const LuxeSectionLabel('Sạc đến'),
                // QA 150: the night plan stops at 80-90% (server limit); a
                // lead-acid pack wants a full charge, so say where to get one.
                if (isLeadAcidChemistry(
                  ref
                      .watch(vehicleProvider(widget.vehicleId))
                      .valueOrNull
                      ?.batteryType,
                ))
                  const Padding(
                    padding: EdgeInsets.only(bottom: 10),
                    child: LuxeNotice(
                      key: ValueKey('night-lead-acid-note'),
                      icon: Icons.info_rounded,
                      color: LuxeColors.steel,
                      message:
                          'Xe dùng ắc quy chì nên được sạc đầy. Sạc đêm dừng ở '
                          '80–90%; muốn sạc đầy, hãy dùng Sạc AI với mục tiêu 100%.',
                    ),
                  ),
                LuxeSegmented<int>(
                  key: const ValueKey('night-target'),
                  segments: const [(80, '80%'), (85, '85%'), (90, '90%')],
                  selected: _target,
                  // The current % is the owner's number: a target never
                  // changes it (it was silently lowered to target − 5).
                  onChanged: (v) => setState(() => _target = v),
                ),
                const LuxeSectionLabel('Giờ thức dậy'),
                LuxeSettingsGroup(
                  children: [
                    LuxeSettingsRow(
                      key: const ValueKey('night-wake'),
                      icon: Icons.alarm_rounded,
                      title: _clock(
                        DateTime(2000, 1, 1, _wake.hour, _wake.minute),
                      ),
                      subtitle: 'Pin đạt mục tiêu khoảng 20 phút trước giờ này',
                      onTap: _busy
                          ? null
                          : () async {
                              final picked = await showLuxeTimePicker(
                                context,
                                initialTime: _wake,
                                title: 'Giờ thức dậy',
                              );
                              if (picked != null) {
                                setState(() => _wake = picked);
                              }
                            },
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                LuxeSettingsGroup(
                  children: [
                    LuxeSettingsRow(
                      key: const ValueKey('night-nudge-switch'),
                      icon: Icons.nightlight_round,
                      title: 'Gợi ý vào buổi tối',
                      subtitle: DevViewScope.pick(
                        context,
                        'Thông báo lúc 21 giờ khi pin từ 75% trở xuống',
                        'Từ 21 giờ: thông báo và thẻ ở Tổng quan hỏi có hẹn '
                            'sạc đêm không khi pin từ 75% trở xuống',
                      ),
                      trailing: LuxeSwitch(
                        value: _nudge,
                        semanticLabel: 'Gợi ý sạc đêm vào buổi tối',
                        onChanged: _setNudge,
                      ),
                      onTap: () => _setNudge(!_nudge),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                LuxeNotice(
                  key: ValueKey('night-safety'),
                  icon: Icons.shield_moon_rounded,
                  color: context.planAccent,
                  message: DevViewScope.pick(
                    context,
                    'Tự ngắt khi ổ nóng hoặc bất thường, và báo thức cho bạn.',
                    'Ban đêm ngắt ngay khi ổ trên 60 °C (ban ngày 75 °C), khi '
                        'công suất cao bất thường, hoặc khi sạc kéo dài quá dự '
                        'đoán; mọi điện thoại của tài khoản nhận cảnh báo kêu như '
                        'báo thức. Ổ Shelly vẫn có hẹn giờ tự tắt.',
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  LuxeNotice(
                    key: const ValueKey('night-error'),
                    icon: Icons.error_outline_rounded,
                    color: LuxeColors.danger,
                    message: _error!,
                  ),
                ],
                const SizedBox(height: 16),
                if (_busy)
                  Center(
                    child: Padding(
                      padding: EdgeInsets.all(12),
                      child: CircularProgressIndicator(
                        color: context.planAccent,
                      ),
                    ),
                  )
                else ...[
                  if (_startEstimate() case final line?) ...[
                    Text(
                      line,
                      key: const ValueKey('night-estimate'),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: LuxeColors.muted,
                        fontSize: 13,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  // QA 150: said after the swipe and the % check, "Xe chưa liên
                  // kết ổ Shelly" came two steps too late.
                  if (_shellyMissing) ...[
                    const LuxeNotice(
                      key: ValueKey('night-needs-shelly'),
                      icon: Icons.power_rounded,
                      color: LuxeColors.champagne,
                      message:
                          'Sạc đêm cần ổ cắm thông minh Shelly đã liên kết với '
                          'xe này. Hãy thiết lập ổ trước khi hẹn.',
                    ),
                    Center(
                      child: TextButton.icon(
                        key: const ValueKey('night-setup-shelly'),
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const SmartChargerSetupHubScreen(),
                          ),
                        ),
                        icon: const Icon(Icons.power_rounded, size: 18),
                        label: const Text('Thiết lập ổ Shelly'),
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                  if (_tooHigh)
                    LuxeNotice(
                      key: const ValueKey('night-too-high'),
                      icon: Icons.battery_charging_full_rounded,
                      color: LuxeColors.steel,
                      message:
                          'Pin đang ${_current.round()}%, đã gần mức sạc đêm '
                          '$_target%. Sạc đêm cần pin thấp hơn mục tiêu ít nhất 5%'
                          '${_target < 90 && _current <= 85 ? ', hãy chọn mục tiêu cao hơn hoặc để hôm khác' : ', đêm nay chưa cần sạc'}'
                          '. Nếu số pin chưa đúng, chạm ô Pin hiện tại để nhập hoặc quét đồng hồ xe.',
                    )
                  else
                    // QA 141: short enough to fit (the % was cut off).
                    KeyedSubtree(
                      key: _confirmAnchor,
                      child: ChargeConfirmControl(
                        key: const ValueKey('night-confirm'),
                        label: 'Vuốt để hẹn sạc $_target%',
                        onConfirmed: _arm,
                      ),
                    ),
                ],
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    required this.plan,
    required this.busy,
    required this.onCancel,
  });
  final NightPlan plan;
  final bool busy;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final start = plan.startAt, finish = plan.finishBy;
    final running = plan.state == 'started';
    return Container(
      key: const ValueKey('night-plan-card'),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        color: LuxeColors.raised,
        border: Border.all(color: context.planAccent.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            running ? 'ĐANG SẠC ĐÊM' : 'ĐÃ HẸN SẠC ĐÊM',
            style: LuxeText.eyebrow,
          ),
          const SizedBox(height: 8),
          Text(
            'Đến ${plan.targetSoc}% trước ${plan.wakeAt}',
            style: LuxeText.title.copyWith(fontSize: 22),
          ),
          if (plan.currentSoc case final from?) ...[
            const SizedBox(height: 2),
            Text(
              'Tính từ $from% lúc hẹn',
              key: const ValueKey('night-plan-from'),
              style: LuxeText.caption,
            ),
          ],
          const SizedBox(height: 6),
          if (!running && start != null)
            Text(
              'Bắt đầu khoảng ${_NightChargingScreenState._clock(start)}'
              '${finish == null ? '' : ' · xong khoảng ${_NightChargingScreenState._clock(finish)}'}'
              '${start.difference(DateTime.now()).isNegative ? '' : ' (sau ${formatChargeDuration(start.difference(DateTime.now()))})'}',
              style: LuxeText.caption,
            ),
          if (running)
            const Text(
              'Theo dõi ở tab Sạc pin. Dừng sạc luôn bấm được ở đó.',
              style: LuxeText.caption,
            ),
          if (plan.endsLate) ...[
            const SizedBox(height: 10),
            const LuxeNotice(
              color: LuxeColors.champagne,
              icon: Icons.schedule_rounded,
              message:
                  'Đêm nay không đủ giờ: sạc bắt đầu ngay và xong sau giờ thức.',
            ),
          ],
          if (plan.armed) ...[
            const SizedBox(height: 14),
            OutlinedButton(
              key: const ValueKey('night-cancel'),
              onPressed: busy ? null : onCancel,
              child: const Text('Huỷ hẹn sạc đêm'),
            ),
          ],
        ],
      ),
    );
  }
}
