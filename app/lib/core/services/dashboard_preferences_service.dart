import 'dart:convert';
import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Danh sách 6 widget có thể tùy chỉnh trên màn hình Tổng quan
class DashboardWidgetId {
  static const quickActions = 'quick_actions';
  static const batteryStatistics = 'battery_statistics';
  static const rangePrediction = 'range_prediction';
  static const batteryHealth = 'battery_health';
  static const recentCharging = 'recent_charging';
  static const efficiencyReference = 'efficiency_reference';

  /// QA 169 (owner's choice): the stats strip, the range card and the
  /// efficiency card left Tổng quan; each number is shown once (range and
  /// km per 1 % are in the vehicle card). Their ids stay readable so old
  /// saved layouts load; unknown ids are dropped when normalised.
  static const List<String> all = [quickActions, batteryHealth, recentCharging];

  static String getTitleVi(String id) {
    switch (id) {
      case quickActions:
        return 'Hành động nhanh';
      case batteryStatistics:
        return 'Thống kê pin';
      case rangePrediction:
        return 'Dự đoán quãng đường';
      case batteryHealth:
        return 'Sức khỏe pin';
      case recentCharging:
        return 'Xu hướng sạc gần đây';
      case efficiencyReference:
        return 'Hiệu suất tiêu thụ';
      default:
        return id;
    }
  }

  static String getTitleEn(String id) {
    switch (id) {
      case quickActions:
        return 'Quick Actions';
      case batteryStatistics:
        return 'Battery Statistics';
      case rangePrediction:
        return 'Range Prediction';
      case batteryHealth:
        return 'Battery Health';
      case recentCharging:
        return 'Recent Charging';
      case efficiencyReference:
        return 'Efficiency Reference';
      default:
        return id;
    }
  }

  static String getSubtitleVi(String id) {
    switch (id) {
      case quickActions:
        return 'Lộ trình, Bảo dưỡng, Giám sát sạc và cập nhật % pin';
      case batteryStatistics:
        return 'Thẻ thông số: SoC, dung lượng, điện áp, chu kỳ sạc';
      case rangePrediction:
        return 'Ước tính khoảng cách đi được theo % pin hiện tại';
      case batteryHealth:
        return 'Sức khỏe và tình trạng lão hóa của pin';
      case recentCharging:
        return 'Biểu đồ các phiên sạc gần nhất';
      case efficiencyReference:
        return 'Mức tiêu hao năng lượng trung bình Wh/km';
      default:
        return '';
    }
  }
}

/// Dịch vụ quản lý tùy biến bố cục Dashboard & Spotlight tours
class DashboardPreferencesService extends ChangeNotifier {
  /// Scoped instances avoid a disposed singleton leaking across Riverpod
  /// containers (notably after a widget test or a hot restart). The provider
  /// owns this notifier and safely disposes it with its scope.
  DashboardPreferencesService({
    Future<SharedPreferences> Function()? loadPreferences,
  }) : _loadPreferences = loadPreferences ?? SharedPreferences.getInstance;
  final Future<SharedPreferences> Function() _loadPreferences;
  int _generation = 0;
  bool _disposed = false;
  bool _sameAccount(String? uid, int generation) =>
      !_disposed && uid != null && uid == _uid && generation == _generation;

  static const _prefOrderKey = 'dashboard_order';
  static const _prefHiddenKey = 'dashboard_hidden';
  static const _prefCompletedToursKey = 'dashboard_completed_tours';
  static const _prefUpdatedAtKey = 'dashboard_updated_at';
  static const _prefPendingToursKey = 'dashboard_pending_auto_tours';
  static const _prefDismissedToursKey = 'dashboard_dismissed_tours';
  static const overviewTourId = 'tour_overview_v2';

  List<String> _order = List.from(DashboardWidgetId.all);
  Set<String> _hidden = <String>{};
  Set<String> _completedTours = <String>{};
  Set<String> _pendingAutoTours = <String>{};
  Set<String> _dismissedTours = <String>{};
  String? _uid;
  final int _guideSchemaVersion = 2;
  // QA 170 R-58: no local save yet = oldest possible, so a fresh device
  // takes the account's saved layout instead of pushing defaults over it.
  static final String _neverSaved = DateTime.fromMillisecondsSinceEpoch(
    0,
    isUtc: true,
  ).toIso8601String();
  String _updatedAt = _neverSaved;

  bool _initialized = false;
  Timer? _remoteSyncTimer;
  bool _remoteDirty = false;
  bool get isInitialized => _initialized;

  List<String> get order => List.unmodifiable(_order);
  Set<String> get hidden => Set.unmodifiable(_hidden);
  Set<String> get completedTours => Set.unmodifiable(_completedTours);
  Set<String> get pendingAutoTours => Set.unmodifiable(_pendingAutoTours);
  Set<String> get dismissedTours => Set.unmodifiable(_dismissedTours);
  String? get uid => _uid;
  String get updatedAt => _updatedAt;

  /// Danh sách widget đang hiển thị theo đúng thứ tự tùy chỉnh
  List<String> get visibleWidgets =>
      _order.where((id) => !_hidden.contains(id)).toList();

  bool isVisible(String widgetId) => !_hidden.contains(widgetId);

  String _scopedKey(String key) => _uid == null ? key : '$key.$_uid';

  /// Rebinds the preferences service to the authenticated account. Local
  /// preferences are deliberately UID-scoped so account B cannot inherit
  /// account A's dashboard or guide state on the same device.
  Future<void> initializeForUser(String uid) async {
    if (uid.trim().isEmpty) return;
    if (_uid == uid && _initialized) return;
    if (_uid != uid) {
      _generation++;
      _remoteSyncTimer?.cancel();
      _remoteDirty = false;
    }
    _uid = uid;
    _initialized = false;
    _order = List.from(DashboardWidgetId.all);
    _hidden = <String>{};
    _completedTours = <String>{};
    _pendingAutoTours = <String>{};
    _dismissedTours = <String>{};
    _updatedAt = _neverSaved;
    await initialize();
  }

  /// Khởi tạo service: nạp từ cache cục bộ (SharedPreferences), sau đó đồng bộ ngầm Firestore
  Future<void> initialize() async {
    if (_initialized) return;
    if (_uid == null) {
      // Never read legacy/global keys while signed out: they can belong to a
      // different account on this device.
      _initialized = true;
      notifyListeners();
      return;
    }
    final uid = _uid;
    final generation = _generation;
    try {
      final prefs = await _loadPreferences();
      if (!_sameAccount(uid, generation)) return;

      final cachedOrderJson = prefs.getString(_scopedKey(_prefOrderKey));
      if (cachedOrderJson != null) {
        final decoded = List<String>.from(jsonDecode(cachedOrderJson));
        _order = _normalizeOrder(decoded);
      } else {
        _order = List.from(DashboardWidgetId.all);
      }

      final cachedHiddenJson = prefs.getString(_scopedKey(_prefHiddenKey));
      if (cachedHiddenJson != null) {
        final decoded = Set<String>.from(jsonDecode(cachedHiddenJson));
        _hidden = decoded.intersection(DashboardWidgetId.all.toSet());
        // Bảo đảm ít nhất 1 widget nội dung được hiển thị
        if (_hidden.length >= _order.length) {
          _hidden.clear();
        }
      }

      final cachedToursJson = prefs.getString(
        _scopedKey(_prefCompletedToursKey),
      );
      if (cachedToursJson != null) {
        _completedTours = Set<String>.from(jsonDecode(cachedToursJson));
      }

      final pendingToursJson = prefs.getString(
        _scopedKey(_prefPendingToursKey),
      );
      if (pendingToursJson != null) {
        _pendingAutoTours = Set<String>.from(jsonDecode(pendingToursJson));
      }
      final dismissedToursJson = prefs.getString(
        _scopedKey(_prefDismissedToursKey),
      );
      if (dismissedToursJson != null) {
        _dismissedTours = Set<String>.from(jsonDecode(dismissedToursJson));
      }

      final cachedUpdatedAt = prefs.getString(_scopedKey(_prefUpdatedAtKey));
      if (cachedUpdatedAt != null) {
        _updatedAt = cachedUpdatedAt;
      }

      _initialized = true;
      notifyListeners();

      // Đồng bộ ngầm với Firestore theo UID
      // ignore: unawaited_futures
      syncWithFirestore();
    } catch (e) {
      if (!_sameAccount(uid, generation)) return;
      debugPrint(
        '[DashboardPreferencesService] Init error (${e.runtimeType}).',
      );
      _order = List.from(DashboardWidgetId.all);
      _hidden.clear();
      _initialized = true;
      notifyListeners();
    }
  }

  /// Chuẩn hóa thứ tự widget:
  /// - Giữ lại các ID hợp lệ
  /// - Tự động thêm widget mới vào cuối danh sách
  /// - Bỏ qua ID cũ không còn tồn tại
  List<String> _normalizeOrder(List<String> input) {
    final validSet = DashboardWidgetId.all.toSet();
    final result = <String>[];

    for (final id in input) {
      if (validSet.contains(id) && !result.contains(id)) {
        result.add(id);
      }
    }

    for (final id in DashboardWidgetId.all) {
      if (!result.contains(id)) {
        result.add(id);
      }
    }
    return result;
  }

  /// Thay đổi thứ tự widget
  Future<void> reorder(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= _order.length) return;
    if (newIndex < 0 || newIndex > _order.length) return;

    if (oldIndex < newIndex) {
      newIndex -= 1;
    }
    final item = _order.removeAt(oldIndex);
    _order.insert(newIndex, item);
    _updatedAt = DateTime.now().toUtc().toIso8601String();

    notifyListeners();
    await _persistLocal();
    _scheduleRemoteSync();
  }

  /// Bật/tắt hiển thị widget
  /// Không cho phép tắt nếu là widget nội dung hiển thị cuối cùng
  bool toggleVisibility(String widgetId, bool visible) {
    if (!DashboardWidgetId.all.contains(widgetId)) return false;

    if (!visible) {
      // Đếm số widget hiện đang hiển thị
      final currentVisible = visibleWidgets;
      if (currentVisible.length <= 1 && currentVisible.contains(widgetId)) {
        // Không thể ẩn widget cuối cùng
        return false;
      }
      _hidden.add(widgetId);
    } else {
      _hidden.remove(widgetId);
    }

    _updatedAt = DateTime.now().toUtc().toIso8601String();
    notifyListeners();
    _persistLocal();
    _scheduleRemoteSync();
    return true;
  }

  /// Khôi phục bố cục mặc định ban đầu
  Future<void> resetToDefault() async {
    _order = List.from(DashboardWidgetId.all);
    _hidden.clear();
    _updatedAt = DateTime.now().toUtc().toIso8601String();

    notifyListeners();
    await _persistLocal();
    _scheduleRemoteSync();
  }

  /// Đánh dấu tour hướng dẫn đã hoàn thành
  Future<void> markTourCompleted(String tourId) async {
    if (_completedTours.contains(tourId) &&
        !_pendingAutoTours.contains(tourId)) {
      return;
    }
    _completedTours.add(tourId);
    _pendingAutoTours.remove(tourId);
    _dismissedTours.remove(tourId);
    _updatedAt = DateTime.now().toUtc().toIso8601String();

    notifyListeners();
    await _persistLocal();
    _scheduleRemoteSync();
  }

  bool isTourCompleted(String tourId) => _completedTours.contains(tourId);

  bool shouldAutoShow(String tourId) =>
      _pendingAutoTours.contains(tourId) &&
      !_completedTours.contains(tourId) &&
      !_dismissedTours.contains(tourId);

  Future<void> markTourDismissed(String tourId) async {
    _dismissedTours.add(tourId);
    _pendingAutoTours.remove(tourId);
    _updatedAt = DateTime.now().toUtc().toIso8601String();
    notifyListeners();
    await _persistLocal();
    _scheduleRemoteSync();
  }

  Future<void> seedPendingAutoTour(String tourId) async {
    _pendingAutoTours.add(tourId);
    _dismissedTours.remove(tourId);
    _completedTours.remove(tourId);
    _updatedAt = DateTime.now().toUtc().toIso8601String();
    notifyListeners();
    await _persistLocal();
    _scheduleRemoteSync();
  }

  static Future<void> seedPendingTourForUser(String uid, String tourId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_prefPendingToursKey.$uid',
      jsonEncode(<String>[tourId]),
    );
    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .collection('appPreferences')
          .doc('ui')
          .set({
            'pendingAutoTours': <String>[tourId],
            'guideSchemaVersion': 2,
            'updatedAt': DateTime.now().toUtc().toIso8601String(),
          }, SetOptions(merge: true));
    } catch (_) {
      // Local marker is sufficient to trigger the first tour; sync retries
      // after authentication and connectivity are restored.
    }
  }

  /// Reset toàn bộ tiến độ tour (để người dùng có thể chạy lại từ đầu)
  Future<void> resetTours() async {
    _completedTours.clear();
    _pendingAutoTours.clear();
    _dismissedTours.clear();
    _updatedAt = DateTime.now().toUtc().toIso8601String();

    notifyListeners();
    await _persistLocal();
    _scheduleRemoteSync();
  }

  /// Lưu vào SharedPreferences
  Future<void> _persistLocal() async {
    final uid = _uid;
    final generation = _generation;
    if (!_sameAccount(uid, generation)) return;
    // Snapshot keys and values before awaiting. Never write account A's state
    // under account B's keys if authentication changes during persistence.
    final values = <String, String>{
      '$_prefOrderKey.$uid': jsonEncode(_order),
      '$_prefHiddenKey.$uid': jsonEncode(_hidden.toList()),
      '$_prefCompletedToursKey.$uid': jsonEncode(_completedTours.toList()),
      '$_prefPendingToursKey.$uid': jsonEncode(_pendingAutoTours.toList()),
      '$_prefDismissedToursKey.$uid': jsonEncode(_dismissedTours.toList()),
      '$_prefUpdatedAtKey.$uid': _updatedAt,
    };
    try {
      final prefs = await _loadPreferences();
      for (final entry in values.entries) {
        if (!_sameAccount(uid, generation)) return;
        await prefs.setString(entry.key, entry.value);
      }
    } catch (e) {
      debugPrint(
        '[DashboardPreferencesService] Persist error (${e.runtimeType}).',
      );
    }
  }

  /// Đồng bộ với Firestore `users/{uid}/appPreferences/ui` (xử lý xung đột LWW theo `updatedAt`)
  Future<void> syncWithFirestore() async {
    final uid = _uid;
    final generation = _generation;
    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user == null || user.uid != uid || !_sameAccount(uid, generation)) {
        return;
      }

      final docRef = FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .collection('appPreferences')
          .doc('ui');

      final snapshot = await docRef.get();
      if (!_sameAccount(uid, generation) ||
          FirebaseAuth.instance.currentUser?.uid != uid) {
        return;
      }
      if (!snapshot.exists || snapshot.data() == null) {
        // Chưa có trên cloud -> đẩy bản local lên
        await _syncRemote();
        return;
      }

      final data = snapshot.data()!;
      final remoteUpdatedAtStr = data['updatedAt'] as String?;
      final remoteOrder = (data['dashboardOrder'] as List<dynamic>?)
          ?.map((e) => e.toString())
          .toList();
      final remoteHidden = (data['hiddenDashboardWidgets'] as List<dynamic>?)
          ?.map((e) => e.toString())
          .toSet();
      final remoteTours = (data['completedTours'] as List<dynamic>?)
          ?.map((e) => e.toString())
          .toSet();
      final remotePending = (data['pendingAutoTours'] as List<dynamic>?)
          ?.map((e) => e.toString())
          .toSet();
      final remoteDismissed = (data['dismissedTours'] as List<dynamic>?)
          ?.map((e) => e.toString())
          .toSet();

      if (remoteUpdatedAtStr != null) {
        final remoteTime = DateTime.tryParse(remoteUpdatedAtStr);
        final localTime = DateTime.tryParse(_updatedAt);

        if (remoteTime != null &&
            localTime != null &&
            remoteTime.isAfter(localTime)) {
          // Cloud mới hơn -> ghi đè local
          if (remoteOrder != null) {
            _order = _normalizeOrder(remoteOrder);
          }
          if (remoteHidden != null) {
            _hidden = remoteHidden.intersection(DashboardWidgetId.all.toSet());
            if (_hidden.length >= _order.length) _hidden.clear();
          }
          if (remoteTours != null) {
            _completedTours = remoteTours;
          }
          if (remotePending != null) _pendingAutoTours = remotePending;
          if (remoteDismissed != null) _dismissedTours = remoteDismissed;
          _updatedAt = remoteUpdatedAtStr;
          await _persistLocal();
          if (!_sameAccount(uid, generation)) return;
          notifyListeners();
          return;
        }
      }

      // Local mới hơn hoặc bằng -> đẩy lên cloud
      await _syncRemote();
    } catch (e) {
      debugPrint(
        '[DashboardPreferencesService] Sync error (${e.runtimeType}).',
      );
    }
  }

  Future<void> _syncRemote() async {
    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user == null || user.uid != _uid || _disposed) return;

      final docRef = FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .collection('appPreferences')
          .doc('ui');

      await docRef.set({
        'dashboardOrder': _order,
        'hiddenDashboardWidgets': _hidden.toList(),
        'completedTours': _completedTours.toList(),
        'pendingAutoTours': _pendingAutoTours.toList(),
        'dismissedTours': _dismissedTours.toList(),
        'guideSchemaVersion': _guideSchemaVersion,
        'updatedAt': _updatedAt,
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint(
        '[DashboardPreferencesService] Remote sync failed (${e.runtimeType}).',
      );
    }
  }

  void _scheduleRemoteSync() {
    final uid = _uid;
    final generation = _generation;
    _remoteDirty = true;
    _remoteSyncTimer?.cancel();
    _remoteSyncTimer = Timer(const Duration(seconds: 2), () async {
      if (!_remoteDirty || !_sameAccount(uid, generation)) return;
      _remoteDirty = false;
      await _syncRemote();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _remoteSyncTimer?.cancel();
    super.dispose();
  }
}

/// Provider toàn ứng dụng cho DashboardPreferencesService
final dashboardPreferencesProvider =
    ChangeNotifierProvider<DashboardPreferencesService>((ref) {
      final service = DashboardPreferencesService();
      // The offline shell and widget tests can render before Firebase has a
      // default app. Reading FirebaseAuth.instance in that phase throws
      // [core/no-app] and prevents the whole dashboard from rendering.
      String? uid;
      try {
        uid = FirebaseAuth.instance.currentUser?.uid;
      } on Object {
        uid = null;
      }
      if (uid != null) {
        // ignore: discarded_futures
        service.initializeForUser(uid);
      }
      return service;
    });
