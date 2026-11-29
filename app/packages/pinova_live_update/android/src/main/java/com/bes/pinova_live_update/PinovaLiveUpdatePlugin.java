package com.bes.pinova_live_update;

import android.app.Notification;
import android.app.NotificationManager;
import android.content.Context;
import android.os.Build;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;

import androidx.annotation.NonNull;

import java.util.Collections;
import java.util.HashMap;
import java.util.Map;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * Turns Pinova's posted charging notification into an Android 16 Live
 * Update. It recovers the notification flutter_local_notifications posted
 * (keeping its tap and "Dừng sạc" intents), sets ProgressStyle, requests
 * promotion and re-posts it under the same id. Every failure answers false;
 * the plain notification then stays as it was.
 */
public class PinovaLiveUpdatePlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
    private static final String MARK = "com.bes.pinova.LIVE_UPDATE";
    private static final String REQUEST_PROMOTED = "android.requestPromotedOngoing";
    private MethodChannel channel;
    private Context context;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), "pinova_live_update");
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        switch (call.method) {
            case "update":
                result.success(update(call));
                break;
            case "status":
                result.success(status());
                break;
            default:
                result.notImplemented();
        }
    }

    private Map<String, Object> status() {
        Map<String, Object> out = new HashMap<>();
        out.put("sdk", Build.VERSION.SDK_INT);
        boolean can = false;
        if (Build.VERSION.SDK_INT >= 36) {
            try {
                NotificationManager nm = context.getSystemService(NotificationManager.class);
                can = nm != null && nm.canPostPromotedNotifications();
            } catch (Throwable ignored) {
                can = false;
            }
        }
        out.put("canPromote", can);
        return out;
    }

    private static Integer integer(MethodCall call, String key) {
        Object value = call.argument(key);
        return value instanceof Number ? ((Number) value).intValue() : null;
    }

    private static Long longValue(MethodCall call, String key) {
        Object value = call.argument(key);
        return value instanceof Number ? ((Number) value).longValue() : null;
    }

    private boolean update(MethodCall call) {
        if (Build.VERSION.SDK_INT < 36) return false;
        try {
            Integer id = integer(call, "id");
            if (id == null) return false;
            NotificationManager nm = context.getSystemService(NotificationManager.class);
            if (nm == null) return false;
            StatusBarNotification found = null;
            for (StatusBarNotification item : nm.getActiveNotifications()) {
                if (item.getId() == id && item.getTag() == null) {
                    found = item;
                    break;
                }
            }
            if (found == null) return false;
            Notification posted = found.getNotification();
            boolean fresh = Boolean.TRUE.equals(call.argument("fresh"));
            boolean ours = posted.extras != null && posted.extras.getBoolean(MARK, false);
            // In place only over a notification promoted here before, and
            // only while it still carries its action ("Dừng sạc"): a status
            // notification posted over it must be replaced the normal way.
            if (!fresh && (!ours || posted.actions == null || posted.actions.length == 0)) {
                return false;
            }
            Notification.Builder builder = Notification.Builder.recoverBuilder(context, posted);
            String title = call.argument("title");
            String text = call.argument("text");
            String subText = call.argument("subText");
            if (title != null) builder.setContentTitle(title);
            if (text != null) builder.setContentText(text);
            builder.setSubText(subText);

            Long when = longValue(call, "when");
            if (when != null) {
                builder.setWhen(when);
                builder.setShowWhen(true);
                builder.setUsesChronometer(true);
                builder.setChronometerCountDown(true);
            } else {
                builder.setUsesChronometer(false);
                builder.setShowWhen(false);
            }

            Integer progress = integer(call, "progress");
            Integer color = integer(call, "color");
            Notification.ProgressStyle style = new Notification.ProgressStyle()
                    .setStyledByProgress(true);
            if (progress != null) {
                Notification.ProgressStyle.Segment segment =
                        new Notification.ProgressStyle.Segment(100);
                if (color != null) segment.setColor(color);
                style.setProgressSegments(Collections.singletonList(segment));
                style.setProgress(Math.max(0, Math.min(100, progress)));
            } else {
                style.setProgressIndeterminate(true);
            }
            builder.setStyle(style);
            builder.setOngoing(true);
            builder.setOnlyAlertOnce(true);
            builder.setColorized(false); // promoted notifications must not be colorized
            String shortText = call.argument("shortText");
            if (shortText != null) builder.setShortCriticalText(shortText);
            Bundle extras = new Bundle();
            extras.putBoolean(MARK, true);
            // Notification.EXTRA_REQUEST_PROMOTED_ONGOING: public as a builder
            // method only from SDK 36.1; the extra itself is what Android 16 reads.
            extras.putBoolean(REQUEST_PROMOTED, true);
            builder.addExtras(extras);
            nm.notify(id, builder.build());
            return true;
        } catch (Throwable error) {
            return false;
        }
    }
}
