import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/beta_capabilities.dart';
import '../../core/providers/app_providers.dart';
import '../../core/services/dev_view.dart';
import '../../core/services/scan_samples.dart';
import '../../core/services/sync_service.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/widgets/luxe_settings.dart';
import '../../data/services/shelly_connection_coordinator.dart';
import '../ai/bot_release.dart';
import '../smart_charging/smart_charger_setup_hub_screen.dart';
import 'about_screen.dart';
import 'developer_ai_studio_screen.dart';
import 'personal_ai_settings_screen.dart';
import 'personal_ai_training_data_screen.dart';

/// What used to be the page "Cài đặt hệ thống" (QA 171 C15), now rows of the
/// Cài đặt tab: [aboutRow] and [dataRow] go to "Hỗ trợ & tài khoản",
/// [systemRows] to "Hệ thống" (the develop ones only once unlocked) and
/// [onVersionTap] is the seven-tap unlock of the version line.
class SystemSettingsParts {
  const SystemSettingsParts({
    required this.aboutRow,
    required this.dataRow,
    required this.systemRows,
    required this.onVersionTap,
  });

  final Widget aboutRow;
  final Widget dataRow;
  final List<Widget> systemRows;

  /// The seven-tap unlock, for the version line at the foot of the tab.
  final Future<void> Function() onVersionTap;
}

class SystemSettingsHost extends ConsumerStatefulWidget {
  const SystemSettingsHost({super.key, required this.builder});

  final Widget Function(BuildContext context, SystemSettingsParts parts)
  builder;

  @override
  ConsumerState<SystemSettingsHost> createState() => _SystemSettingsHostState();
}

class _SystemSettingsHostState extends ConsumerState<SystemSettingsHost> {
  bool _isLoading = false;
  String _appVersion = '…';
  String _shellyLabel = 'Shelly chưa kết nối';
  bool _developerUnlocked = false;
  int _versionTapCount = 0;
  StreamSubscription<ShellyConnectionSnapshot>? _shellySubscription;

  @override
  void initState() {
    super.initState();
    _shellySubscription = ShellyConnectionCoordinator.shared.states.listen(
      _applyShellyState,
    );
    _applyShellyState(ShellyConnectionCoordinator.shared.current);
    _loadSettings();
    _loadAppVersion();
  }

  @override
  void dispose() {
    _shellySubscription?.cancel();
    super.dispose();
  }

  void _applyShellyState(ShellyConnectionSnapshot snapshot) {
    if (!mounted) return;
    setState(() {
      final metrics = snapshot.metricsLine;
      _shellyLabel = [
        snapshot.connectionLabel,
        ?metrics,
        if (snapshot.codeRefreshRequired) 'Thiết bị có mã kết nối mới',
      ].join('\n');
    });
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _developerUnlocked = prefs.getBool('developerModeUnlocked') ?? false;
    });
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() => _appVersion = 'V${info.version}+${info.buildNumber}');
    } catch (_) {
      if (!mounted) return;
      setState(() => _appVersion = 'V?.?.?');
    }
  }

  Future<void> _manualSync() async {
    setState(() => _isLoading = true);
    final result = await SyncService().performFullSync();
    if (mounted) setState(() => _isLoading = false);
    if (!mounted) return;
    if (result['success'] == true) {
      AppPopup.showSuccess('Đồng bộ thành công');
    } else {
      AppPopup.showError('Chưa đồng bộ được. Hãy kiểm tra mạng và thử lại.');
    }
  }

  Future<void> _openShellySetup() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => SmartChargerSetupHubScreen()));
    final vehicleId = ref.read(selectedVehicleIdProvider);
    final snapshot = await ShellyConnectionCoordinator.shared.restore(
      vehicleId: vehicleId.isEmpty ? null : vehicleId,
    );
    _applyShellyState(snapshot);
  }

  void _openPersonalAi() {
    final vehicleId = ref.read(selectedVehicleIdProvider);
    if (vehicleId.isEmpty) {
      AppPopup.showWarning('Hãy chọn xe trước khi bật AI cá nhân');
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PersonalAiSettingsScreen(vehicleId: vehicleId),
      ),
    );
  }

  void _openTrainingData() {
    final vehicleId = ref.read(selectedVehicleIdProvider);
    if (vehicleId.isEmpty) {
      AppPopup.showWarning('Hãy chọn xe trước khi xem dữ liệu fine-tune');
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PersonalAiTrainingDataScreen(vehicleId: vehicleId),
      ),
    );
  }

  Future<void> _handleVersionTap() async {
    // QA 165: seven taps on the version unlock "Chế độ develop" (detail).
    SettingsScreenTaps.announce(DevView.instance.tapVersion());
    if (!BetaCapabilities.developerMode) return;
    if (_developerUnlocked) return;
    _versionTapCount += 1;
    final remaining = 7 - _versionTapCount;
    if (remaining > 0) {
      if (_versionTapCount >= 4) {
        AppPopup.showInfo('Chạm thêm $remaining lần để mở Developer Mode');
      }
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('developerModeUnlocked', true);
    if (!mounted) return;
    setState(() => _developerUnlocked = true);
    AppPopup.showSuccess('Đã mở Developer Mode');
  }

  Future<void> _showDeveloperSheet() => showLuxeSheet<void>(
    context,
    builder: (context) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Developer Mode',
              style: Theme.of(
                context,
              ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 16),
            _diagnosticLine('Build', _appVersion),
            _diagnosticLine('Sạc thông minh', _shellyLabel),
            const SizedBox(height: 12),
            const Text(
              'Cloud key, mật khẩu LAN và token đăng nhập không được hiển thị.',
              style: TextStyle(color: LuxeColors.muted, fontSize: 12.5),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _diagnosticLine(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Row(
      children: [
        Expanded(
          child: Text(label, style: const TextStyle(color: LuxeColors.muted)),
        ),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final devView = ref.watch(devViewProvider);
    final aboutRow = LuxeSettingsRow(
      key: const ValueKey('settings-about'),
      icon: Icons.info_outline_rounded,
      title: 'Giới thiệu',
      // QA 163: the app's and Pinova Bot's versions, what is new.
      subtitle: '$_appVersion · Pinova Bot ${PinovaBotRelease.current}',
      onTap: () => Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => const AboutScreen())),
    );
    // Data lives in Firestore/the API per account; there is no separate
    // sync to switch off (the old toggle did nothing).
    const dataRow = LuxeSettingsRow(
      key: ValueKey('settings-data-autosaved'),
      icon: Icons.cloud_done_rounded,
      title: 'Dữ liệu tự lưu theo tài khoản',
      subtitle:
          'Xe, lịch sử sạc và bộ nhớ Pinova Bot lưu lên máy chủ khi có mạng',
    );
    final systemRows = <Widget>[
      if (BetaCapabilities.advancedAi)
        LuxeSettingsRow(
          icon: Icons.psychology_alt_rounded,
          title: 'AI cá nhân',
          subtitle: _developerUnlocked
              ? 'Mô hình riêng cho từng tài khoản và xe'
              : null,
          onTap: _openPersonalAi,
        ),
      if (devView.unlocked) ...[
        // QA 165: shown once unlocked by seven taps on the version.
        LuxeSettingsRow(
          key: const ValueKey('settings-dev-view'),
          icon: Icons.code_rounded,
          title: 'Chế độ develop',
          subtitle: 'Hiện chi tiết kỹ thuật ở các màn',
          trailing: LuxeSwitch(
            value: devView.on,
            onChanged: DevView.instance.setOn,
            semanticLabel: 'Chế độ develop',
          ),
        ),
        // 28/11/2026 (owner): frames kept to finetune the dashboard model,
        // off by default; they never leave this phone.
        LuxeSettingsRow(
          key: const ValueKey('settings-scan-samples'),
          icon: Icons.photo_library_rounded,
          title: 'Lưu khung quét để huấn luyện',
          subtitle: 'Ảnh đồng hồ chỉ lưu trên máy này, tối đa 200 ảnh',
          trailing: LuxeSwitch(
            value: ref.watch(scanSamplesProvider).on,
            onChanged: ScanSamples.instance.setOn,
            semanticLabel: 'Lưu khung quét để huấn luyện',
          ),
        ),
      ],
      if (_developerUnlocked)
        LuxeSettingsRow(
          icon: Icons.sync_rounded,
          title: 'Đồng bộ ngay',
          subtitle: 'Đẩy dữ liệu hiện tại lên web dashboard',
          onTap: _isLoading ? null : _manualSync,
        ),
      if (BetaCapabilities.developerMode && _developerUnlocked) ...[
        LuxeSettingsRow(
          icon: Icons.auto_graph_rounded,
          title: 'Developer AI Studio',
          subtitle: 'Xem & sửa tập dữ liệu, thâm nhập quá trình fine-tune',
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => DeveloperAiStudioScreen()),
          ),
        ),
        LuxeSettingsRow(
          icon: Icons.developer_mode_rounded,
          title: 'Chẩn đoán ứng dụng',
          subtitle: 'Thông tin build và trạng thái kết nối an toàn',
          onTap: _showDeveloperSheet,
        ),
        LuxeSettingsRow(
          icon: Icons.tune_rounded,
          title: 'Cấu hình nâng cao Shelly',
          subtitle: 'Chế độ trực tiếp, quét subnet, token & API kỹ thuật',
          onTap: _openShellySetup,
        ),
        LuxeSettingsRow(
          icon: Icons.dataset_rounded,
          title: 'Dữ liệu fine-tune AI (Firestore)',
          subtitle: 'Xem mẫu học gốc của xe đang chọn',
          onTap: _openTrainingData,
        ),
      ],
    ];
    return widget.builder(
      context,
      SystemSettingsParts(
        aboutRow: aboutRow,
        dataRow: dataRow,
        systemRows: systemRows,
        onVersionTap: _handleVersionTap,
      ),
    );
  }
}
