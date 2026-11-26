import 'package:flutter/material.dart';

import '../../../core/widgets/luxe_kit.dart';
import '../../../data/services/dashboard_reader.dart';
import 'battery_reading_sheet.dart';

/// The battery % before a charge (Charge tab, Sạc đêm, Lộ trình).
///
/// QA 170 R-31 (owner's choice): the same sheet as "% pin và ODO" on the
/// Overview ([BatteryReadingSheet]); this only sets what differs: the
/// question before a charge (QA 148), the ODO only where the caller keeps
/// it, and the answer handed back at once instead of saved as a reading.
class EditCurrentBatterySheet extends StatelessWidget {
  const EditCurrentBatterySheet({
    super.key,
    required this.initialPercent,
    required this.onSave,
    this.savedNote,
    this.scan,
    this.scanReading,
    this.onOdo,
    this.lastOdoKm,
  });

  final double initialPercent;
  final ValueChanged<double> onSave;

  /// QA 148: asking before a charge, because the saved number may be old.
  final String? savedNote;

  /// Reads the % from the dashboard; without one the sheet's own scanner
  /// runs.
  final Future<int?> Function()? scan;

  /// QA 158: reads both numbers; preferred over [scan] when given.
  final Future<({int? soc, double? odoKm})?> Function()? scanReading;

  /// QA 158: the odometer before a charge, optional. The field shows only
  /// when this is given.
  final ValueChanged<double?>? onOdo;
  final double? lastOdoKm;

  static Future<void> show(
    BuildContext context, {
    required double initialPercent,
    required ValueChanged<double> onSave,
    String? savedNote,
    Future<int?> Function()? scan,
    Future<({int? soc, double? odoKm})?> Function()? scanReading,
    ValueChanged<double?>? onOdo,
    double? lastOdoKm,
  }) => showLuxeSheet<void>(
    context,
    builder: (_) => EditCurrentBatterySheet(
      initialPercent: initialPercent,
      onSave: onSave,
      savedNote: savedNote,
      scan: scan,
      scanReading: scanReading,
      onOdo: onOdo,
      lastOdoKm: lastOdoKm,
    ),
  );

  DashboardReadFn? get _reader {
    final both = scanReading;
    if (both != null) {
      return ({required bool camera}) async {
        final read = await both();
        return read == null
            ? null
            : DashboardReading(soc: read.soc, odoKm: read.odoKm);
      };
    }
    final socOnly = scan;
    if (socOnly != null) {
      return ({required bool camera}) async {
        final soc = await socOnly();
        return soc == null ? null : DashboardReading(soc: soc);
      };
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final start = initialPercent.clamp(0.0, 100.0);
    return BatteryReadingSheet(
      eyebrow: savedNote == null ? 'Pin hiện tại' : 'Trước khi sạc',
      title: savedNote == null
          ? 'Chỉnh mức pin hiện tại'
          : 'Đồng hồ xe đang báo bao nhiêu %?',
      initialSoc: start,
      currentOdoKm: lastOdoKm,
      requireSoc: true,
      note: savedNote,
      showOdo: onOdo != null,
      showCutoff: false,
      reader: _reader,
      saveKey: const ValueKey('start-soc-confirm'),
      // QA 148: one tap says the saved number is right.
      confirmLabel: (soc) =>
          savedNote != null && soc != null && soc.round() == start.round()
          ? 'Đúng số trên xe'
          : 'Xác nhận mức pin',
      onConfirmed: (input) {
        onOdo?.call(input.odoKm);
        onSave(input.soc!.roundToDouble());
      },
    );
  }
}
