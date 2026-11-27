import 'package:flutter/material.dart';

import '../../core/theme/luxe_theme.dart';
import '../../core/theme/plan_style.dart';
import '../../data/models/shelly_connection_state.dart';
import '../../data/services/shelly_connection_coordinator.dart';
import 'smart_charger_setup_hub_screen.dart';

/// QA 170 R-12 (owner's choice): where a block needs the Shelly plug and none
/// is linked, one line says so, says what works without it, and offers a way
/// to learn about the plug. [child] shows once a plug is linked.
class ShellyNeeded extends StatelessWidget {
  const ShellyNeeded({
    super.key,
    required this.what,
    this.child,
    this.coordinator,
    this.quiet = false,
  });

  /// What needs the plug, e.g. "Lịch sử sạc".
  final String what;
  final Widget? child;
  final ShellyConnectionCoordinator? coordinator;

  /// Shows nothing (not the line) while no plug is linked: for blocks that
  /// only work with the plug, when the screen already shows the line.
  final bool quiet;

  static bool linked(ShellyConnectionSnapshot? s) =>
      s?.isLinked == true || s?.state == ShellyConnectionFlowState.connected;

  @override
  Widget build(BuildContext context) {
    final source = coordinator ?? ShellyConnectionCoordinator.shared;
    return StreamBuilder<ShellyConnectionSnapshot>(
      stream: source.states,
      initialData: source.current,
      builder: (context, snapshot) {
        if (linked(snapshot.data)) return child ?? const SizedBox.shrink();
        if (quiet) return const SizedBox.shrink();
        return ShellyNeededLine(what: what);
      },
    );
  }
}

class ShellyNeededLine extends StatelessWidget {
  const ShellyNeededLine({super.key, required this.what});
  final String what;

  @override
  Widget build(BuildContext context) => LuxeGlass(
    key: const ValueKey('shelly-needed'),
    quiet: true,
    padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '$what cần ổ cắm thông minh Shelly (mua riêng). Chưa có ổ, bạn '
          'vẫn dùng được theo dõi pin, Lộ trình, Bảo dưỡng và Pinova Bot.',
          style: LuxeText.body.copyWith(color: LuxeColors.muted),
        ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const ValueKey('shelly-needed-learn'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const SmartChargerSetupHubScreen(),
              ),
            ),
            style: TextButton.styleFrom(
              foregroundColor: context.planAccent,
              minimumSize: const Size(48, 48),
            ),
            icon: const Icon(Icons.power_rounded, size: 18),
            label: const Text('Tìm hiểu ổ Shelly'),
          ),
        ),
      ],
    ),
  );
}
