import 'package:flutter/material.dart';

import '../../../core/theme/luxe_theme.dart';
import '../../../core/theme/plan_style.dart';
import '../../../core/widgets/luxe_kit.dart';

/// QA 173 (GĐ2, owner's choice 01/12/2026): after 👎, whether the question
/// and this answer go with the rating. Off unless the owner ticks it; closing
/// the sheet sends the rating without them. What is sent and kept is always
/// written here, for everyone (QA 165: never only in develop mode).
Future<bool> showBotDislikeSheet(BuildContext context) async =>
    await showLuxeSheet<bool>(
      context,
      builder: (_) => const BotDislikeSheet(),
    ) ==
    true;

class BotDislikeSheet extends StatefulWidget {
  const BotDislikeSheet({super.key});

  static const title = 'Câu trả lời chưa hữu ích';
  static const sends =
      'Pinova nhận đánh giá này kèm số liệu kỹ thuật của lượt trả lời '
      '(phiên bản Bot, công cụ đã dùng, thời gian trả lời), không kèm chữ.';
  static const shareLabel = 'Gửi kèm câu hỏi và câu trả lời này';
  static const keeps =
      'Giúp Pinova xem Bot sai ở đâu. Đánh giá lưu kèm tài khoản của bạn '
      '90 ngày rồi xóa.';

  @override
  State<BotDislikeSheet> createState() => _BotDislikeSheetState();
}

class _BotDislikeSheetState extends State<BotDislikeSheet> {
  bool _share = false;

  @override
  Widget build(BuildContext context) {
    final accent = context.planAccent;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        20,
        8,
        20,
        20 + MediaQuery.paddingOf(context).bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const LuxeSheetHeader(
            title: BotDislikeSheet.title,
            caption: BotDislikeSheet.sends,
          ),
          const SizedBox(height: 16),
          MergeSemantics(
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: const Key('bot_feedback_share'),
                borderRadius: BorderRadius.circular(16),
                onTap: () => setState(() => _share = !_share),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 56),
                  padding: const EdgeInsets.fromLTRB(4, 4, 14, 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    color: _share
                        ? accent.withValues(alpha: 0.08)
                        : LuxeColors.glass,
                    border: Border.all(
                      color: _share
                          ? accent.withValues(alpha: 0.45)
                          : LuxeColors.hairline,
                    ),
                  ),
                  child: Row(
                    children: [
                      Checkbox(
                        value: _share,
                        onChanged: (value) =>
                            setState(() => _share = value == true),
                        activeColor: accent,
                        checkColor: LuxeColors.shell,
                        side: const BorderSide(
                          color: LuxeColors.platinumMid,
                          width: 1.4,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(5),
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Expanded(
                        child: Text(
                          BotDislikeSheet.shareLabel,
                          style: TextStyle(
                            color: LuxeColors.text,
                            fontSize: 14,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          const Text(BotDislikeSheet.keeps, style: LuxeText.caption),
          const SizedBox(height: 18),
          FilledButton(
            key: const Key('bot_feedback_send'),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
            ),
            onPressed: () => Navigator.of(context).pop(_share),
            child: const Text('Gửi đánh giá', textAlign: TextAlign.center),
          ),
        ],
      ),
    );
  }
}
