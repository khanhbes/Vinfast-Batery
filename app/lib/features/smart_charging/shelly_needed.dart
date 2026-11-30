import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/luxe_theme.dart';
import '../../core/providers/entitlement_provider.dart';
import '../../core/theme/plan_style.dart';
import '../../data/models/entitlement.dart';
import '../../data/models/shelly_connection_state.dart';
import '../../data/services/shelly_connection_coordinator.dart';
import 'smart_charger_setup_hub_screen.dart';

/// QA 171 D2: the one sentence for "how many charges are needed".
String chargesNeeded(int need, int have) =>
    'Cần $need lần sạc qua ổ Shelly · đã có $have';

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
    this.preview,
  });

  /// QA 171 C3: shown under the line while no plug is linked: the page's own
  /// blocks with fixed sample figures, wrapped in [ShellySamplePreview].
  final Widget? preview;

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
        final line = ShellyNeededLine(what: what);
        if (preview == null) return line;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [line, const SizedBox(height: 14), preview!],
        );
      },
    );
  }
}

class ShellyNeededLine extends StatelessWidget {
  const ShellyNeededLine({super.key, required this.what});
  final String what;

  /// What works without a plug; "Lộ trình" only when the plan has it
  /// (QA 171 N-08).
  static bool _hasTripPlanner(BuildContext context) {
    try {
      return ProviderScope.containerOf(
        context,
        listen: false,
      ).read(entitlementProvider).allows(PremiumFeature.tripEstimate);
    } on Object {
      return true;
    }
  }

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
          'vẫn dùng được theo dõi pin, '
          '${_hasTripPlanner(context) ? 'Lộ trình, ' : ''}Bảo dưỡng và '
          'Pinova Bot.',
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

/// A faded, untouchable sample of a page's blocks (QA 171 C3), labelled so it
/// is never mistaken for the owner's numbers. Screen readers get one
/// sentence.
class ShellySamplePreview extends StatelessWidget {
  const ShellySamplePreview({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text('VÍ DỤ · không phải số của bạn', style: LuxeText.label),
      const SizedBox(height: 8),
      Semantics(
        label: 'Hình minh họa tính năng',
        container: true,
        child: ExcludeSemantics(
          child: IgnorePointer(child: Opacity(opacity: 0.4, child: child)),
        ),
      ),
    ],
  );
}
