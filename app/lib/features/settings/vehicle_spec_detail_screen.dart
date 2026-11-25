import 'package:flutter/material.dart';

import '../../core/theme/luxe_theme.dart';
import '../../core/services/auth_service.dart';
import '../../core/widgets/app_popup.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/widgets/luxe_settings.dart';
import '../../data/models/vehicle_model.dart';
import '../../data/models/vehicle_showroom.dart';
import '../../data/models/vinfast_model_spec.dart';
import '../../data/repositories/vehicle_spec_repository.dart';
import '../../core/widgets/vehicle_photo.dart';
import '../../core/theme/plan_style.dart';
import '../home/widgets/luxe_vehicle_hero.dart' show LuxeScooterArt;
import '../../core/utils/number_text.dart';
import '../../core/constants/app_constants.dart' show maxOdoKm;
import 'catalog_spec_rows.dart';

/// Vehicle Spec Detail Screen — PLAN #5
/// Shows detailed spec sheet and allows editing
class VehicleSpecDetailScreen extends StatefulWidget {
  final String vehicleId;
  final Map<String, dynamic> vehicleData;

  const VehicleSpecDetailScreen({
    super.key,
    required this.vehicleId,
    required this.vehicleData,
  });

  @override
  State<VehicleSpecDetailScreen> createState() =>
      _VehicleSpecDetailScreenState();
}

class _VehicleSpecDetailScreenState extends State<VehicleSpecDetailScreen> {
  /// The same photo as the overview and garage (QA 131).
  String? _colorId;
  bool _savingColor = false;

  Map<String, dynamic> get _vehicleWithColor => {
    ...widget.vehicleData,
    'colorId': _colorId ?? widget.vehicleData['colorId'],
  };

  String? get _photo => VehicleImages.forVehicleMap(_vehicleWithColor);

  /// Colours the admin published for this model (null when there is none).
  VehicleShowroomData? get _showroom {
    final snapshot = widget.vehicleData['catalogSnapshot'];
    return snapshot is Map
        ? VehicleShowroomData.fromMedia(snapshot['media'])
        : null;
  }

  Future<void> _pickColor(String id) async {
    if (_savingColor || id == (_colorId ?? widget.vehicleData['colorId'])) {
      return;
    }
    final before = _colorId;
    setState(() {
      _colorId = id;
      _savingColor = true;
    });
    final result = await AuthService().updateVehicle(
      vehicleId: widget.vehicleId,
      updates: {'colorId': id},
    );
    if (!mounted) return;
    setState(() {
      _savingColor = false;
      if (result['success'] != true) _colorId = before;
    });
    if (result['success'] != true) {
      AppPopup.showError(result['error'] ?? 'Chưa đổi được màu xe');
    }
  }

  Widget _colorPicker(VehicleShowroomData showroom) {
    final selected = showroom.colorOrDefault(
      _colorId ?? widget.vehicleData['colorId'] as String?,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          for (final color in showroom.colors)
            Semantics(
              button: true,
              selected: color.id == selected.id,
              label: 'Màu ${color.name}',
              child: GestureDetector(
                onTap: () => _pickColor(color.id),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(
                      // QA 170 R-59: a choice, not a verified state.
                      color: color.id == selected.id
                          ? context.planAccent
                          : LuxeColors.hairlineStrong,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          color: color.swatch,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(color.name),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  bool _isEditing = false;
  bool _isSaving = false;
  VinFastModelSpec? _spec;

  // Editable controllers
  late TextEditingController _modelCtrl;
  late TextEditingController _yearCtrl;
  late TextEditingController _licensePlateCtrl;
  late TextEditingController _batteryTypeCtrl;
  late TextEditingController _batteryCapCtrl;
  late TextEditingController _sohCtrl;
  late TextEditingController _odoCtrl;
  late TextEditingController _efficiencyCtrl;

  @override
  void initState() {
    super.initState();
    final v = widget.vehicleData;
    _modelCtrl = TextEditingController(text: v['nickname'] ?? '');
    // QA 170 R-60: no year is unknown, not 2024.
    _yearCtrl = TextEditingController(text: '${v['year'] ?? ''}');
    _licensePlateCtrl = TextEditingController(text: v['licensePlate'] ?? '');
    _batteryTypeCtrl = TextEditingController(
      text: batteryChemistryLabel(
        (v['batteryType'] ?? v['batteryChemistry']) as String?,
      ),
    );
    _batteryCapCtrl = TextEditingController(
      text: groupThousands(VehicleModel.capacityWhFrom(v).round()),
    );
    _sohCtrl = TextEditingController();
    _odoCtrl = TextEditingController();
    _fillEditable();
    _efficiencyCtrl = TextEditingController(
      text: '${(v['defaultEfficiency'] ?? 1.2)}',
    );
    _loadSpec();
  }

  /// What is saved now; "Hủy" goes back to it and the ODO check compares
  /// with it (QA 143: "Hủy" left the unsaved ODO on screen).
  late final Map<String, dynamic> _saved = Map.of(widget.vehicleData);

  void _fillEditable() {
    final v = _saved;
    _modelCtrl.text = (v['nickname'] ?? '').toString();
    _licensePlateCtrl.text = (v['licensePlate'] ?? '').toString();
    // QA 143: a SoH nobody entered is not "100".
    final soh = v['stateOfHealth'];
    _sohCtrl.text = v['hasSohData'] != false && soh is num
        ? '${soh.round()}'
        : '';
    // QA 170 R-60: an ODO nobody entered stays empty, not "0".
    final odo = v['currentOdo'];
    _odoCtrl.text = v['hasOdoData'] != false && odo is num
        ? '${odo.toInt()}'
        : '';
  }

  @override
  void dispose() {
    _modelCtrl.dispose();
    _yearCtrl.dispose();
    _licensePlateCtrl.dispose();
    _batteryTypeCtrl.dispose();
    _batteryCapCtrl.dispose();
    _sohCtrl.dispose();
    _odoCtrl.dispose();
    _efficiencyCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadSpec() async {
    final modelName =
        widget.vehicleData['model'] ?? widget.vehicleData['vehicleName'] ?? '';
    if (modelName.toString().isEmpty) return;

    final repo = VehicleSpecRepository();
    final spec = await repo.matchByVehicleName(modelName);
    if (mounted) setState(() => _spec = spec);
  }

  Future<void> _saveChanges() async {
    // QA 143: the same ranges as the server; SoH is saved only when typed.
    final sohText = _sohCtrl.text.trim();
    final soh = sohText.isEmpty ? null : int.tryParse(sohText);
    if (sohText.isNotEmpty && (soh == null || soh < 1 || soh > 100)) {
      AppPopup.showMessage('Sức khỏe pin phải từ 1 đến 100%.');
      return;
    }
    // QA 170 R-60: saving the name or plate must not record "0 km" as read.
    final odoText = _odoCtrl.text.trim().replaceAll(' ', '');
    final odo = odoText.isEmpty ? null : int.tryParse(odoText);
    if (odoText.isNotEmpty && (odo == null || odo < 0 || odo > maxOdoKm)) {
      AppPopup.showMessage('ODO phải từ 0 đến 999 999 km.');
      return;
    }
    final oldOdo = _saved['currentOdo'];
    if (odo != null &&
        oldOdo is num &&
        _saved['hasOdoData'] != false &&
        odo < oldOdo) {
      // The one place an ODO may go down: fixing a number typed by mistake.
      final fix = await showLuxeConfirm(
        context,
        title: 'Sửa ODO nhỏ hơn số cũ?',
        message:
            'ODO đã lưu là ${groupThousands(oldOdo.round())} km. Chỉ sửa '
            'khi lần trước nhập nhầm; lịch bảo dưỡng tính lại theo số mới.',
        confirmLabel: 'Sửa ODO',
        danger: false,
      );
      if (fix != true || !mounted) return;
    }
    setState(() => _isSaving = true);

    try {
      final result = await AuthService().updateVehicle(
        vehicleId: widget.vehicleId,
        updates: {
          'nickname': _modelCtrl.text.trim(),
          'licensePlate': _licensePlateCtrl.text.trim(),
          if (soh != null) 'stateOfHealth': soh.toDouble(),
          if (soh != null) 'hasSohData': true,
          if (odo != null) 'currentOdo': odo.toDouble(),
          if (odo != null) 'hasOdoData': true,
        },
      );

      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _isEditing = false;
      });

      if (result['success'] == true) {
        _saved.addAll({
          'nickname': _modelCtrl.text.trim(),
          'licensePlate': _licensePlateCtrl.text.trim(),
          if (soh != null) 'stateOfHealth': soh.toDouble(),
          if (soh != null) 'hasSohData': true,
          'currentOdo': ?odo,
          if (odo != null) 'hasOdoData': true,
        });
        AppPopup.showSuccess('Đã cập nhật thông số');
      } else {
        setState(_fillEditable);
        AppPopup.showError(result['error'] ?? 'Cập nhật thất bại');
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSaving = false;
          _fillEditable();
        });
        AppPopup.showError('Cập nhật thất bại', error: e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.vehicleData;
    final modelName = (v['model'] ?? v['vehicleName'] ?? 'Xe').toString();
    final soh = double.tryParse(_sohCtrl.text);

    return LuxeScaffold(
      appBar: LuxeAppBar(
        actions: [
          if (_isEditing && !_isSaving)
            TextButton(
              onPressed: () => setState(() {
                _fillEditable();
                _isEditing = false;
              }),
              child: const Text('Hủy'),
            ),
          TextButton(
            onPressed: _isSaving
                ? null
                : () {
                    if (_isEditing) {
                      _saveChanges();
                    } else {
                      setState(() => _isEditing = true);
                    }
                  },
            style: TextButton.styleFrom(foregroundColor: context.planAccent),
            child: _isSaving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(
                    _isEditing ? 'Lưu' : 'Sửa',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Material(
              type: MaterialType.transparency,
              child: _buildHeaderCard(modelName, soh),
            ),
            if (_photo != null) ...[
              const SizedBox(height: 14),
              LuxeReveal(
                index: 1,
                child: LuxeGlass(
                  radius: 26,
                  padding: const EdgeInsets.fromLTRB(10, 12, 10, 6),
                  child: AspectRatio(
                    aspectRatio: 1.5,
                    child: VehiclePhoto(
                      url: _photo,
                      reflection: true,
                      semanticLabel: 'Ảnh xe $modelName',
                      fallback: const LuxeScooterArt(level: 0.6),
                    ),
                  ),
                ),
              ),
              if (_showroom != null && _showroom!.colors.length > 1)
                _colorPicker(_showroom!),
            ],
            const SizedBox(height: 16),
            const LuxeReveal(
              index: 1,
              child: LuxeNotice(
                icon: Icons.verified_user_rounded,
                message:
                    'Thông số hãng lấy từ danh mục xe chung. Bạn chỉ có thể sửa tên gọi riêng, biển số, ODO và tình trạng pin thực tế.',
              ),
            ),
            LuxeReveal(
              index: 2,
              child: _buildSpecSection('Thông số xe', [
                _SpecRow(
                  label: 'Tên gọi riêng',
                  controller: _modelCtrl,
                  isEditing: _isEditing,
                  icon: Icons.electric_moped_rounded,
                ),
                _SpecRow(
                  label: 'Biển số xe',
                  controller: _licensePlateCtrl,
                  isEditing: _isEditing,
                  icon: Icons.pin_rounded,
                ),
                _SpecRow(
                  label: 'Loại pin',
                  controller: _batteryTypeCtrl,
                  isEditing: false,
                  icon: Icons.electric_bolt_rounded,
                ),
                _SpecRow(
                  label: 'Năm SX',
                  controller: _yearCtrl,
                  isEditing: false,
                  icon: Icons.calendar_today_rounded,
                  keyboardType: TextInputType.number,
                ),
                _SpecRow(
                  label: 'Dung lượng pin (Wh)',
                  controller: _batteryCapCtrl,
                  isEditing: false,
                  icon: Icons.battery_full_rounded,
                  keyboardType: TextInputType.number,
                ),
                _SpecRow(
                  label: 'Sức khỏe pin (%)',
                  controller: _sohCtrl,
                  hint: 'Chưa nhập',
                  isEditing: _isEditing,
                  icon: Icons.favorite_outline_rounded,
                  keyboardType: TextInputType.number,
                ),
                _SpecRow(
                  label: 'ODO (km)',
                  controller: _odoCtrl,
                  isEditing: _isEditing,
                  icon: Icons.speed_rounded,
                  keyboardType: TextInputType.number,
                ),
                _SpecRow(
                  label: 'Hiệu suất (km/%)',
                  controller: _efficiencyCtrl,
                  isEditing: false,
                  icon: Icons.eco_rounded,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                ),
              ]),
            ),
            if (_spec != null)
              LuxeReveal(index: 3, child: _buildCatalogSection()),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderCard(String modelName, double? soh) {
    return LuxeGlass(
      radius: 26,
      padding: const EdgeInsets.fromLTRB(20, 20, 16, 20),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('XE CỦA BẠN', style: LuxeText.eyebrow),
                const SizedBox(height: 8),
                LuxeMetalText(
                  modelName,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w300,
                    letterSpacing: -0.6,
                    height: 1.15,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (_yearCtrl.text.isNotEmpty) LuxeTag(_yearCtrl.text),
                    LuxeTag('${_batteryCapCtrl.text} Wh'),
                    LuxeTag(_batteryTypeCtrl.text, color: LuxeColors.steel),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          LuxeRing(
            value: (soh ?? 0) / 100,
            size: 92,
            stroke: 7,
            color: (soh ?? 0) < 80
                ? LuxeColors.danger
                : (soh ?? 0) < 90
                ? LuxeColors.champagne
                : context.planAccent,
            semanticLabel: soh == null
                ? 'Sức khỏe pin chưa nhập'
                : 'Sức khỏe pin ${_sohCtrl.text} phần trăm',
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: FittedBox(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        soh == null ? '—' : '${_sohCtrl.text}%',
                        style: const TextStyle(
                          color: LuxeColors.text,
                          fontSize: 19,
                          fontWeight: FontWeight.w300,
                        ),
                      ),
                      Text(
                        'Sức khỏe pin',
                        style: LuxeText.label.copyWith(fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSpecSection(String title, List<_SpecRow> rows) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LuxeSectionLabel(
          title,
          trailing: AnimatedSwitcher(
            duration: luxeDuration(context, 220),
            child: _isEditing
                ? const LuxeTag('Đang sửa', color: LuxeColors.champagne)
                : const SizedBox.shrink(),
          ),
        ),
        LuxeSettingsGroup(
          children: [for (final row in rows) _buildSpecRow(row)],
        ),
      ],
    );
  }

  Widget _buildSpecRow(_SpecRow row) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 60),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
        child: Row(
          children: [
            LuxeMedallion(
              icon: row.icon,
              size: 36,
              accent: row.isEditing ? context.planAccent : null,
            ),
            const SizedBox(width: 14),
            Expanded(
              flex: 5,
              child: Text(
                row.label,
                style: const TextStyle(
                  color: LuxeColors.text,
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 4,
              child: AnimatedSwitcher(
                duration: luxeDuration(context, 240),
                child: row.isEditing
                    ? TextField(
                        key: const ValueKey('edit'),
                        controller: row.controller,
                        keyboardType: row.keyboardType,
                        style: const TextStyle(
                          color: LuxeColors.text,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                        textAlign: TextAlign.right,
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: row.hint,
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 10,
                            horizontal: 10,
                          ),
                        ),
                      )
                    : Align(
                        key: const ValueKey('view'),
                        alignment: Alignment.centerRight,
                        child: Text(
                          row.controller.text.isEmpty
                              ? row.hint ?? '—'
                              : row.controller.text,
                          textAlign: TextAlign.right,
                          style: const TextStyle(
                            color: LuxeColors.muted,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCatalogSection() {
    final spec = _spec;
    if (spec == null) return const SizedBox();
    // QA 143: grouped thousands, the published range and top speed, and no
    // raw source id ("vinfast_official") on screen. QA 166: only what the
    // maker publishes (catalog_spec_rows.dart).
    final rows = catalogSpecRows(spec);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const LuxeSectionLabel(
          'Catalog xe điện',
          trailing: LuxeTag('Chỉ đọc', color: LuxeColors.steel),
        ),
        LuxeSettingsGroup(
          children: [
            for (final (label, value) in rows) _catalogRow(label, value),
          ],
        ),
      ],
    );
  }

  Widget _catalogRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: LuxeText.caption.copyWith(fontSize: 13)),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: const TextStyle(
                color: LuxeColors.text,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SpecRow {
  final String label;
  final TextEditingController controller;
  final bool isEditing;
  final IconData icon;
  final TextInputType keyboardType;
  final String? hint;

  const _SpecRow({
    required this.label,
    required this.controller,
    required this.isEditing,
    required this.icon,
    this.keyboardType = TextInputType.text,
    this.hint,
  });
}
