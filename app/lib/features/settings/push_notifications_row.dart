import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/services/push_notification_service.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/luxe_settings.dart';

/// QA 170 R-20: the push switch sits on the Settings tab itself (it was two
/// levels down, in "Cài đặt hệ thống").
class PushNotificationsRow extends StatefulWidget {
  const PushNotificationsRow({super.key});

  @override
  State<PushNotificationsRow> createState() => _PushNotificationsRowState();
}

class _PushNotificationsRowState extends State<PushNotificationsRow> {
  bool _on = false;

  @override
  void initState() {
    super.initState();
    PushNotificationService.instance.userChoice.addListener(_onChoice);
    _load();
  }

  @override
  void dispose() {
    PushNotificationService.instance.userChoice.removeListener(_onChoice);
    super.dispose();
  }

  void _onChoice() {
    final choice = PushNotificationService.instance.userChoice.value;
    if (mounted && choice != null) setState(() => _on = choice);
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final permission = await Permission.notification.status;
      if (!mounted) return;
      setState(
        () => _on =
            (prefs.getBool('pushNotifications') ?? false) &&
            permission.isGranted,
      );
    } on Object {
      // No plugin (widget tests) or no permission API: the switch reads off.
    }
  }

  Future<void> _set(bool value) async {
    final enabled = await PushNotificationService.instance.setEnabledByUser(
      value,
    );
    if (!mounted) return;
    setState(() => _on = enabled);
    if (value && !enabled) {
      AppPopup.showWarning(
        'Thông báo chưa được bật',
        detail:
            'Bạn có thể cho phép thông báo trong phần Cài đặt của thiết bị.',
        action: () => openAppSettings(),
        actionLabel: 'MỞ CÀI ĐẶT',
        userInitiated: true,
      );
    }
  }

  @override
  Widget build(BuildContext context) => LuxeSettingsRow(
    key: const ValueKey('settings-push'),
    icon: Icons.notifications_active_rounded,
    title: 'Thông báo đẩy',
    subtitle: 'Nhận cảnh báo quan trọng trên thiết bị',
    trailing: LuxeSwitch(
      value: _on,
      onChanged: _set,
      semanticLabel: 'Thông báo đẩy',
    ),
  );
}
