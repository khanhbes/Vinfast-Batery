import 'package:cloud_firestore/cloud_firestore.dart';
import '../../core/services/dev_view.dart';

/// Model xe VinFast với thông tin mở rộng
/// Bao gồm SoH, currentBattery, defaultEfficiency cho tính toán chai pin
class VehicleModel {
  final String vehicleId;
  final String vehicleName;
  final String? ownerUid;
  final int currentOdo;
  final int currentBattery; // % pin hiện tại (realtime)
  final double stateOfHealth; // SoH 0-100%
  final double defaultEfficiency; // km / 1% khi mới (VD: 1.2)
  final double batteryCapacityWh;
  final int totalCharges;
  final int totalTrips;
  final int lastBatteryPercent;
  final String? avatarColor;
  final String? licensePlate;
  final String? batteryType;
  final String? nickname;
  final String? catalogId;

  /// Paint colour the owner chose among the catalogue's published colours.
  final String? colorId;
  final int? catalogRevisionAtSelection;
  final Map<String, dynamic>? catalogSnapshot;
  // ── VinFast Model Link fields ──
  final String? vinfastModelId;
  final String? vinfastModelName;
  final int? specVersion;
  final DateTime? specLinkedAt;
  final bool isArchived;
  final DateTime? archivedAt;
  // Provenance flags distinguish real persisted telemetry/spec values from
  // constructor defaults used by legacy callers and demo objects.
  final bool hasBatteryData;
  final bool hasSohData;
  final bool hasEfficiencyData;
  final bool hasOdoData;

  /// When and how the battery % was last set (server-owned, read only):
  /// `user_confirmed`, `smart_charge_estimated`, `reading_<source>`.
  final DateTime? batteryDataUpdatedAt;
  final String? batteryDataSource;

  /// Battery temperature from the last dashboard scan, and when (QA 142).
  final int? batteryTempC;
  final DateTime? batteryTempAt;

  VehicleModel({
    required this.vehicleId,
    this.vehicleName = '',
    this.ownerUid,
    required this.currentOdo,
    this.currentBattery = 100,
    this.stateOfHealth = 100.0,
    this.defaultEfficiency = 1.2, // VinFast Feliz Neo: ~1.2 km/1%
    this.batteryCapacityWh = 0,
    this.totalCharges = 0,
    this.totalTrips = 0,
    this.lastBatteryPercent = 100,
    this.avatarColor,
    this.licensePlate,
    this.batteryType,
    this.nickname,
    this.catalogId,
    this.colorId,
    this.catalogRevisionAtSelection,
    this.catalogSnapshot,
    this.vinfastModelId,
    this.vinfastModelName,
    this.specVersion,
    this.specLinkedAt,
    this.isArchived = false,
    this.archivedAt,
    this.hasBatteryData = true,
    this.hasSohData = true,
    this.hasEfficiencyData = true,
    this.hasOdoData = true,
    this.batteryDataUpdatedAt,
    this.batteryDataSource,
    this.batteryTempC,
    this.batteryTempAt,
  });

  static DateTime? _asDate(dynamic value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  /// Convert Firestore document to model
  /// Catalog identifier used by both new global entries and legacy VinFast
  /// records during the compatibility release.
  String? get effectiveCatalogId {
    final globalId = catalogId?.trim() ?? '';
    if (globalId.isNotEmpty) return globalId;
    final legacyId = vinfastModelId?.trim() ?? '';
    return legacyId.isEmpty ? null : legacyId;
  }

  /// Whether this vehicle has been linked to a reviewed vehicle catalog entry.
  bool get hasModelLink => effectiveCatalogId != null;

  /// Display model name with fallback for backwards compatibility
  String get modelName {
    if (vinfastModelName != null && vinfastModelName!.trim().isNotEmpty) {
      return vinfastModelName!.trim();
    }
    if (vehicleName.trim().isNotEmpty) {
      return vehicleName.trim();
    }
    return 'Xe của tôi';
  }

  /// Preferred display name: nickname -> vinfastModelName -> vehicleName
  String get displayName {
    if (nickname != null && nickname!.trim().isNotEmpty) {
      return nickname!.trim();
    }
    return modelName;
  }

  /// URL ảnh xe từ catalog media hoặc snapshot
  String? get imageUrl {
    if (catalogSnapshot != null) {
      final media = catalogSnapshot!['media'];
      if (media is Map) {
        final views = media['views'];
        final twoD = views is Map ? views['twoD'] : null;
        final threeD = views is Map ? views['threeD'] : null;
        final url =
            (twoD is Map ? twoD['thumbnailUrl'] ?? twoD['heroUrl'] : null) ??
            (threeD is Map
                ? threeD['thumbnailUrl'] ?? threeD['heroUrl']
                : null) ??
            media['thumbnailUrl'] ??
            media['heroUrl'];
        if (url is String && url.isNotEmpty) return url;
      }
      final direct = catalogSnapshot!['imageUrl'];
      if (direct is String && direct.isNotEmpty) return direct;
    }
    return null;
  }

  /// Parse số nguyên an toàn — chấp nhận `int`, `double`, `num`, `String`,
  /// hoặc `null`. Tránh crash `'double' is not a subtype of int` khi Firestore
  /// trả về `0.0` cho field đang khai báo là int.
  static int _asInt(dynamic value, [int fallback = 0]) {
    if (value == null) return fallback;
    if (value is int) return value;
    if (value is double) return value.round();
    if (value is num) return value.round();
    if (value is String) {
      final parsed = int.tryParse(value) ?? double.tryParse(value)?.round();
      return parsed ?? fallback;
    }
    return fallback;
  }

  /// Parse số thực an toàn.
  /// One reading of the nominal capacity, in the server's order (QA 146): a
  /// catalog correction reaches `nominalCapacityWh` first, and the older
  /// fields can still hold the previous value.
  static double capacityWhFrom(Map<dynamic, dynamic> data) {
    for (final key in const [
      'nominalCapacityWh',
      'batteryCapacityWh',
      'batteryCapacity',
    ]) {
      final value = _asDouble(data[key]);
      if (value > 0) return value;
    }
    return 0;
  }

  static double _asDouble(dynamic value, [double fallback = 0.0]) {
    if (value == null) return fallback;
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is num) return value.toDouble();
    if (value is String) {
      return double.tryParse(value) ?? fallback;
    }
    return fallback;
  }

  factory VehicleModel.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;
    return VehicleModel(
      vehicleId: doc.id,
      vehicleName: data['vehicleName'] ?? '',
      ownerUid: data['ownerUid'],
      currentOdo: _asInt(data['currentOdo']),
      currentBattery: _asInt(
        data['currentBattery'] ?? data['lastBatteryPercent'],
        100,
      ),
      stateOfHealth: _asDouble(data['stateOfHealth'], 100.0),
      defaultEfficiency: _asDouble(data['defaultEfficiency'], 1.2),
      batteryCapacityWh: capacityWhFrom(data),
      totalCharges: _asInt(data['totalCharges']),
      totalTrips: _asInt(data['totalTrips']),
      lastBatteryPercent: _asInt(data['lastBatteryPercent'], 100),
      hasBatteryData: data['hasBatteryData'] is bool
          ? data['hasBatteryData'] as bool
          : data.containsKey('currentBattery') ||
                data.containsKey('lastBatteryPercent'),
      hasSohData: data['hasSohData'] is bool
          ? data['hasSohData'] as bool
          : data.containsKey('stateOfHealth'),
      hasEfficiencyData: data['hasEfficiencyData'] is bool
          ? data['hasEfficiencyData'] as bool
          : data.containsKey('defaultEfficiency'),
      hasOdoData: data['hasOdoData'] is bool
          ? data['hasOdoData'] as bool
          : data.containsKey('currentOdo'),
      avatarColor: data['avatarColor'],
      licensePlate: data['licensePlate'] as String?,
      batteryType:
          data['batteryType'] as String? ?? data['batteryChemistry'] as String?,
      nickname: data['nickname'] as String?,
      catalogId: data['catalogId'] as String?,
      colorId: data['colorId'] as String?,
      catalogRevisionAtSelection: data['catalogRevisionAtSelection'] == null
          ? null
          : _asInt(data['catalogRevisionAtSelection']),
      catalogSnapshot: data['catalogSnapshot'] is Map
          ? Map<String, dynamic>.from(data['catalogSnapshot'] as Map)
          : null,
      vinfastModelId: data['vinfastModelId'],
      vinfastModelName: data['vinfastModelName'],
      specVersion: data['specVersion'] == null
          ? null
          : _asInt(data['specVersion']),
      specLinkedAt: data['specLinkedAt'] != null
          ? (data['specLinkedAt'] as Timestamp).toDate()
          : null,
      isArchived: data['isDeleted'] == true || data['archivedAt'] != null,
      archivedAt: data['archivedAt'] is Timestamp
          ? (data['archivedAt'] as Timestamp).toDate()
          : null,
      batteryDataUpdatedAt: _asDate(
        data['batteryDataUpdatedAt'] ?? data['lastReadingAt'],
      ),
      batteryDataSource: data['batteryDataSource'] as String?,
      batteryTempC: (data['batteryTempC'] as num?)?.round(),
      batteryTempAt: _asDate(data['batteryTempAt']),
    );
  }

  /// Convert from in-memory map (demo mode)
  factory VehicleModel.fromMap(Map<String, dynamic> data) {
    return VehicleModel(
      vehicleId: data['vehicleId'] ?? '',
      vehicleName: data['vehicleName'] ?? '',
      currentOdo: _asInt(data['currentOdo']),
      currentBattery: _asInt(data['currentBattery'], 100),
      stateOfHealth: _asDouble(data['stateOfHealth'], 100.0),
      defaultEfficiency: _asDouble(data['defaultEfficiency'], 1.2),
      batteryCapacityWh: capacityWhFrom(data),
      totalCharges: _asInt(data['totalCharges']),
      totalTrips: _asInt(data['totalTrips']),
      lastBatteryPercent: _asInt(data['lastBatteryPercent'], 100),
      hasBatteryData: data['hasBatteryData'] is bool
          ? data['hasBatteryData'] as bool
          : data.containsKey('currentBattery') ||
                data.containsKey('lastBatteryPercent'),
      hasSohData: data['hasSohData'] is bool
          ? data['hasSohData'] as bool
          : data.containsKey('stateOfHealth'),
      hasEfficiencyData: data['hasEfficiencyData'] is bool
          ? data['hasEfficiencyData'] as bool
          : data.containsKey('defaultEfficiency'),
      hasOdoData: data['hasOdoData'] is bool
          ? data['hasOdoData'] as bool
          : data.containsKey('currentOdo'),
      avatarColor: data['avatarColor'],
      licensePlate: data['licensePlate'] as String?,
      batteryType:
          data['batteryType'] as String? ?? data['batteryChemistry'] as String?,
      nickname: data['nickname'] as String?,
      catalogId: data['catalogId'] as String?,
      colorId: data['colorId'] as String?,
      catalogRevisionAtSelection: data['catalogRevisionAtSelection'] == null
          ? null
          : _asInt(data['catalogRevisionAtSelection']),
      catalogSnapshot: data['catalogSnapshot'] is Map
          ? Map<String, dynamic>.from(data['catalogSnapshot'] as Map)
          : null,
      vinfastModelId: data['vinfastModelId'],
      vinfastModelName: data['vinfastModelName'],
      specVersion: data['specVersion'] == null
          ? null
          : _asInt(data['specVersion']),
      specLinkedAt: data['specLinkedAt'] is DateTime
          ? data['specLinkedAt']
          : data['specLinkedAt'] != null
          ? DateTime.tryParse(data['specLinkedAt'].toString())
          : null,
      isArchived: data['isDeleted'] == true || data['archivedAt'] != null,
      archivedAt: data['archivedAt'] is DateTime ? data['archivedAt'] : null,
    );
  }

  /// Convert model to Firestore map
  Map<String, dynamic> toFirestore() {
    return {
      'vehicleId': vehicleId,
      'vehicleName': vehicleName,
      if (ownerUid != null) 'ownerUid': ownerUid,
      'currentOdo': currentOdo,
      'currentBattery': currentBattery,
      'stateOfHealth': stateOfHealth,
      'defaultEfficiency': defaultEfficiency,
      if (batteryCapacityWh > 0) 'batteryCapacity': batteryCapacityWh,
      'totalCharges': totalCharges,
      'totalTrips': totalTrips,
      'lastBatteryPercent': lastBatteryPercent,
      'hasBatteryData': hasBatteryData,
      'hasSohData': hasSohData,
      'hasEfficiencyData': hasEfficiencyData,
      'hasOdoData': hasOdoData,
      'avatarColor': avatarColor,
      if (licensePlate != null && licensePlate!.isNotEmpty)
        'licensePlate': licensePlate,
      if (batteryType != null && batteryType!.isNotEmpty)
        'batteryType': batteryType,
      if (nickname != null) 'nickname': nickname,
      if (catalogId != null) 'catalogId': catalogId,
      if (colorId != null) 'colorId': colorId,
      if (catalogRevisionAtSelection != null)
        'catalogRevisionAtSelection': catalogRevisionAtSelection,
      if (catalogSnapshot != null) 'catalogSnapshot': catalogSnapshot,
      'vinfastModelId': vinfastModelId,
      'vinfastModelName': vinfastModelName,
      'specVersion': specVersion,
      'specLinkedAt': specLinkedAt != null
          ? Timestamp.fromDate(specLinkedAt!)
          : null,
      'isDeleted': isArchived,
      if (archivedAt != null) 'archivedAt': Timestamp.fromDate(archivedAt!),
      'updatedAt': FieldValue.serverTimestamp(),
    };
  }

  VehicleModel copyWith({
    String? vehicleId,
    String? vehicleName,
    String? ownerUid,
    int? currentOdo,
    int? currentBattery,
    double? stateOfHealth,
    double? defaultEfficiency,
    double? batteryCapacityWh,
    int? totalCharges,
    int? totalTrips,
    int? lastBatteryPercent,
    String? avatarColor,
    String? licensePlate,
    String? batteryType,
    String? nickname,
    String? catalogId,
    String? colorId,
    int? catalogRevisionAtSelection,
    Map<String, dynamic>? catalogSnapshot,
    String? vinfastModelId,
    String? vinfastModelName,
    int? specVersion,
    DateTime? specLinkedAt,
    bool? isArchived,
    DateTime? archivedAt,
    bool? hasBatteryData,
    bool? hasSohData,
    bool? hasEfficiencyData,
    bool? hasOdoData,
    DateTime? batteryDataUpdatedAt,
    String? batteryDataSource,
  }) {
    return VehicleModel(
      vehicleId: vehicleId ?? this.vehicleId,
      vehicleName: vehicleName ?? this.vehicleName,
      ownerUid: ownerUid ?? this.ownerUid,
      currentOdo: currentOdo ?? this.currentOdo,
      currentBattery: currentBattery ?? this.currentBattery,
      stateOfHealth: stateOfHealth ?? this.stateOfHealth,
      defaultEfficiency: defaultEfficiency ?? this.defaultEfficiency,
      batteryCapacityWh: batteryCapacityWh ?? this.batteryCapacityWh,
      totalCharges: totalCharges ?? this.totalCharges,
      totalTrips: totalTrips ?? this.totalTrips,
      lastBatteryPercent: lastBatteryPercent ?? this.lastBatteryPercent,
      avatarColor: avatarColor ?? this.avatarColor,
      licensePlate: licensePlate ?? this.licensePlate,
      batteryType: batteryType ?? this.batteryType,
      nickname: nickname ?? this.nickname,
      catalogId: catalogId ?? this.catalogId,
      colorId: colorId ?? this.colorId,
      catalogRevisionAtSelection:
          catalogRevisionAtSelection ?? this.catalogRevisionAtSelection,
      catalogSnapshot: catalogSnapshot ?? this.catalogSnapshot,
      vinfastModelId: vinfastModelId ?? this.vinfastModelId,
      vinfastModelName: vinfastModelName ?? this.vinfastModelName,
      specVersion: specVersion ?? this.specVersion,
      specLinkedAt: specLinkedAt ?? this.specLinkedAt,
      isArchived: isArchived ?? this.isArchived,
      archivedAt: archivedAt ?? this.archivedAt,
      hasBatteryData: hasBatteryData ?? this.hasBatteryData,
      hasSohData: hasSohData ?? this.hasSohData,
      hasEfficiencyData: hasEfficiencyData ?? this.hasEfficiencyData,
      hasOdoData: hasOdoData ?? this.hasOdoData,
      batteryDataUpdatedAt: batteryDataUpdatedAt ?? this.batteryDataUpdatedAt,
      batteryDataSource: batteryDataSource ?? this.batteryDataSource,
      batteryTempC: batteryTempC,
      batteryTempAt: batteryTempAt,
    );
  }
}

/// QA 150: every charging tip in the app was a lithium tip ("dừng ở 80%"),
/// also for the models the catalogue lists as lead-acid, which want the
/// opposite. The chemistry is the catalogue's (`batteryChemistry`).
bool isLeadAcidChemistry(String? chemistry) {
  final value = (chemistry ?? '').toLowerCase();
  return value.contains('lead') ||
      value.contains('axit') ||
      value.contains('acid') ||
      value.contains('chì');
}

/// The chemistry as the owner reads it.
String batteryChemistryLabel(String? chemistry) {
  final value = (chemistry ?? '').trim();
  if (value.isEmpty || value.toLowerCase() == 'unknown') {
    return 'Chưa có dữ liệu';
  }
  if (isLeadAcidChemistry(value)) return 'Ắc quy chì';
  return switch (value.toLowerCase()) {
    'lfp' => DevView.instance.on ? 'Pin lithium LFP' : 'Pin lithium sắt',
    'nmc' => 'Pin lithium NMC',
    'li-ion' || 'lithium-ion' || 'lithium' => 'Pin lithium',
    _ => value,
  };
}
