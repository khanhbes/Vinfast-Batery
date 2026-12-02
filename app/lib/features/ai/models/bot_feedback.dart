import '../../../core/utils/secret_text.dart';
import '../bot_release.dart';

/// QA 173 (GĐ2): what one Pinova Bot answer says about itself, without
/// words: where it came from, the server turn's id and versions, the tools
/// the model called, the actions it returned and its step times. Sent back
/// with the 👍/👎 on that answer.
class BotTurnMeta {
  const BotTurnMeta({
    required this.source,
    this.turnId,
    this.botVersion,
    this.promptVersion,
    this.tools = const [],
    this.actions = const [],
    this.timingsMs = const {},
  });

  /// `gemini` (the AI on the server), `basic` (basic mode on the phone),
  /// `quick` (an instant how-to answer), `local` (written by the app, such
  /// as undo), or the server's own source for answers given without the
  /// model (SOS, the Community rules).
  final String source;
  final String? turnId;
  final String? botVersion;
  final String? promptVersion;
  final List<String> tools;
  final List<String> actions;
  final Map<String, int> timingsMs;

  /// From a server turn (`/api/assistant/chat`); [actions] are the names of
  /// the actions the app received.
  static BotTurnMeta fromServer(
    Map<String, dynamic> data,
    List<String> actions,
  ) {
    String? text(String key) {
      final value = data[key];
      return value is String && value.isNotEmpty ? value : null;
    }

    final timings = data['timingsMs'];
    return BotTurnMeta(
      source: text('source') ?? 'gemini',
      turnId: text('turnId'),
      botVersion: text('botVersion'),
      promptVersion: text('promptVersion'),
      tools: [
        for (final item in (data['tools'] as List? ?? const []))
          if (item is String && item.isNotEmpty) item,
      ].take(12).toList(),
      actions: actions.take(4).toList(),
      timingsMs: {
        if (timings is Map)
          for (final entry in timings.entries)
            if (entry.key is String && entry.value is num)
              entry.key as String: (entry.value as num).toInt(),
      },
    );
  }
}

/// QA 173 (GĐ2, owner's choice 01/12/2026): the body of
/// `POST /api/assistant/feedback`. Always the rating and the technical
/// numbers; the question and the answer only on a 👎 the owner chose to
/// send them with, and never when either holds a secret or an email.
abstract final class BotFeedback {
  static const maxQuestion = 1000;
  static const maxAnswer = 4000;

  static final _email = RegExp(r'[^\s@]+@[^\s@]+\.[^\s@]+');

  /// `up` or `down`; null for anything else.
  static String? rating(String value) => switch (value) {
    'like' || 'up' || 'positive' => 'up',
    'dislike' || 'down' || 'negative' => 'down',
    _ => null,
  };

  static bool _private(String text) =>
      SecretText.contains(text) || _email.hasMatch(text);

  static String _cut(String text, int limit) =>
      text.length <= limit ? text : text.substring(0, limit);

  /// Null for a rating the server does not take.
  static Map<String, dynamic>? payload({
    required String messageId,
    required String rating,
    BotTurnMeta? meta,
    String? question,
    String? answer,
  }) {
    final value = BotFeedback.rating(rating);
    if (value == null || messageId.isEmpty) return null;
    var asked = value == 'down' ? (question ?? '').trim() : '';
    var said = value == 'down' ? (answer ?? '').trim() : '';
    if (_private(asked) || _private(said)) asked = said = '';
    final share = asked.isNotEmpty || said.isNotEmpty;
    return {
      'messageId': messageId,
      'rating': value,
      'appBotVersion': PinovaBotRelease.current,
      if (meta != null) 'source': meta.source,
      if (meta?.turnId != null) 'turnId': meta!.turnId,
      if (meta?.botVersion != null) 'botVersion': meta!.botVersion,
      if (meta?.promptVersion != null) 'promptVersion': meta!.promptVersion,
      if (meta != null && meta.tools.isNotEmpty) 'tools': meta.tools,
      if (meta != null && meta.actions.isNotEmpty) 'actions': meta.actions,
      if (meta != null && meta.timingsMs.isNotEmpty)
        'timingsMs': meta.timingsMs,
      'share': share,
      if (asked.isNotEmpty) 'question': _cut(asked, maxQuestion),
      if (said.isNotEmpty) 'answer': _cut(said, maxAnswer),
    };
  }
}
