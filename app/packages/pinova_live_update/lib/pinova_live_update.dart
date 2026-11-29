import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android 16 "Live Update" for a notification already posted by
/// flutter_local_notifications (29/11/2026, chủ app chọn).
///
/// The native side recovers the posted notification (its tap and action
/// intents stay as they are), switches it to `ProgressStyle`, asks the
/// system to promote it (status-bar chip, lock screen, Xiaomi Super Island
/// where the system supports it) and posts it again under the same id.
/// Below Android 16, or when anything fails, every call answers `false`
/// and the plain notification stays: nothing here may break a charge.
abstract final class PinovaLiveUpdate {
  static const _channel = MethodChannel('pinova_live_update');

  /// Updates notification [id] as a Live Update. With [fresh] false only a
  /// notification this plugin promoted before is updated in place (so a
  /// status notification posted over it is never mistaken for it); after
  /// posting a new one, call again with [fresh] true to promote it.
  static Future<bool> update({
    required int id,
    required String title,
    required String text,
    String? subText,
    int? progress,
    DateTime? countdownTo,
    String? shortText,
    int? color,
    bool fresh = false,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android || kIsWeb) {
      return false;
    }
    try {
      final done = await _channel.invokeMethod<bool>('update', {
        'id': id,
        'title': title,
        'text': text,
        'subText': subText,
        'progress': progress,
        'when': countdownTo?.millisecondsSinceEpoch,
        'shortText': shortText,
        'color': color,
        'fresh': fresh,
      });
      return done ?? false;
    } on Object {
      return false;
    }
  }

  /// `{sdk, canPromote}`: whether this phone shows Live Updates and the
  /// owner allows them for Pinova (Android 16 settings switch).
  static Future<Map<String, Object?>> status() async {
    if (defaultTargetPlatform != TargetPlatform.android || kIsWeb) {
      return const {};
    }
    try {
      final value = await _channel.invokeMapMethod<String, Object?>('status');
      return value ?? const {};
    } on Object {
      return const {};
    }
  }
}
