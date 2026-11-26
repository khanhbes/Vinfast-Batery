import 'package:flutter/foundation.dart';

/// Hằng số toàn app
/// QA 143: a scooter odometer has at most 6 digits; the same range on the
/// server (onboarding, learning) and the dashboard scan.
const int maxOdoKm = 999999;

class AppConstants {
  AppConstants._();

  static const String appName = 'Pinova';

  // Production URL is injected at build time. Never ship a laptop/Tailscale
  // endpoint as a release default. Debug builds may use the developer override
  // for local QA, while release builds accept only the CI-provided HTTPS URL.
  static const String defaultApiBaseUrl = String.fromEnvironment(
    'APP_API_BASE_URL',
    defaultValue: '',
  );

  /// QA 145: how Premium is paid. `direct` (the APK Pinova hands out) pays
  /// with MoMo; `store` (Google Play / App Store) must use the store's
  /// billing and never shows MoMo.
  static const String paymentChannel = String.fromEnvironment(
    'PAYMENT_CHANNEL',
    defaultValue: 'direct',
  );

  static bool get directPayments => paymentChannel != 'store';

  static String? _customApiBaseUrl;

  static String get apiBaseUrl => _customApiBaseUrl ?? defaultApiBaseUrl;

  /// Release builds must always use a real HTTPS endpoint. Debug/profile builds
  /// may target the Android emulator host bridge for local-only QA without
  /// exposing a laptop API publicly. This is intentionally restricted to
  /// loopback/host-bridge addresses and cannot be enabled in release mode.
  static bool _isAllowedEndpoint(Uri uri) {
    if (uri.host.isEmpty) return false;
    if (uri.scheme == 'https') return true;
    if (kReleaseMode || uri.scheme != 'http') return false;
    return uri.host == '10.0.2.2' ||
        uri.host == '127.0.0.1' ||
        uri.host == 'localhost';
  }

  static bool get isApiConfigured {
    final value = apiBaseUrl.trim();
    final uri = Uri.tryParse(value);
    return value.isNotEmpty && uri != null && _isAllowedEndpoint(uri);
  }

  static bool get isApiConfigurationError => !isApiConfigured;

  /// Builds an absolute API URI only when a valid base URL is configured.
  /// Background services must not concatenate an empty base URL because that
  /// produces a relative URI which the mobile HTTP client cannot send.
  static Uri? tryBuildApiUri(
    String endpoint, {
    Map<String, dynamic>? queryParameters,
  }) {
    if (!isApiConfigured) return null;
    final base = apiBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final path = endpoint.startsWith('/') ? endpoint : '/$endpoint';
    final uri = Uri.tryParse('$base$path');
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    if (queryParameters != null && queryParameters.isNotEmpty) {
      return uri.replace(
        queryParameters: queryParameters.map(
          (key, value) => MapEntry(key, value?.toString()),
        ),
      );
    }
    return uri;
  }

  static void setCustomApiBaseUrl(String? url) {
    final candidate = url?.trim().replaceAll(RegExp(r'/+$'), '');
    if (candidate == null || candidate.isEmpty) {
      _customApiBaseUrl = null;
      return;
    }
    final uri = Uri.tryParse(candidate);
    if (uri == null || !_isAllowedEndpoint(uri)) return;
    if (kReleaseMode) return;
    _customApiBaseUrl = candidate;
  }

  // Firestore Collection Names
  static const String vehiclesCollection = 'Vehicles';
  static const String chargeLogsCollection = 'ChargeLogs';
  static const String tripLogsCollection = 'TripLogs';
  static const String maintenanceCollection = 'MaintenanceTasks';

  // Validation
  static const int batteryMin = 0;
  static const int batteryMax = 100;
  static const int maxOdoDigits = 6;

  /// Absolute device-side Smart Charge safety window.
  static const int smartChargeMaxMinutes =
      420; // 7 h, owner 13/11/2026 (was 600)

  // Defaults
  // Capacity must come from the selected vehicle/model record. A fabricated
  // default would make Smart Charge publish misleading Wh/SOC estimates.
  static const double? defaultBatteryCapacityWh = null;

  // VinFast Feliz 2025 specs
  // Range efficiency comes from the vehicle/catalog record
  // (VehicleModel.defaultEfficiency); see data/services/range_estimator.dart.
  static const double defaultChargeRate = 0.42; // % per minute (600W / 2400Wh)

  // Battery health thresholds
  static const double batteryHealthGood = 80;
  static const double batteryHealthFair = 60;
  static const double batteryHealthPoor = 40;

  // Maintenance
  static const int maintenanceWarningKm = 50; // Cảnh báo trước 50km
}
