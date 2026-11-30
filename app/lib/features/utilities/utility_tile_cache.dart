import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../smart_charging/night_charging_screen.dart';

/// The last line a Tiện ích tile showed for a page (QA 171 C4): written by
/// the page when it loaded, read by the tile with no server call.
abstract final class UtilityTileCache {
  static const habits = 'habits';
  static const monitor = 'monitor';
  static const night = 'night';

  /// Bumped on every write: the tile providers re-read.
  static final changes = ValueNotifier<int>(0);

  static String _key(String vehicleId, String tile) {
    String uid = 'anon';
    try {
      if (Firebase.apps.isNotEmpty) {
        uid = FirebaseAuth.instance.currentUser?.uid ?? 'anon';
      }
    } on Object {
      uid = 'anon';
    }
    return 'utility_tile_v1/$uid/$vehicleId/$tile';
  }

  /// A null or empty [text] clears the line. With [validUntil] the line
  /// expires: [read] then returns null and removes it.
  static Future<void> write(
    String vehicleId,
    String tile,
    String? text, {
    DateTime? validUntil,
  }) async {
    if (vehicleId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final key = _key(vehicleId, tile);
    if (text == null || text.isEmpty) {
      await prefs.remove(key);
      await prefs.remove('$key/until');
      changes.value++;
    } else {
      await prefs.setString(key, text);
      if (validUntil == null) {
        await prefs.remove('$key/until');
      } else {
        await prefs.setInt('$key/until', validUntil.millisecondsSinceEpoch);
      }
      changes.value++;
    }
  }

  static Future<String?> read(
    String vehicleId,
    String tile, {
    DateTime? now,
  }) async {
    if (vehicleId.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final key = _key(vehicleId, tile);
    final until = prefs.getInt('$key/until');
    if (until != null &&
        !(now ?? DateTime.now()).isBefore(
          DateTime.fromMillisecondsSinceEpoch(until),
        )) {
      await prefs.remove(key);
      await prefs.remove('$key/until');
      return null;
    }
    return prefs.getString(key);
  }

  /// The night plan as the app received it from the server (no request of
  /// its own): armed or started → "Đã hẹn 06:30 · 85%" until that wake time;
  /// no plan armed → "Chưa hẹn" for 12 hours.
  static Future<void> recordNightPlan(
    String vehicleId,
    NightPlan? plan, {
    DateTime? now,
  }) async {
    final at = now ?? DateTime.now();
    if (plan != null && (plan.armed || plan.state == 'started')) {
      final parts = plan.wakeAt.split(':');
      final hour = int.tryParse(parts.first) ?? 6;
      final minute = parts.length > 1 ? int.tryParse(parts[1]) ?? 30 : 30;
      var wake = DateTime(at.year, at.month, at.day, hour, minute);
      if (!wake.isAfter(at)) wake = wake.add(const Duration(days: 1));
      await write(
        vehicleId,
        night,
        'Đã hẹn ${plan.wakeAt} · ${plan.targetSoc}%',
        validUntil: wake,
      );
    } else {
      await write(
        vehicleId,
        night,
        'Chưa hẹn',
        validUntil: at.add(const Duration(hours: 12)),
      );
    }
  }

  static Future<void> clear(String vehicleId, String tile) =>
      write(vehicleId, tile, null);
}

/// What a tile watches; invalidated when its page writes.
final utilityTileCacheProvider = FutureProvider.autoDispose
    .family<String?, ({String vehicleId, String tile})>((ref, key) {
      void reread() => ref.invalidateSelf();
      UtilityTileCache.changes.addListener(reread);
      ref.onDispose(() => UtilityTileCache.changes.removeListener(reread));
      return UtilityTileCache.read(key.vehicleId, key.tile);
    });
