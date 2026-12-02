import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart' show AssetBundle, rootBundle;

import '../../tips/tip.dart';

/// One entry of Pinova Bot's app guide (`web/assistant/knowledge.py`,
/// `BUILTIN`).
class KnowledgeEntry {
  const KnowledgeEntry({
    required this.id,
    required this.title,
    required this.keywords,
    required this.body,
  });

  factory KnowledgeEntry.fromJson(Map<String, dynamic> raw) => KnowledgeEntry(
    id: raw['id']?.toString() ?? '',
    title: raw['title']?.toString() ?? '',
    keywords: [
      for (final keyword in (raw['keywords'] as List<dynamic>? ?? const []))
        keyword.toString(),
    ],
    body: raw['body']?.toString() ?? '',
  );

  final String id;
  final String title;
  final List<String> keywords;
  final String body;
}

/// Pinova Bot's guide on the phone, for the basic mode (QA 172 GĐ4: no
/// network or no messages left). The asset is exported from the server's
/// built-in entries (`web/scripts/export_bot_knowledge.py`; a server test
/// keeps the two equal) and searched like `KnowledgeBase.search` and
/// `TipStore.search`: the same folding, scores and thresholds. Shared
/// vectors: `web/tests/fixtures/assistant_knowledge_vectors.json`.
class OfflineKnowledge {
  OfflineKnowledge(this.entries);

  static const asset = 'assets/assistant/knowledge_vi.json';

  /// `knowledge.MIN_SCORE`, `knowledge.MIN_SHARE`: a word shared by chance
  /// is not a match; only entries close to the best one count.
  static const minScore = 1.5;
  static const minShare = 0.2;

  /// `tips.TIP_WORDS`: a question that asks for tips (folded).
  static const tipWords = [
    'meo',
    'tiet kiem',
    'ben pin',
    'di xa',
    'keo dai',
    'giu pin',
    'lam sao de',
    'kinh nghiem',
  ];

  final List<KnowledgeEntry> entries;

  static Future<OfflineKnowledge>? _loading;

  /// The guide, read once; an empty guide when the asset cannot be read.
  static Future<OfflineKnowledge> load({AssetBundle? bundle}) {
    if (bundle != null) return _read(bundle);
    return _loading ??= _read(rootBundle);
  }

  static Future<OfflineKnowledge> _read(AssetBundle bundle) async {
    try {
      return OfflineKnowledge.fromJson(await bundle.loadString(asset));
    } on Object {
      return OfflineKnowledge(const []);
    }
  }

  factory OfflineKnowledge.fromJson(String text) {
    final raw = jsonDecode(text) as Map<String, dynamic>;
    return OfflineKnowledge([
      for (final item in (raw['entries'] as List<dynamic>? ?? const []))
        KnowledgeEntry.fromJson(item as Map<String, dynamic>),
    ]);
  }

  static const _letters = {
    'a': 'àáạảãâầấậẩẫăằắặẳẵäåā',
    'e': 'èéẹẻẽêềếệểễëē',
    'i': 'ìíịỉĩïîī',
    'o': 'òóọỏõôồốộổỗơờớợởỡöō',
    'u': 'ùúụủũưừứựửữüûū',
    'y': 'ỳýỵỷỹÿ',
    'c': 'ç',
    'n': 'ñ',
  };

  /// `knowledge.fold`: lower case, no accents, "đ" as "d", only letters,
  /// digits and "%" separated by one space.
  static String fold(String text) {
    var value = text.toLowerCase().replaceAll('đ', 'd');
    for (final entry in _letters.entries) {
      value = value.replaceAll(RegExp('[${entry.value}]'), entry.key);
    }
    return value
        .replaceAll(RegExp(r'[̀-ͯ]'), '')
        .replaceAll(RegExp(r'[^a-z0-9%]+'), ' ')
        .trim();
  }

  /// `knowledge._tokens`: the folded words longer than one letter.
  static Set<String> tokens(String text) => {
    for (final token in fold(text).split(' '))
      if (token.length > 1) token,
  };

  /// `KnowledgeBase.search`: a keyword scores 3 plus its words, a shared
  /// title word 0.6, a body word 0.15; ties keep the guide's order.
  List<KnowledgeEntry> search(String query, {int limit = 4}) {
    final words = tokens(query);
    final folded = ' ${fold(query)} ';
    final scored = <(double, int, KnowledgeEntry)>[];
    for (var index = 0; index < entries.length; index++) {
      final entry = entries[index];
      var score = 0.0;
      for (final keyword in entry.keywords) {
        final key = fold(keyword);
        if (key.isNotEmpty && folded.contains(' $key ')) {
          score += 3 + key.split(' ').length;
        }
      }
      score += 0.6 * words.intersection(tokens(entry.title)).length;
      score += 0.15 * words.intersection(tokens(entry.body)).length;
      if (score > 0) scored.add((score, index, entry));
    }
    if (scored.isEmpty) return const [];
    scored.sort((a, b) {
      final byScore = b.$1.compareTo(a.$1);
      return byScore != 0 ? byScore : a.$2.compareTo(b.$2);
    });
    final floor = math.max(minScore, minShare * scored.first.$1);
    return [
      for (final (score, _, entry) in scored.take(limit))
        if (score >= floor) entry,
    ];
  }

  /// `TipStore.search`: tips for a question that asks for them, only the
  /// ones that fit the vehicle's battery when it is known.
  static List<Tip> searchTips(
    String query,
    List<Tip> tips, {
    String? chemistry,
    int limit = 2,
  }) {
    final folded = ' ${fold(query)} ';
    if (!tipWords.any(folded.contains)) return const [];
    final words = tokens(query);
    final known = chemistry != null && chemistry.isNotEmpty;
    final lead = known && fold(chemistry).contains('lead');
    final scored = <(double, int, Tip)>[];
    for (var index = 0; index < tips.length; index++) {
      final tip = tips[index];
      if (known &&
          tip.appliesTo != 'all' &&
          (tip.appliesTo == 'leadAcid') != lead) {
        continue;
      }
      var score = 0.0;
      for (final tag in tip.tags) {
        final key = fold(tag);
        if (key.isNotEmpty && folded.contains(' $key ')) score += 3;
      }
      score += 0.8 * words.intersection(tokens(tip.title)).length;
      score += 0.2 * words.intersection(tokens(tip.body)).length;
      if (score > 0) scored.add((score, index, tip));
    }
    scored.sort((a, b) {
      final byScore = b.$1.compareTo(a.$1);
      return byScore != 0 ? byScore : a.$2.compareTo(b.$2);
    });
    return [for (final (_, _, tip) in scored.take(limit)) tip];
  }
}
