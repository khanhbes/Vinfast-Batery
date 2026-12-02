import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/ai/assistant_sheet.dart';
import '../../features/ai/services/app_assistant_host.dart';
import '../../features/ai/services/event_bubble_source.dart';
import '../../features/tips/tips_screen.dart';
import '../providers/app_state_providers.dart';
import '../services/assistant_context_coordinator.dart';
import '../theme/luxe_theme.dart';
import 'battery_bot_mascot.dart';
import '../theme/plan_style.dart';

/// Widget Mascot nổi (Floating Action Bot) kèm bong bóng thoại chủ động (Proactive Speech Bubble)
class FloatingBatteryBot extends ConsumerStatefulWidget {
  /// Layout offset that leaves 28 dp of the tucked (×0.86) 56 dp button
  /// visible: 56 − 28 − 56 × 0.14 / 2.
  static const dockedRight = -24.0;

  /// Bottom padding for pages whose last line sits at the button's height:
  /// the button's height plus 16 dp, so that line scrolls above it.
  static const clearance = 56.0 + 16.0;

  const FloatingBatteryBot({
    super.key,
    this.initialBottom = 20.0,
    this.initialRight = 16.0,
  });

  final double initialBottom;
  final double initialRight;

  @override
  ConsumerState<FloatingBatteryBot> createState() => _FloatingBatteryBotState();
}

class _FloatingBatteryBotState extends ConsumerState<FloatingBatteryBot>
    with SingleTickerProviderStateMixin {
  late double _bottom;
  late double _right;
  late AnimationController _pulseController;
  late Animation<double> _pulseAnimation;

  @override
  void initState() {
    super.initState();
    _bottom = widget.initialBottom;
    _right = widget.initialRight;

    // Static: an endless decorative pulse over every tab broke the LUXE
    // motion rule and cost frames (Task 125).
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    );

    _pulseAnimation = Tween<double>(begin: 1.0, end: 1.06).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  void _openSheet({String? initialQuery}) {
    HapticFeedback.lightImpact();
    ref.read(assistantContextCoordinatorProvider).dismissBubble();
    InteractiveAssistantSheet.show(context, initialQuery: initialQuery);
  }

  /// QA 163: a tip bubble opens its tip in "Mẹo nhỏ" (not the chat).
  /// QA 172 GĐ4: an event bubble opens its screen (the phiên sạc, Giám sát
  /// sạc, Bảo dưỡng) the way Pinova Bot's `navigate` does.
  void _openBubble(String text) {
    final coordinator = ref.read(assistantContextCoordinatorProvider);
    final screen = coordinator.bubbleScreen;
    if (screen != null) {
      HapticFeedback.lightImpact();
      final sessionId = coordinator.bubbleSessionId;
      coordinator.dismissBubble();
      unawaited(
        ref
            .read(assistantActionHostProvider)
            .navigate(screen, sessionId: sessionId),
      );
      return;
    }
    final tipId = coordinator.bubbleTipId;
    if (tipId == null) {
      _openSheet(initialQuery: text);
      return;
    }
    HapticFeedback.lightImpact();
    coordinator.dismissBubble();
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => TipsScreen(highlightId: tipId)),
    );
  }

  @override
  Widget build(BuildContext context) {
    // QA 172 GĐ4: keeps the event sources (inbox, milestones) listening
    // while the bot is on screen.
    ref.watch(assistantEventsProvider);
    final coordinator = ref.watch(assistantContextCoordinatorProvider);
    final isBubbleVisible = coordinator.isBubbleVisible;
    final bubbleText = coordinator.bubbleText;
    // QA 151: with nothing to say the face still tells the truth: bolt
    // eyes while a vehicle really charges, asleep late at night.
    final charging =
        Firebase.apps.isNotEmpty &&
        ref.watch(activeChargingSessionProvider).sessions.isNotEmpty;
    final mood = isBubbleVisible
        ? coordinator.bubbleMood
        : coordinator.restingMood(charging: charging);

    // Tự ẩn khi bàn phím ảo mở
    final isKeyboardOpen = MediaQuery.of(context).viewInsets.bottom > 0;
    if (isKeyboardOpen) {
      return const SizedBox.shrink();
    }

    final screenSize = MediaQuery.of(context).size;
    // QA 171 C2 (owner's choice): at every text size the button is tucked
    // into the edge whenever no bubble is visible (28 dp of it show, 48 dp
    // tall) and opens only to speak a bubble, still tappable.
    final isDocked = !isBubbleVisible;
    // QA 149: off the screen while the user scrolls down (tiles slid under
    // the tucked-in button), back tucked in when the scroll stops.
    final away = coordinator.isScrollingAway && !isBubbleVisible;
    final effectiveRight = away
        ? -80.0
        : isDocked
        ? FloatingBatteryBot.dockedRight
        : _right;
    final effectiveOpacity = away
        ? 0.0
        : isDocked
        ? 0.75
        : 1.0;
    final effectiveScale = isDocked ? 0.86 : 1.0;
    final showBubble = isBubbleVisible && !isDocked && bubbleText != null;

    return AnimatedPositioned(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOutCubic,
      bottom: _bottom,
      right: effectiveRight,
      child: IgnorePointer(
        ignoring: away,
        child: ExcludeSemantics(
          excluding: away,
          child: GestureDetector(
            onPanUpdate: (details) {
              if (isDocked) {
                ref.read(assistantContextCoordinatorProvider).setDocked(false);
              }
              setState(() {
                // Cập nhật vị trí kéo thả trong vùng an toàn của màn hình
                _bottom = (_bottom - details.delta.dy).clamp(
                  16.0,
                  screenSize.height - 180.0,
                );
                _right = (_right - details.delta.dx).clamp(
                  16.0,
                  screenSize.width - 80.0,
                );
              });
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Bong bóng lời thoại ngữ cảnh (Proactive Speech Bubble)
                AnimatedOpacity(
                  opacity: showBubble ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 300),
                  child: AnimatedScale(
                    scale: showBubble ? 1.0 : 0.8,
                    duration: const Duration(milliseconds: 300),
                    curve: Curves.easeOutBack,
                    child: showBubble
                        ? Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            constraints: BoxConstraints(
                              maxWidth: screenSize.width * 0.72,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              // Solid: a see-through bubble let the card
                              // text behind it show through (device check).
                              color: LuxeColors.sheet,
                              borderRadius: BorderRadius.circular(
                                20,
                              ).copyWith(bottomRight: const Radius.circular(6)),
                              border: Border.all(
                                color: context.planAccent.withValues(
                                  alpha: 0.45,
                                ),
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: context.planAccent.withValues(
                                    alpha: 0.15,
                                  ),
                                  blurRadius: 18,
                                ),
                                const BoxShadow(
                                  color: Color(0x66000000),
                                  blurRadius: 14,
                                  offset: Offset(0, 6),
                                ),
                              ],
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  // QA 172 GĐ4: the text opens a screen, so
                                  // its tap area is as tall as the close
                                  // button (48 dp) and reads as a button.
                                  child: Semantics(
                                    button: true,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () => _openBubble(bubbleText),
                                      child: Container(
                                        constraints: const BoxConstraints(
                                          minHeight: 48,
                                        ),
                                        alignment: Alignment.centerLeft,
                                        child: Text(
                                          bubbleText,
                                          style: const TextStyle(
                                            fontSize: 13,
                                            color: LuxeColors.text,
                                            height: 1.4,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                IconButton(
                                  tooltip: 'Đóng gợi ý Pinova Bot',
                                  constraints: const BoxConstraints(
                                    minWidth: 48,
                                    minHeight: 48,
                                  ),
                                  onPressed: () {
                                    ref
                                        .read(
                                          assistantContextCoordinatorProvider,
                                        )
                                        .dismissBubble();
                                  },
                                  icon: const Icon(
                                    Icons.close_rounded,
                                    size: 14,
                                    color: LuxeColors.muted,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),

                // Nút tròn Mascot nổi (Floating Action Icon)
                AnimatedScale(
                  scale: effectiveScale,
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOutCubic,
                  child: AnimatedOpacity(
                    opacity: effectiveOpacity,
                    duration: const Duration(milliseconds: 250),
                    child: ScaleTransition(
                      scale: isBubbleVisible && !isDocked
                          ? _pulseAnimation
                          : const AlwaysStoppedAnimation(1.0),
                      child: Material(
                        color: Colors.transparent,
                        shape: const CircleBorder(),
                        elevation: isDocked ? 2 : 6,
                        shadowColor: context.planAccent.withValues(alpha: 0.4),
                        child: Tooltip(
                          message: 'Mở Pinova Bot',
                          child: Semantics(
                            label: 'Mở Pinova Bot',
                            button: true,
                            child: InkWell(
                              customBorder: const CircleBorder(),
                              onTap: () {
                                if (isDocked) {
                                  ref
                                      .read(assistantContextCoordinatorProvider)
                                      .setDocked(false);
                                }
                                _openSheet();
                              },
                              child: Container(
                                width: 56,
                                height: 56,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: const LinearGradient(
                                    colors: [
                                      Color(0xFF2A2C30),
                                      LuxeColors.shell,
                                    ],
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                  ),
                                  border: Border.all(
                                    color: isBubbleVisible
                                        ? context.planAccent
                                        : context.planAccent.withValues(
                                            alpha: 0.45,
                                          ),
                                    width: isBubbleVisible ? 2.0 : 1.3,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: context.planAccentSoft,
                                      blurRadius: 18,
                                    ),
                                  ],
                                ),
                                child: Center(
                                  child: BatteryBotMascot(
                                    size: BatteryBotSize.avatar,
                                    displayMode: BatteryBotDisplayMode.avatar,
                                    mood: mood,
                                    enableFloating: false,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
