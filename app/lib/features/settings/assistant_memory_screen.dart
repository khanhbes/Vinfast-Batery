import 'package:flutter/material.dart';

import '../../core/theme/luxe_theme.dart';
import '../../core/widgets/luxe_kit.dart';
import '../../core/widgets/luxe_settings.dart';
import '../ai/services/assistant_api.dart';
import '../../core/theme/plan_style.dart';

/// "BatteryBot đang nhớ gì" (Task 124): what the assistant remembers about
/// this account, a learning switch and delete controls. Synced per account.
class AssistantMemoryScreen extends StatefulWidget {
  const AssistantMemoryScreen({super.key, this.api});

  /// Test hook.
  final AssistantApi? api;

  @override
  State<AssistantMemoryScreen> createState() => _AssistantMemoryScreenState();
}

class _AssistantMemoryScreenState extends State<AssistantMemoryScreen> {
  late final AssistantApi _api = widget.api ?? AssistantApi();
  AssistantMemorySnapshot? _snapshot;
  String? _error;
  bool _busy = false;

  static const _categoryLabels = {
    'habit': 'Thói quen',
    'preference': 'Sở thích',
    'vehicle': 'Xe',
    'trip': 'Đi lại',
    'personal': 'Cá nhân',
    'other': 'Khác',
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    if (widget.api == null) _api.close();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final snapshot = await _api.memory();
      if (!mounted) return;
      setState(() => _snapshot = snapshot);
    } on Object {
      if (!mounted) return;
      setState(() => _error = 'Chưa tải được. Kiểm tra kết nối rồi thử lại.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await task();
      await _load();
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Chưa lưu được thay đổi. Hãy thử lại.';
      });
    }
  }

  Future<void> _clearAll() async {
    final ok = await showLuxeConfirm(
      context,
      title: 'Xóa mọi điều Pinova Bot nhớ?',
      message:
          'Pinova Bot sẽ quên mọi điều bạn đã kể. Lịch sử sạc và dữ liệu xe không bị ảnh hưởng.',
      confirmLabel: 'Xóa hết',
    );
    if (ok == true) await _run(_api.forgetAll);
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return LuxeScaffold(
      scrollTitle: 'Bộ nhớ Pinova Bot',
      body: RefreshIndicator(
        color: context.planAccent,
        backgroundColor: LuxeColors.raised,
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 40),
          children: [
            const LuxePageHeaderText(
              eyebrow: 'TRỢ LÝ AI',
              title: 'Pinova Bot đang nhớ gì',
              caption:
                  'Những điều bạn kể giúp Pinova Bot trả lời sát với bạn hơn. Bạn xem, xóa hoặc tắt bất cứ lúc nào.',
            ),
            const SizedBox(height: 12),
            const LuxeNotice(
              key: ValueKey('assistant-privacy-note'),
              message:
                  'Câu hỏi và thông tin xe cần thiết được xử lý bởi Google Gemini qua máy chủ Pinova. Không gửi mật khẩu hay mã truy cập; toàn bộ cuộc trò chuyện không được lưu trên máy chủ.',
              icon: Icons.shield_rounded,
            ),
            const SizedBox(height: 18),
            if (_error != null) ...[
              LuxeNotice(
                message: _error!,
                icon: Icons.wifi_off_rounded,
                color: LuxeColors.danger,
              ),
              const SizedBox(height: 14),
            ],
            LuxeSettingsGroup(
              children: [
                LuxeSettingsRow(
                  icon: Icons.auto_awesome_rounded,
                  title: 'Học từ điều bạn kể',
                  subtitle: snapshot == null
                      ? 'Đang tải…'
                      : snapshot.learningEnabled
                      ? 'Đang bật · ghi nhớ điều hữu ích bạn kể'
                      : 'Đang tắt · Pinova Bot không ghi nhớ thêm',
                  trailing: LuxeSwitch(
                    value: snapshot?.learningEnabled ?? true,
                    semanticLabel: 'Học từ điều bạn kể',
                    onChanged: snapshot == null || _busy
                        ? null
                        : (value) => _run(() => _api.setLearning(value)),
                  ),
                ),
                if (snapshot != null)
                  LuxeSettingsRow(
                    icon: Icons.forum_rounded,
                    // QA 170 R-37: counted the way Cài đặt Pinova Bot does
                    // ("còn x/y"); it said "0/100" here for none used.
                    title:
                        'Hôm nay còn ${(snapshot.dailyLimit - snapshot.usedToday).clamp(0, snapshot.dailyLimit)}/${snapshot.dailyLimit} tin',
                    subtitle: 'Hết lượt thì Bot trả lời ở chế độ cơ bản',
                  ),
              ],
            ),
            const SizedBox(height: 22),
            const LuxeSectionLabel('Điều Pinova Bot nhớ'),
            if (snapshot == null && _busy)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (snapshot != null && snapshot.facts.isEmpty)
              LuxeGlass(
                child: Text(
                  'Chưa có gì. Hãy kể với Pinova Bot, ví dụ "Mình đi làm 12 km mỗi ngày" hoặc "Mình hay sạc buổi tối".',
                  style: LuxeText.body,
                ),
              )
            else if (snapshot != null)
              LuxeSettingsGroup(
                children: [
                  for (final fact in snapshot.facts.reversed)
                    LuxeSettingsRow(
                      key: ValueKey('memory-fact-${fact.id}'),
                      icon: Icons.bookmark_outline_rounded,
                      title: fact.text,
                      subtitle: _categoryLabels[fact.category] ?? 'Khác',
                      trailing: IconButton(
                        tooltip: 'Quên điều này',
                        icon: const Icon(
                          Icons.close_rounded,
                          color: LuxeColors.muted,
                        ),
                        onPressed: _busy
                            ? null
                            : () => _run(() => _api.forget(fact.id)),
                      ),
                    ),
                ],
              ),
            const SizedBox(height: 24),
            if (snapshot != null && snapshot.facts.isNotEmpty)
              LuxeDangerButton(
                label: 'Xóa mọi điều đã nhớ',
                icon: Icons.delete_outline_rounded,
                onPressed: _busy ? null : _clearAll,
              ),
          ],
        ),
      ),
    );
  }
}
