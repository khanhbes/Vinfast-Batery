import '../../../core/services/dev_view.dart';
import '../../../core/services/scan_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme/luxe_theme.dart';
import '../../../core/widgets/luxe_kit.dart';
import '../../../core/widgets/luxe_settings.dart';
import '../../../core/widgets/luxe_submit_button.dart';
import '../../../data/services/dashboard_reader.dart';
import '../dashboard_scan_screen.dart';
import '../../../core/utils/number_text.dart';

/// What the owner confirmed: battery % and/or ODO, and where it came from.
/// QA 142: [tempC] is the battery temperature the scan read (°C).
/// QA 166: [cutoff] = the scooter just shut off (a physical 0 %).
typedef BatteryReadingInput = ({
  double? soc,
  double? odoKm,
  String source,
  int? tempC,
  bool cutoff,
});

/// Reads the dashboard (live scan or photo); injectable for tests.
typedef DashboardReadFn =
    Future<DashboardReading?> Function({required bool camera});

/// "% pin và ODO trên đồng hồ" (Task 127). The scooter has no BMS/Bluetooth,
/// so the dashboard is the only ground truth: take a photo (read on the
/// phone), pick one, or type. Nothing is saved until the owner checks it.
///
/// QA 170 R-31 (owner's choice): the one sheet for a battery %. The Charge
/// tab, Sạc đêm and Lộ trình open it through [EditCurrentBatterySheet]
/// with [note], [onConfirmed] and without the ODO or shut-off rows.
class BatteryReadingSheet extends StatefulWidget {
  const BatteryReadingSheet({
    super.key,
    this.initialSoc,
    this.currentOdoKm,
    this.eyebrow = 'Đồng hồ xe',
    this.title = '% pin và ODO hiện tại',
    this.requireSoc = false,
    this.reader,
    this.onSave,
    this.note,
    this.showOdo = true,
    this.showCutoff = true,
    this.confirmLabel,
    this.saveKey = const ValueKey('reading-save'),
    this.onConfirmed,
  });

  /// QA 148: why the % is asked again (an old or estimated number).
  final String? note;
  final bool showOdo;

  /// The "xe vừa tự ngắt" row at a low % (a reading, not a charge start).
  final bool showCutoff;

  /// The button's label for the % typed so far (null: "Lưu").
  final String Function(double? soc)? confirmLabel;
  final Key saveKey;

  /// Without [onSave]: called with the checked numbers, then the sheet
  /// closes at once (no server round trip to wait for).
  final ValueChanged<BatteryReadingInput>? onConfirmed;

  /// Saves on the server while the sheet shows progress (QA 135); returns
  /// the reason when it failed (the sheet stays open with the numbers).
  final Future<String?> Function(BatteryReadingInput input)? onSave;

  final double? initialSoc;
  final double? currentOdoKm;
  final String eyebrow;
  final String title;
  final bool requireSoc;
  final DashboardReadFn? reader;

  static Future<BatteryReadingInput?> show(
    BuildContext context, {
    double? initialSoc,
    double? currentOdoKm,
    String eyebrow = 'Đồng hồ xe',
    String title = '% pin và ODO hiện tại',
    bool requireSoc = false,
    DashboardReadFn? reader,
    Future<String?> Function(BatteryReadingInput input)? onSave,
  }) => showLuxeSheet<BatteryReadingInput>(
    context,
    builder: (_) => BatteryReadingSheet(
      initialSoc: initialSoc,
      currentOdoKm: currentOdoKm,
      eyebrow: eyebrow,
      title: title,
      requireSoc: requireSoc,
      reader: reader,
      onSave: onSave,
    ),
  );

  @override
  State<BatteryReadingSheet> createState() => _BatteryReadingSheetState();
}

class _BatteryReadingSheetState extends State<BatteryReadingSheet> {
  final _soc = TextEditingController();
  final _odo = TextEditingController();
  DashboardReading? _read;

  /// The scan already reported as kept/changed (a failed save retried
  /// does not count twice).
  DashboardReading? _labelled;
  bool _reading = false;

  String? _readError;
  String? _socError;
  String? _odoError;

  /// QA 166: the scooter shut off when its gauge reached this % (asked only
  /// at a low %): a charge from here to full measures the whole battery.
  bool _cutoff = false;
  static const cutoffMaxPct = 5.0;

  bool get _low {
    final value = _number(_soc.text);
    return value != null && value >= 0 && value <= cutoffMaxPct;
  }

  @override
  void initState() {
    super.initState();
    final soc = widget.initialSoc;
    if (soc != null) _soc.text = soc.round().toString();
  }

  @override
  void dispose() {
    _soc.dispose();
    _odo.dispose();
    super.dispose();
  }

  Future<void> _readPhoto(bool camera) async {
    setState(() {
      _reading = true;
      _readError = null;
    });
    try {
      final result = await _readDashboard(camera);
      if (!mounted || result == null) return;
      setState(() {
        _read = result;
        if (result.soc != null) _soc.text = '${result.soc}';
        if (result.odoKm != null) _odo.text = _plain(result.odoKm!);
        _socError = null;
        _odoError = null;
      });
      HapticFeedback.selectionClick();
    } on Object {
      if (mounted) {
        setState(
          () => _readError = 'Không đọc được ảnh. Hãy thử lại hoặc nhập tay.',
        );
      }
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  /// The camera opens the live scanner (QA 131); it can hand over to the
  /// gallery. Tests inject [BatteryReadingSheet.reader].
  Future<DashboardReading?> _readDashboard(bool camera) async {
    final injected = widget.reader;
    if (injected != null) return injected(camera: camera);
    if (camera) {
      return scanDashboard(context, lastOdoKm: widget.currentOdoKm);
    }
    final lastOdo = widget.currentOdoKm;
    return DashboardReader().read(
      camera: false,
      lastOdoKm: lastOdo != null && lastOdo > 0 ? lastOdo : null,
    );
  }

  static String _plain(double km) =>
      km == km.roundToDouble() ? '${km.round()}' : km.toStringAsFixed(1);

  double? _number(String text) =>
      double.tryParse(text.trim().replaceAll(' ', '').replaceAll(',', '.'));

  String? _saveError;

  Future<bool> _save() async {
    final socText = _soc.text.trim();
    final odoText = _odo.text.trim();
    double? soc;
    double? odo;
    String? socError;
    String? odoError;
    if (socText.isNotEmpty) {
      soc = _number(socText);
      if (soc == null || soc < 0 || soc > 100) {
        socError = 'Nhập % từ 0 đến 100.';
      }
    } else if (widget.requireSoc) {
      socError = 'Nhập % pin trên đồng hồ.';
    }
    if (odoText.isNotEmpty) {
      odo = _number(odoText);
      final previous = widget.currentOdoKm;
      if (odo == null || odo < 0 || odo > 999999) {
        odoError = 'Nhập số km từ 0 đến 999 999.';
      } else if (previous != null && previous > 0 && odo < previous - 0.5) {
        odoError =
            'ODO không thể nhỏ hơn lần trước (${groupThousands(previous.round())} km). '
            'Nếu lần trước nhập nhầm, sửa ở Cài đặt → Xe của tôi → Thông số chi tiết.';
      }
    }
    if (socError == null && odoError == null && soc == null && odo == null) {
      socError = 'Nhập % pin hoặc ODO.';
    }
    if (socError != null || odoError != null) {
      setState(() {
        _socError = socError;
        _odoError = odoError;
      });
      return false;
    }
    final read = _read;
    if (read != null && !identical(read, _labelled)) {
      _labelled = read;
      labelScan(read, soc: soc, odoKm: odo);
    }
    final fromPhoto =
        read != null &&
        ((soc != null && read.soc == soc.round()) ||
            (odo != null && read.odoKm == odo));
    final BatteryReadingInput input = (
      soc: soc,
      odoKm: odo,
      source: fromPhoto ? 'photo' : 'manual',
      tempC: read?.tempC,
      cutoff: _cutoff && soc != null && soc <= cutoffMaxPct,
    );
    final save = widget.onSave;
    if (widget.onConfirmed case final confirmed?) {
      HapticFeedback.lightImpact();
      confirmed(input);
      Navigator.of(context).pop();
      return true;
    }
    if (save == null) {
      HapticFeedback.lightImpact();
      Navigator.of(context).pop(input);
      return true;
    }
    setState(() => _saveError = null);
    final error = await save(input);
    if (!mounted) return error == null;
    if (error != null) {
      setState(() => _saveError = error);
      return false;
    }
    // The tick shows, then the sheet closes (QA 135).
    Future.delayed(const Duration(milliseconds: 950), () {
      if (mounted) Navigator.of(context).pop(input);
    });
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final read = _read;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        20,
        4,
        20,
        24 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LuxeSheetHeader(
            eyebrow: widget.eyebrow,
            title: widget.title,
            caption: widget.showOdo
                ? 'Quét đồng hồ: đưa camera vào, app tự nhận % pin và ODO. '
                      'Bạn kiểm tra lại trước khi lưu.'
                : 'Nhập đúng số % trên đồng hồ xe, hoặc quét đồng hồ.',
            trailing: LuxeCircleButton(
              icon: Icons.close_rounded,
              tooltip: 'Đóng',
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
          if (widget.note case final note?) ...[
            const SizedBox(height: 12),
            Text(
              note,
              key: const ValueKey('start-soc-saved-note'),
              style: LuxeText.caption.copyWith(color: LuxeColors.champagne),
            ),
          ],
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              FilledButton.tonalIcon(
                key: const ValueKey('reading-camera'),
                onPressed: _reading ? null : () => _readPhoto(true),
                icon: const Icon(Icons.document_scanner_rounded),
                label: const Text('Quét đồng hồ'),
                style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
              ),
              OutlinedButton.icon(
                key: const ValueKey('reading-gallery'),
                onPressed: _reading ? null : () => _readPhoto(false),
                icon: const Icon(Icons.photo_library_rounded),
                label: const Text('Chọn ảnh'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
              ),
            ],
          ),
          if (_reading) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(minHeight: 2),
          ],
          if (_readError != null) ...[
            const SizedBox(height: 12),
            LuxeNotice(
              icon: Icons.error_outline_rounded,
              color: LuxeColors.danger,
              message: _readError!,
            ),
          ] else if (read != null) ...[
            const SizedBox(height: 12),
            LuxeNotice(
              key: const ValueKey('reading-ocr-result'),
              icon: read.isEmpty
                  ? Icons.help_outline_rounded
                  : Icons.document_scanner_rounded,
              color: LuxeColors.champagne,
              message: read.isEmpty
                  ? 'Chưa đọc được số nào. Chụp gần, thẳng, đủ sáng và không '
                        'lóa, hoặc nhập tay.'
                  : '${read.aiAssisted
                            ? 'Đọc bằng AI ảnh'
                            : read.frames > 0
                            ? 'Đã khớp qua ${read.frames} khung hình'
                            : 'Đọc được'}: '
                        '${[if (read.soc != null) '${read.soc}%', if (read.odoKm != null) 'ODO ${_plain(read.odoKm!)} km'].join(' · ')}. '
                        'So lại với đồng hồ xe rồi bấm Lưu.',
            ),
            if (read.odoCandidates.length > 1 || read.socCandidates.length > 1)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final value in read.socCandidates.take(4))
                      ActionChip(
                        label: Text('$value%'),
                        onPressed: () => setState(() => _soc.text = '$value'),
                        materialTapTargetSize: MaterialTapTargetSize.padded,
                      ),
                    for (final value in read.odoCandidates)
                      ActionChip(
                        label: Text('${_plain(value)} km'),
                        onPressed: () =>
                            setState(() => _odo.text = _plain(value)),
                        materialTapTargetSize: MaterialTapTargetSize.padded,
                      ),
                  ],
                ),
              ),
          ],
          if (read?.tempC case final temp?) ...[
            const SizedBox(height: 10),
            BatteryTempLine(key: const ValueKey('reading-temp'), tempC: temp),
          ],
          const SizedBox(height: 16),
          TextField(
            key: const ValueKey('reading-soc'),
            controller: _soc,
            keyboardType: TextInputType.number,
            // QA 143: "8031500" fit in the % field until Save.
            inputFormatters: [
              // QA 150: dropping the dot turned "50.5" into "505".
              TextInputFormatter.withFunction(
                (old, next) =>
                    RegExp(r'^\d{0,3}$').hasMatch(next.text) ? next : old,
              ),
            ],
            textInputAction: TextInputAction.next,
            onChanged: (_) {
              // The shut-off question shows only at a low %.
              setState(() => _socError = null);
            },
            decoration: InputDecoration(
              labelText: widget.requireSoc
                  ? '% pin trên đồng hồ'
                  : '% pin trên đồng hồ (không bắt buộc)',
              suffixText: '%',
              errorText: _socError,
              errorMaxLines: 3,
            ),
          ),
          if (_low && widget.showCutoff) ...[
            const SizedBox(height: 8),
            LuxeSettingsGroup(
              children: [
                LuxeSettingsRow(
                  key: const ValueKey('reading-cutoff'),
                  icon: Icons.power_settings_new_rounded,
                  title: 'Xe vừa tự ngắt vì hết pin',
                  // QA 166 (2): the shut-off follows the gauge, which drifts
                  // between full charges (14 points on the owner's).
                  subtitle: DevViewScope.on(context)
                      ? 'Ghi lại xe ngắt ở mấy %. Đồng hồ trôi giữa hai lần sạc '
                            'đầy, nên 0% lúc xe ngắt chưa chắc là pin đã cạn thật.'
                      : null,
                  onTap: () => setState(() => _cutoff = !_cutoff),
                  trailing: LuxeSwitch(
                    value: _cutoff,
                    semanticLabel: 'Xe vừa tự ngắt vì hết pin',
                    onChanged: (value) => setState(() => _cutoff = value),
                  ),
                ),
              ],
            ),
          ],
          if (widget.showOdo) ...[
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('reading-odo'),
              controller: _odo,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: [LengthLimitingTextInputFormatter(8)],
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _save(),
              onChanged: (_) {
                if (_odoError != null) setState(() => _odoError = null);
              },
              decoration: InputDecoration(
                labelText: 'Số ODO (không bắt buộc)',
                hintText:
                    widget.currentOdoKm == null || widget.currentOdoKm == 0
                    ? 'Ví dụ: 1250'
                    : 'Lần trước: ${groupThousands(widget.currentOdoKm!.round())} km',
                suffixText: 'km',
                hintMaxLines: 2,
                errorText: _odoError,
                // QA 143: the hint where to fix a wrong ODO is two lines.
                errorMaxLines: 3,
              ),
            ),
          ],
          const SizedBox(height: 14),
          LuxeNotice(
            icon: Icons.lock_outline_rounded,
            message: DevViewScope.pick(
              context,
              // The short one still says where the photo may go.
              'Ảnh đọc trên điện thoại; khi cần, máy chủ đọc giúp và không lưu.',
              // QA 143: the scan has a server fallback (QA 135).
              'Ảnh được đọc trên điện thoại. Khi máy không đọc được, một ảnh '
                  'đen trắng vùng đồng hồ được gửi lên máy chủ để AI đọc và '
                  'không được lưu lại. Hai lần nhập '
                  'có cả % và ODO (không sạc ở giữa) thành một chuyến đi để AI '
                  'học hao pin của xe bạn.',
            ),
          ),
          const SizedBox(height: 18),
          if (_saveError != null) ...[
            LuxeNotice(
              key: const ValueKey('reading-save-error'),
              icon: Icons.error_outline_rounded,
              color: LuxeColors.danger,
              message: _saveError!,
            ),
            const SizedBox(height: 12),
          ],
          if (widget.onConfirmed != null)
            FilledButton(
              key: widget.saveKey,
              onPressed: _reading ? null : _save,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(54),
              ),
              child: Text(
                widget.confirmLabel?.call(_number(_soc.text)) ?? 'Lưu',
              ),
            )
          else
            LuxeSubmitButton(
              key: widget.saveKey,
              label: widget.confirmLabel?.call(_number(_soc.text)) ?? 'Lưu',
              busyLabel: 'Đang lưu…',
              doneLabel: 'Đã lưu',
              onPressed: _reading ? null : _save,
            ),
        ],
      ),
    );
  }
}
