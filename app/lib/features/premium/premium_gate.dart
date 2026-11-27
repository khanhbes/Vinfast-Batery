import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/entitlement_provider.dart';
import '../../core/theme/luxe_theme.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../data/models/entitlement.dart';
import 'plan_tag.dart';
import 'premium_screen.dart';

/// Premium gates in the app (QA 135). The server is the authority; these
/// only explain a lock before the owner runs into a server refusal.
abstract final class PremiumGate {
  /// True when [feature] is in the plan; otherwise shows the upgrade sheet.
  static bool check(
    BuildContext context,
    WidgetRef ref,
    PremiumFeature feature,
  ) {
    if (ref.read(entitlementProvider).allows(feature)) return true;
    showUpgrade(context, feature);
    return false;
  }

  /// The server refused because of the plan (HTTP 403 `premiumRequired`).
  static bool isPremiumError(Object? error) {
    final text = error?.toString() ?? '';
    return text.contains('premiumRequired') ||
        text.contains('cần gói Pro') ||
        text.contains('cần gói Ultra');
  }

  /// The account reached its plan's vehicle limit (server 409
  /// `vehicleLimitReached`).
  static Future<void> showVehicleLimit(BuildContext context) {
    final plan = ProviderScope.containerOf(context).read(entitlementProvider);
    final next = plan.tier == PlanTier.free ? PlanTier.pro : PlanTier.ultra;
    return _sheet(
      context,
      tier: next,
      title: 'Thêm xe',
      message:
          'Gói ${plan.tier.label} có tối đa ${plan.maxVehicles} xe. '
          'Pro có ${PlanTable.maxVehicles[PlanTier.pro]} xe, Ultra tối đa '
          '${PlanTable.maxVehicles[PlanTier.ultra]} xe.',
      highlight: null,
    );
  }

  static Future<void> showUpgrade(
    BuildContext context,
    PremiumFeature feature,
  ) {
    // Device check 27/11: the trial was promised to every account, also one
    // with a paid plan; the Premium page offers the trial only to an
    // account without one, and so does this sheet.
    final plan = ProviderScope.containerOf(context).read(entitlementProvider);
    return _sheet(
      context,
      tier: feature.tier,
      title: feature.label,
      message: upgradeMessage(feature, plan),
      highlight: feature,
    );
  }

  @visibleForTesting
  static String upgradeMessage(PremiumFeature feature, Entitlement plan) =>
      'Tính năng này có trong gói ${feature.tier.label}'
      '${feature.tier == PlanTier.pro ? ' và Ultra' : ''}.'
      '${plan.trialAvailable && !plan.isPremium ? ' Bạn có thể dùng thử Ultra miễn phí '
                '${plan.trialDays} ngày, không cần thanh toán.' : ''}';

  static Future<void> _sheet(
    BuildContext context, {
    required PlanTier tier,
    required String title,
    required String message,
    required PremiumFeature? highlight,
  }) => showLuxeSheet<void>(
    context,
    builder: (sheet) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LuxeSheetHeader(
            key: const ValueKey('premium-gate-sheet'),
            eyebrow: 'Pinova ${tier.label}',
            title: title,
            trailing: PremiumBadge(tier: tier),
          ),
          const SizedBox(height: 10),
          Text(message, style: LuxeText.body),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const ValueKey('premium-gate-open'),
              onPressed: () {
                Navigator.of(sheet).pop();
                PremiumScreen.open(context, highlight: highlight);
              },
              child: const Text('Xem gói Premium'),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: TextButton(
              onPressed: () => Navigator.of(sheet).pop(),
              child: const Text('Để sau'),
            ),
          ),
        ],
      ),
    ),
  );
}

/// "PRO" / "ULTRA" tag next to a locked entry.
class PremiumBadge extends StatelessWidget {
  const PremiumBadge({super.key, required this.tier});
  final PlanTier tier;

  @override
  Widget build(BuildContext context) => PlanTag(tier: tier);
}

/// An entry to a feature outside the plan (QA 136): drawn in grey and never
/// opens the feature. A tap on it explains the plan it needs (QA 150); its
/// plan tag opens Pinova Premium at that feature. Inside the plan it is just
/// [child].
///
/// QA 139: grey and a little darker instead of 38 % opacity, so the text
/// that sells the feature stays readable (secondary text about 4.8:1)
/// while icons and accents lose their colour; it fills its parent like the
/// child would (a locked grid tile used to shrink to half width).
class PremiumLocked extends ConsumerWidget {
  const PremiumLocked({
    super.key,
    required this.feature,
    required this.child,
    this.tagAlignment = AlignmentDirectional.topEnd,
    this.tagPadding = const EdgeInsets.all(4),
    this.allowed,
    this.reserveTagSpace = false,
  });

  final PremiumFeature feature;
  final Widget child;

  /// The answer when the screen already holds it (no provider read).
  final bool? allowed;

  /// Rows: the tag never covers the row's text (QA 137: "ULTRA" sat on
  /// "…ngắt sớm khi ổ nóng"). QA 170 R-23: it sits on the card's top edge
  /// instead of taking a column at the end, so the row keeps its width.
  final bool reserveTagSpace;
  final AlignmentGeometry tagAlignment;
  final EdgeInsetsGeometry tagPadding;

  /// Brightness kept after the grey filter.
  static const lockedBrightness = 0.8;

  static const _lum = [0.2126, 0.7152, 0.0722];

  /// Luminance grey scaled by [lockedBrightness]; alpha unchanged.
  static final ColorFilter lockedFilter = ColorFilter.matrix([
    for (var row = 0; row < 3; row++) ...[
      for (final w in _lum) w * lockedBrightness,
      0,
      0,
    ],
    0,
    0,
    0,
    1,
    0,
  ]);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bool open =
        allowed ??
        ref.watch(
          entitlementProvider.select<bool>((plan) => plan.allows(feature)),
        );
    if (open) return child;
    final tier = feature.tier;
    final scaler = MediaQuery.textScalerOf(context);
    // QA 138 (QA-08): at large text the tag sits above the row. QA 170
    // R-23: below that it straddles the card's top edge; its lower half
    // stays in the card's top padding, above the row's text.
    final stacked = reserveTagSpace && scaler.scale(1) > 1.15;
    final edge = reserveTagSpace && !stacked;
    final edgeTop = scaler.scale(_edgeLift);
    return Stack(
      key: ValueKey('premium-locked-${feature.id}'),
      fit: StackFit.passthrough,
      children: [
        // Device check 27/11: its own node (it merged into the parent and
        // TalkBack framed the whole grid), and a tap that TalkBack can send:
        // "disabled" with the gesture excluded left no way to the
        // explanation QA 150 opens on a tap.
        Semantics(
          container: true,
          button: true,
          label: '${feature.label}, cần gói ${tier.label}',
          onTap: () => PremiumGate.showUpgrade(context, feature),
          excludeSemantics: true,
          // QA 150: a tap on the locked entry itself did nothing, which read
          // as a broken app. The feature stays closed; the tap explains why.
          child: GestureDetector(
            key: ValueKey('premium-locked-body-${feature.id}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => PremiumGate.showUpgrade(context, feature),
            child: IgnorePointer(
              child: ColorFiltered(
                colorFilter: lockedFilter,
                child: !reserveTagSpace
                    ? child
                    : Padding(
                        padding: EdgeInsets.only(
                          top: stacked ? scaler.scale(30) : edgeTop,
                        ),
                        child: child,
                      ),
              ),
            ),
          ),
        ),
        if (edge)
          // The tag's 48 dp hit box is centred on the pill; the half above
          // the Stack is clipped (transparent), the pill itself stays whole.
          PositionedDirectional(
            top: edgeTop - 24,
            end: 18,
            child: _tag(context, tier),
          )
        else
          Positioned.fill(
            child: Align(
              alignment: stacked ? AlignmentDirectional.topEnd : tagAlignment,
              child: Padding(
                padding: stacked
                    ? const EdgeInsetsDirectional.only(top: 4, end: 10)
                    : tagPadding,
                child: _tag(context, tier),
              ),
            ),
          ),
      ],
    );
  }

  /// Half the small tag's height: the pill's centre lands on the edge.
  static const double _edgeLift = 10;

  Widget _tag(BuildContext context, PlanTier tier) => PlanTag(
    key: ValueKey('premium-locked-tag-${feature.id}'),
    tier: tier,
    semanticLabel: 'Xem gói ${tier.label} để mở ${feature.label}',
    onTap: () => PremiumScreen.open(context, highlight: feature),
  );
}

/// A feature screen behind the plan (QA 136): however it is reached (a tile,
/// Pinova Bot, a notification), without the plan it shows Pinova Premium
/// for that feature instead.
class PremiumRequired extends ConsumerWidget {
  const PremiumRequired({
    super.key,
    required this.feature,
    required this.child,
  });

  final PremiumFeature feature;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final allowed = ref.watch(
      entitlementProvider.select((plan) => plan.allows(feature)),
    );
    return allowed ? child : PremiumScreen(highlight: feature);
  }
}
