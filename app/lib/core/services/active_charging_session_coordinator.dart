import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/smart_charging_session.dart';

enum CrossDeviceControlState {
  displayOnly,
  verifying,
  stopAllowed,
  stopping,
  offVerified,
  unknown,
}

class ActiveChargingSessionSnapshot {
  const ActiveChargingSessionSnapshot({
    required this.uid,
    required this.sessionId,
    required this.vehicleId,
    required this.state,
    required this.relay,
    required this.targetSoc,
    required this.updatedAt,
    required this.source,
    this.deviceId,
    this.model,
    this.timerRemainingSeconds,
    this.powerW,
    this.voltageV,
    this.currentA,
    this.energyWh,
    this.session,
    this.revision = 0,
    this.controlState = CrossDeviceControlState.displayOnly,
    this.idleSince,
  });

  final String uid;
  final String sessionId;
  final String vehicleId;
  final String state;
  final bool? relay;
  final double? targetSoc;
  final DateTime updatedAt;
  final String source;
  final String? deviceId;
  final String? model;
  final int? timerRemainingSeconds;
  final double? powerW;
  final double? voltageV;
  final double? currentA;
  final double? energyWh;
  final SmartChargingSession? session;
  final int revision;
  final CrossDeviceControlState controlState;

  /// Since when the server reads the scooter drawing under 15 W (its
  /// `idle_since`): the plug is on but nothing charges. Server sessions only.
  final DateTime? idleSince;

  /// The plug is being switched on (not yet read back ON).
  bool get isStarting => state == 'arming' || state == 'starting';

  /// On, but the scooter takes no power (unplugged, or its charger is done).
  bool get notDrawing => state == 'active' && idleSince != null;

  bool get isActive => const {
    'arming',
    'starting',
    'active',
    'stopping',
    'unknown',
  }.contains(state);

  bool get isStale =>
      DateTime.now().toUtc().difference(updatedAt).inMinutes >= 2;

  /// The synced timer was read at [updatedAt]: count it down from there
  /// instead of freezing between snapshots (Task 125).
  Duration? get remaining {
    final timer = timerRemainingSeconds;
    if (timer == null) return session?.remaining(DateTime.now());
    final age = DateTime.now().toUtc().difference(updatedAt.toUtc()).inSeconds;
    return Duration(seconds: (timer - age.clamp(0, 86400)).clamp(0, 86400));
  }

  Map<String, dynamic> toCacheJson() => {
    'uid': uid,
    'sessionId': sessionId,
    'vehicleId': vehicleId,
    'state': state,
    'relay': relay,
    'targetSoc': targetSoc,
    'updatedAt': updatedAt.toIso8601String(),
    'source': source,
    'deviceId': deviceId,
    'model': model,
    'timerRemainingSeconds': timerRemainingSeconds,
    'powerW': powerW,
    'voltageV': voltageV,
    'currentA': currentA,
    'energyWh': energyWh,
    'revision': revision,
  };

  /// 29/11/2026: a session the server keeps in
  /// `users/{uid}/smartChargingSessions` (saved about once a minute while it
  /// charges, with the energy-based % estimate). The server writes no
  /// `smartChargingSession` map into ChargeLogs, so Tổng quan, the charging
  /// pill and Pinova Bot never saw a server-run charge from there.
  static ActiveChargingSessionSnapshot? fromServerSession(
    String uid,
    String docId,
    Map<String, dynamic> data,
  ) {
    final state = data['state']?.toString();
    if (state == null || !_activeStates.contains(state)) return null;
    SmartChargingSession? session;
    try {
      session = SmartChargingSession.fromJson(data);
    } on Object {
      session = null;
    }
    final vehicleId =
        session?.vehicleId ?? data['vehicle_id']?.toString() ?? '';
    if (vehicleId.isEmpty) return null;
    final updated =
        DateTime.tryParse(data['updated_at']?.toString() ?? '')?.toUtc() ??
        session?.updatedAt.toUtc() ??
        DateTime.now().toUtc();
    return ActiveChargingSessionSnapshot(
      uid: uid,
      sessionId: data['session_id']?.toString() ?? docId,
      vehicleId: vehicleId,
      state: state,
      relay: data['relay_verified'] == true ? true : null,
      targetSoc: session?.targetSoc ?? (data['target_soc'] as num?)?.toDouble(),
      updatedAt: updated,
      source: 'shelly_smart_charging',
      deviceId: data['device_id']?.toString(),
      energyWh: (data['energy_used_wh'] as num?)?.toDouble(),
      // "unknown" carries no trustworthy estimate (same rule as ChargeLogs).
      session: state == 'unknown' ? null : session,
      revision: (data['version'] as num?)?.toInt() ?? 0,
      idleSince: DateTime.tryParse(data['idle_since']?.toString() ?? ''),
    );
  }

  static const _activeStates = {
    'arming',
    'starting',
    'active',
    'stopping',
    'unknown',
  };

  /// One entry per session: the server's own record wins over the ChargeLogs
  /// copy (it carries the live estimate), newest first.
  static List<ActiveChargingSessionSnapshot> merge(
    Iterable<ActiveChargingSessionSnapshot> server,
    Iterable<ActiveChargingSessionSnapshot> logs,
  ) {
    final byId = <String, ActiveChargingSessionSnapshot>{};
    for (final item in logs) {
      byId[item.sessionId] = item;
    }
    for (final item in server) {
      byId[item.sessionId] = item;
    }
    return byId.values.where((item) => item.isActive).toList(growable: false)
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  static ActiveChargingSessionSnapshot? fromCacheJson(
    Map<String, dynamic> json,
  ) {
    final uid = json['uid']?.toString();
    final sessionId = json['sessionId']?.toString();
    final vehicleId = json['vehicleId']?.toString();
    final updatedAt = DateTime.tryParse(json['updatedAt']?.toString() ?? '');
    if (uid == null ||
        sessionId == null ||
        vehicleId == null ||
        updatedAt == null) {
      return null;
    }
    return ActiveChargingSessionSnapshot(
      uid: uid,
      sessionId: sessionId,
      vehicleId: vehicleId,
      state: json['state']?.toString() ?? 'unknown',
      relay: json['relay'] as bool?,
      targetSoc: (json['targetSoc'] as num?)?.toDouble(),
      updatedAt: updatedAt.toUtc(),
      source: json['source']?.toString() ?? 'shelly_smart_charging',
      deviceId: json['deviceId']?.toString(),
      model: json['model']?.toString(),
      timerRemainingSeconds: (json['timerRemainingSeconds'] as num?)?.toInt(),
      powerW: (json['powerW'] as num?)?.toDouble(),
      voltageV: (json['voltageV'] as num?)?.toDouble(),
      currentA: (json['currentA'] as num?)?.toDouble(),
      energyWh: (json['energyWh'] as num?)?.toDouble(),
      revision: (json['revision'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Account-scoped live view of charging sessions. It is intentionally
/// independent of the selected vehicle so a session started on another
/// device remains visible in the shell and can be reconciled safely.
class ActiveChargingSessionCoordinator extends ChangeNotifier {
  ActiveChargingSessionCoordinator({FirebaseFirestore? firestore})
    : _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseFirestore _firestore;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _subscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _serverSubscription;
  String? _uid;
  List<ActiveChargingSessionSnapshot> _sessions = const [];
  List<ActiveChargingSessionSnapshot> _fromLogs = const [];
  List<ActiveChargingSessionSnapshot> _fromServer = const [];
  bool _loading = false;
  DateTime? _lastErrorAt;

  List<ActiveChargingSessionSnapshot> get sessions => _sessions;
  bool get loading => _loading;
  DateTime? get lastErrorAt => _lastErrorAt;

  Future<void> bindUser(String uid) async {
    if (uid.trim().isEmpty) return;
    if (_uid == uid && _subscription != null) return;
    await _subscription?.cancel();
    await _serverSubscription?.cancel();
    _uid = uid;
    _sessions = const [];
    _fromLogs = const [];
    _fromServer = const [];
    _loading = true;
    notifyListeners();
    await _loadCache(uid);
    // The server's running sessions: a handful of documents, found by state
    // (ChargeLogs below is capped at 100 in document-id order, and session
    // ids are random, so a new charge could fall outside it).
    _serverSubscription = _firestore
        .collection('users')
        .doc(uid)
        .collection('smartChargingSessions')
        .where(
          'state',
          whereIn: ActiveChargingSessionSnapshot._activeStates.toList(
            growable: false,
          ),
        )
        .limit(10)
        .snapshots()
        .listen(
          (snapshot) {
            if (_uid != uid) return;
            _fromServer = snapshot.docs
                .map(
                  (doc) => ActiveChargingSessionSnapshot.fromServerSession(
                    uid,
                    doc.id,
                    doc.data(),
                  ),
                )
                .whereType<ActiveChargingSessionSnapshot>()
                .toList(growable: false);
            _publish(uid);
          },
          onError: (_) {
            if (_uid != uid) return;
            _lastErrorAt = DateTime.now().toUtc();
            notifyListeners();
          },
        );
    final query = _firestore
        .collection('ChargeLogs')
        .where('ownerUid', isEqualTo: uid)
        .limit(100);
    _subscription = query.snapshots().listen(
      (snapshot) {
        if (_uid != uid) return;
        _fromLogs = snapshot.docs
            .map((doc) => _fromDocument(doc))
            .whereType<ActiveChargingSessionSnapshot>()
            .toList(growable: false);
        _publish(uid);
      },
      onError: (_) {
        if (_uid != uid) return;
        _loading = false;
        _lastErrorAt = DateTime.now().toUtc();
        notifyListeners();
      },
    );
  }

  void _publish(String uid) {
    _sessions = ActiveChargingSessionSnapshot.merge(_fromServer, _fromLogs);
    _loading = false;
    _lastErrorAt = null;
    unawaited(_persistCache(uid));
    notifyListeners();
  }

  void clear() {
    _subscription?.cancel();
    _subscription = null;
    _serverSubscription?.cancel();
    _serverSubscription = null;
    _uid = null;
    _sessions = const [];
    _fromLogs = const [];
    _fromServer = const [];
    _loading = false;
    notifyListeners();
  }

  Future<void> _loadCache(String uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('active_charge_sessions.v1.$uid');
      if (raw == null || _uid != uid) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      _sessions = decoded
          .whereType<Map>()
          .map(
            (item) => ActiveChargingSessionSnapshot.fromCacheJson(
              Map<String, dynamic>.from(item),
            ),
          )
          .whereType<ActiveChargingSessionSnapshot>()
          .where((item) => item.uid == uid)
          .where((item) => item.isActive)
          .toList(growable: false);
      notifyListeners();
    } on Object {
      // Cache is an optimization; Firestore remains authoritative.
    }
  }

  Future<void> _persistCache(String uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_uid != uid) return;
      await prefs.setString(
        'active_charge_sessions.v1.$uid',
        jsonEncode(_sessions.map((item) => item.toCacheJson()).toList()),
      );
    } on Object {
      // Ignore cache write failures; never block relay safety.
    }
  }

  ActiveChargingSessionSnapshot? forVehicle(String vehicleId) {
    for (final item in _sessions) {
      if (item.vehicleId == vehicleId) return item;
    }
    return null;
  }

  ActiveChargingSessionSnapshot? _fromDocument(
    QueryDocumentSnapshot<Map<String, dynamic>> document,
  ) {
    final data = document.data();
    if (data['source']?.toString() != 'shelly_smart_charging') return null;
    final state =
        data['sessionState']?.toString() ?? data['status']?.toString();
    if (state == null ||
        !const {
          'arming',
          'starting',
          'active',
          'stopping',
          'unknown',
        }.contains(state)) {
      return null;
    }
    final raw = data['smartChargingSession'];
    SmartChargingSession? session;
    if (raw is Map && state != 'unknown') {
      try {
        session = SmartChargingSession.fromJson(Map<String, dynamic>.from(raw));
      } on Object {
        session = null;
      }
    }
    DateTime? date(Object? value) {
      if (value is Timestamp) return value.toDate().toUtc();
      return DateTime.tryParse(value?.toString() ?? '')?.toUtc();
    }

    final updated =
        date(data['updatedAt']) ??
        session?.updatedAt.toUtc() ??
        DateTime.now().toUtc();
    final owner = _uid;
    if (owner == null) return null;
    final target =
        (data['targetSoc'] as num?)?.toDouble() ?? session?.targetSoc;
    final timer = (data['timerRemainingSeconds'] as num?)?.toInt();
    return ActiveChargingSessionSnapshot(
      uid: owner,
      sessionId: document.id,
      vehicleId: data['vehicleId']?.toString() ?? session?.vehicleId ?? '',
      state: state,
      relay: data['relay'] as bool?,
      targetSoc: target,
      updatedAt: updated,
      source: data['source']?.toString() ?? 'shelly_smart_charging',
      deviceId: data['deviceId']?.toString(),
      model: data['model']?.toString(),
      timerRemainingSeconds: timer,
      powerW: (data['latestPowerW'] as num?)?.toDouble(),
      voltageV: (data['latestVoltageV'] as num?)?.toDouble(),
      currentA: (data['latestCurrentA'] as num?)?.toDouble(),
      energyWh: (data['energyWh'] as num?)?.toDouble(),
      session: session,
      revision: (data['revision'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _serverSubscription?.cancel();
    super.dispose();
  }
}
