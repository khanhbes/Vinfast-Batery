import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/guide_registry.dart';
import '../theme/app_motion.dart';
import '../theme/luxe_theme.dart';
import 'battery_bot_mascot.dart';

/// Explains the highlighted control; never dispatches its action.
class CoachMarkOverlay extends StatefulWidget {
  final List<CoachMarkStep> steps;
  final VoidCallback onFinish;
  final VoidCallback? onSkip;
  final void Function(bool dontShowAgain)? onDontShowAgain;
  final bool showDontShowAgain;

  const CoachMarkOverlay({
    super.key,
    required this.steps,
    required this.onFinish,
    this.onSkip,
    this.onDontShowAgain,
    this.showDontShowAgain = true,
  });

  static OverlayEntry? _activeEntry;
  static bool isActive(OverlayEntry entry) => identical(_activeEntry, entry);

  /// A guide is on screen (one at a time, QA 135).
  static bool get hasActive => _activeEntry != null;

  static void dismissActive() {
    final entry = _activeEntry;
    _activeEntry = null;
    entry?.remove();
  }

  static OverlayEntry? show({
    required BuildContext context,
    required List<CoachMarkStep> steps,
    required VoidCallback onFinish,
    VoidCallback? onSkip,
    void Function(bool dontShowAgain)? onDontShowAgain,
    bool showDontShowAgain = true,
    OverlayState? overlay,
    ModalRoute<dynamic>? route,
  }) {
    final targetOverlay =
        overlay ??
        Overlay.maybeOf(context) ??
        Navigator.maybeOf(context)?.overlay;
    if (targetOverlay == null || steps.isEmpty || !targetOverlay.mounted) {
      return null;
    }
    dismissActive();
    late final OverlayEntry entry;
    // QA 149: the guide lives in the navigator's overlay, above every route.
    // Closing the screen it explains (Pinova Bot's sheet) left it on the app
    // waiting for an anchor that was gone, and it blocked every tap. It now
    // closes with its screen, unseen, so it shows again on the next visit.
    late final AnimationStatusListener onRoute;
    void close(VoidCallback? callback) {
      route?.animation?.removeStatusListener(onRoute);
      // An obsolete overlay must not close or complete its replacement.
      if (!identical(_activeEntry, entry)) return;
      dismissActive();
      callback?.call();
    }

    onRoute = (status) {
      if (status == AnimationStatus.reverse ||
          status == AnimationStatus.dismissed) {
        close(null);
      }
    };
    route?.animation?.addStatusListener(onRoute);

    entry = OverlayEntry(
      builder: (_) => CoachMarkOverlay(
        steps: steps,
        onFinish: () => close(onFinish),
        onSkip: () => close(onSkip),
        onDontShowAgain: onDontShowAgain,
        showDontShowAgain: showDontShowAgain,
      ),
    );
    _activeEntry = entry;
    targetOverlay.insert(entry);
    return entry;
  }

  @override
  State<CoachMarkOverlay> createState() => _CoachMarkOverlayState();
}

class _CoachMarkOverlayState extends State<CoachMarkOverlay>
    with SingleTickerProviderStateMixin {
  final _surfaceKey = GlobalKey();
  int _index = 0;
  bool _dontShowAgain = false;
  bool _closed = false;
  bool _measurementScheduled = false;
  Rect? _target;
  BuildContext? _revealedContext;
  Rect? _revealedViewport;
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
    _observeNextLayout();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _controller.duration = AppMotion.durationFor(context, AppMotion.fast);
    if (!AppMotion.enabled(context)) {
      _controller.value = 1;
    } else if (_controller.value == 0 && !_controller.isAnimating) {
      _controller.forward();
    }
  }

  @override
  void didUpdateWidget(covariant CoachMarkOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_index >= widget.steps.length) _index = 0;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Rect _usableBounds(Size size) {
    final media = MediaQuery.of(context);
    return Rect.fromLTRB(
      media.padding.left + 12,
      media.padding.top + 12,
      math.max(media.padding.left + 12, size.width - media.padding.right - 12),
      math.max(
        media.padding.top + 12,
        size.height -
            math.max(media.viewInsets.bottom, media.padding.bottom) -
            12,
      ),
    );
  }

  /// Observe actual layouts without a timer or scheduling endless new frames.
  /// A late anchor, scroll or keyboard frame will trigger a fresh measurement.
  void _observeNextLayout() {
    if (_measurementScheduled || !mounted || _closed) return;
    _measurementScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measurementScheduled = false;
      if (!mounted || _closed) return;
      _measureAnchor();
      _observeNextLayout();
    });
  }

  void _measureAnchor() {
    if (widget.steps.isEmpty) return;
    final anchorContext = widget.steps[_index].anchorKey.currentContext;
    final anchor = anchorContext?.findRenderObject();
    final surface = _surfaceKey.currentContext?.findRenderObject();
    Rect? visible;
    if (anchor is RenderBox &&
        anchor.attached &&
        anchor.hasSize &&
        surface is RenderBox &&
        surface.attached &&
        surface.hasSize) {
      final rect =
          surface.globalToLocal(anchor.localToGlobal(Offset.zero)) &
          anchor.size;
      var viewport = _usableBounds(surface.size);
      // QA 137: what the list really shows, not the whole screen. A target
      // at the bottom of a list under a fixed bar (Pinova Premium's period
      // switch under the trial button) was "on screen" yet covered, so it
      // was never scrolled into view and the spotlight lit the bar instead.
      final scrollable = anchorContext == null
          ? null
          : Scrollable.maybeOf(anchorContext)?.context.findRenderObject();
      if (scrollable is RenderBox &&
          scrollable.attached &&
          scrollable.hasSize) {
        final shown =
            surface.globalToLocal(scrollable.localToGlobal(Offset.zero)) &
            scrollable.size;
        if (shown.overlaps(viewport)) viewport = viewport.intersect(shown);
      }
      if (rect.overlaps(viewport) && !rect.isEmpty) {
        visible = rect.intersect(viewport);
      }
      if (anchorContext != null &&
          (rect.top < viewport.top || rect.bottom > viewport.bottom) &&
          (_revealedContext != anchorContext ||
              _revealedViewport != viewport)) {
        _revealedContext = anchorContext;
        _revealedViewport = viewport;
        unawaited(_revealAnchor(anchorContext, _index));
      }
    }
    if (_target != visible) setState(() => _target = visible);
  }

  Future<void> _revealAnchor(BuildContext anchor, int stepIndex) async {
    if (!mounted || !anchor.mounted || stepIndex != _index) return;
    await Scrollable.ensureVisible(
      anchor,
      alignment: .45,
      duration: AppMotion.durationFor(context, AppMotion.base),
      curve: AppMotion.enter,
    );
    // Frame callbacks already watch the layout. Do not act on a stale step.
    if (!mounted || _closed || stepIndex != _index) return;
    _observeNextLayout();
  }

  void _changeStep(int index) {
    setState(() {
      _index = index;
      _target = null;
      _revealedContext = null;
      _revealedViewport = null;
    });
    if (AppMotion.enabled(context)) _controller.forward(from: 0);
  }

  void _next() {
    if (_closed || _target == null) return;
    if (_index + 1 < widget.steps.length) {
      _changeStep(_index + 1);
    } else {
      _close(widget.onFinish);
    }
  }

  void _close(VoidCallback callback) {
    if (_closed) return;
    _closed = true;
    if (_dontShowAgain) widget.onDontShowAgain?.call(true);
    callback();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.steps.isEmpty) return const SizedBox.shrink();
    final step = widget.steps[_index];
    final isEn = Localizations.localeOf(context).languageCode == 'en';
    final language = isEn ? 'en' : 'vi';
    final noMotion = !AppMotion.enabled(context);
    return BlockSemantics(
      child: Material(
        color: Colors.transparent,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final bounds = _usableBounds(constraints.biggest);
            return Stack(
              key: _surfaceKey,
              fit: StackFit.expand,
              children: [
                // The spotlight is visual only: even the clear cutout blocks taps.
                const Positioned.fill(child: ModalBarrier(dismissible: false)),
                Positioned.fill(
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: _SpotlightPainter(
                        _target,
                        Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ),
                CustomSingleChildLayout(
                  delegate: _TooltipLayout(
                    bounds,
                    _target,
                    step.tooltipAlignment,
                  ),
                  child: FadeTransition(
                    opacity: _controller.drive(
                      CurveTween(curve: AppMotion.enter),
                    ),
                    child: Semantics(
                      scopesRoute: true,
                      namesRoute: true,
                      explicitChildNodes: true,
                      label: isEn ? 'Quick guide' : 'Hướng dẫn nhanh',
                      child: FocusTraversalGroup(
                        child: Material(
                          key: const ValueKey('coach-tooltip'),
                          color: LuxeColors.sheet,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(22),
                            side: const BorderSide(
                              color: LuxeColors.hairlineStrong,
                            ),
                          ),
                          elevation: 0,
                          clipBehavior: Clip.antiAlias,
                          child: SingleChildScrollView(
                            key: const ValueKey('coach-tooltip-scroll'),
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const ExcludeSemantics(
                                      child: TickerMode(
                                        enabled: false,
                                        child: BatteryBotMascot(
                                          size: BatteryBotSize.avatar,
                                          customWidth: 32,
                                          customHeight: 32,
                                          mood: BatteryBotMood.greeting,
                                          enableFloating: false,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Semantics(
                                        liveRegion: true,
                                        child: Text(
                                          isEn
                                              ? 'Step ${_index + 1} of ${widget.steps.length}'
                                              : 'Bước ${_index + 1} / ${widget.steps.length}',
                                          style: TextStyle(
                                            color: LuxeColors.muted,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: () => _close(
                                        widget.onSkip ?? widget.onFinish,
                                      ),
                                      style: TextButton.styleFrom(
                                        minimumSize: const Size(48, 48),
                                        splashFactory: noMotion
                                            ? NoSplash.splashFactory
                                            : null,
                                        animationDuration:
                                            AppMotion.durationFor(
                                              context,
                                              AppMotion.fast,
                                            ),
                                      ),
                                      child: Text(isEn ? 'Skip' : 'Bỏ qua'),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                // QA 170 R-23: the card keeps the height of
                                // its longest step; it used to jump at every
                                // "Tiếp". The other steps lay out unseen.
                                Stack(
                                  children: [
                                    for (
                                      var i = 0;
                                      i < widget.steps.length;
                                      i++
                                    )
                                      if (i != _index)
                                        Visibility(
                                          visible: false,
                                          maintainSize: true,
                                          maintainAnimation: true,
                                          maintainState: true,
                                          child: _stepText(
                                            context,
                                            widget.steps[i],
                                            language,
                                          ),
                                        ),
                                    _stepText(
                                      context,
                                      step,
                                      language,
                                      waiting: _target == null
                                          ? (isEn
                                                ? 'Waiting for this item to appear. You can skip the guide and open it again in Settings.'
                                                : 'Đang đợi mục này hiển thị. Bạn có thể bỏ qua và mở lại hướng dẫn trong Cài đặt.')
                                          : null,
                                    ),
                                  ],
                                ),
                                if (widget.showDontShowAgain) ...[
                                  const SizedBox(height: 8),
                                  CheckboxListTile(
                                    contentPadding: EdgeInsets.zero,
                                    controlAffinity:
                                        ListTileControlAffinity.leading,
                                    value: _dontShowAgain,
                                    onChanged: (value) => setState(
                                      () => _dontShowAgain = value ?? false,
                                    ),
                                    title: Text(
                                      isEn
                                          ? "Don't show again"
                                          : 'Không tự mở lại',
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 16),
                                Align(
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    alignment: WrapAlignment.end,
                                    children: [
                                      if (_index > 0)
                                        OutlinedButton(
                                          onPressed: () =>
                                              _changeStep(_index - 1),
                                          style: OutlinedButton.styleFrom(
                                            minimumSize: const Size(48, 48),
                                            splashFactory: noMotion
                                                ? NoSplash.splashFactory
                                                : null,
                                            animationDuration:
                                                AppMotion.durationFor(
                                                  context,
                                                  AppMotion.fast,
                                                ),
                                          ),
                                          child: Text(
                                            isEn ? 'Back' : 'Quay lại',
                                          ),
                                        ),
                                      FilledButton(
                                        onPressed: _target == null
                                            ? null
                                            : _next,
                                        style: FilledButton.styleFrom(
                                          minimumSize: const Size(48, 48),
                                          splashFactory: noMotion
                                              ? NoSplash.splashFactory
                                              : null,
                                          animationDuration:
                                              AppMotion.durationFor(
                                                context,
                                                AppMotion.fast,
                                              ),
                                        ),
                                        child: Text(
                                          _index == widget.steps.length - 1
                                              ? (isEn ? 'Done' : 'Hoàn tất')
                                              : (isEn ? 'Next' : 'Tiếp'),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// A step's title and text (QA 170 R-23: also laid out unseen, to size
  /// the card to the longest step).
  Widget _stepText(
    BuildContext context,
    CoachMarkStep step,
    String language, {
    String? waiting,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Semantics(
        header: true,
        child: Text(
          step.title(language),
          style: Theme.of(
            context,
          ).textTheme.titleLarge?.copyWith(color: LuxeColors.text),
        ),
      ),
      const SizedBox(height: 8),
      Text(
        waiting ?? step.description(language),
        style: Theme.of(
          context,
        ).textTheme.bodyMedium?.copyWith(color: LuxeColors.muted, height: 1.4),
      ),
    ],
  );
}

class _TooltipLayout extends SingleChildLayoutDelegate {
  const _TooltipLayout(this.bounds, this.target, this.preferredAlignment);
  final Rect bounds;
  final Rect? target;
  final Alignment preferredAlignment;
  static const gap = 16.0;

  /// Room a full card (title, text, checkbox, buttons) needs at ×1 text.
  static const comfortable = 300.0;

  /// A tall target (the Overview vehicle card) leaves no comfortable room on
  /// either side: dock the card to the bottom over the target's lower part
  /// instead of clipping its buttons (QA 135: "Tiếp" cut off on OnePlus).
  bool get _docked {
    final anchor = target;
    if (anchor == null) return false;
    final above = math.max(0.0, anchor.top - gap - bounds.top);
    final below = math.max(0.0, bounds.bottom - anchor.bottom - gap);
    return math.max(above, below) < math.min(comfortable, bounds.height * .5);
  }

  Rect get _space {
    final anchor = target;
    if (anchor == null || _docked) return bounds;
    final above = math.max(0.0, anchor.top - gap - bounds.top);
    final below = math.max(0.0, bounds.bottom - anchor.bottom - gap);
    // Select usable room, respecting the registry hint only when space permits.
    final preferAbove = preferredAlignment.y < 0;
    final useAbove = (preferAbove && above >= 240) || below < above;
    return useAbove
        ? Rect.fromLTWH(bounds.left, bounds.top, bounds.width, above)
        : Rect.fromLTWH(bounds.left, anchor.bottom + gap, bounds.width, below);
  }

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        maxWidth: math.min(460, bounds.width),
        minWidth: math.min(460, bounds.width),
        maxHeight: _space.height,
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final space = _space;
    final anchor = target;
    final top = _docked
        ? bounds.bottom - childSize.height
        : anchor != null && space.bottom <= anchor.top
        ? space.bottom - childSize.height
        : space.top;
    return Offset(bounds.center.dx - childSize.width / 2, top);
  }

  @override
  bool shouldRelayout(covariant _TooltipLayout oldDelegate) =>
      bounds != oldDelegate.bounds ||
      target != oldDelegate.target ||
      preferredAlignment != oldDelegate.preferredAlignment;
}

class _SpotlightPainter extends CustomPainter {
  const _SpotlightPainter(this.targetRect, this.accent);
  final Rect? targetRect;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final overlay = Path()..addRect(Offset.zero & size);
    if (targetRect != null) {
      final rect = RRect.fromRectAndRadius(
        targetRect!.inflate(6),
        const Radius.circular(14),
      );
      final spotlight = Path()..addRRect(rect);
      canvas.drawPath(
        Path.combine(PathOperation.difference, overlay, spotlight),
        Paint()..color = const Color(0xC2000000),
      );
      // Soft emerald halo, then a fine platinum-emerald rim.
      canvas.drawRRect(
        rect,
        Paint()
          ..color = accent.withValues(alpha: 0.35)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 6
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
      canvas.drawRRect(
        rect,
        Paint()
          ..color = accent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4,
      );
    } else {
      canvas.drawPath(overlay, Paint()..color = const Color(0xC2000000));
    }
  }

  @override
  bool shouldRepaint(covariant _SpotlightPainter oldDelegate) =>
      oldDelegate.targetRect != targetRect || oldDelegate.accent != accent;
}
