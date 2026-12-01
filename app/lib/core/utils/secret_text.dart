/// Secrets in chat text (QA 172), the same rules as the server
/// (`web/assistant/secret_text.py`). Both suites read
/// `web/tests/fixtures/secret_text_vectors.json`; change both together.
///
/// A message is refused only when it carries a secret value, not when it
/// talks about one: "Quên mật khẩu đăng nhập thì làm sao?" reaches Pinova
/// Bot, "mật khẩu là Hoa@2024" never does.
///
/// Every rule runs on the text with the Vietnamese accents removed and the
/// case kept, and uses ASCII classes only, so Dart and Python agree.
abstract final class SecretText {
  // A word that names a secret, bounded by non-alphanumerics.
  static const _key =
      r'(?<![A-Za-z0-9])(mat\s*khau|password|passwd|pass\s*wifi|otp|'
      r'ma\s*(?:pin|otp|xac\s*(?:thuc|nhan|minh))|cloud[\s_-]*key|auth[\s_-]*key|'
      r'api[\s_-]*key|secret[\s_-]*key|token|khoa\s*(?:bi\s*mat|truy\s*cap|api))(?![A-Za-z0-9])';

  // A password or code word; the rest name a key or a token.
  static final _passwordWord = RegExp(
    r'^(?:mat|pass|otp|ma\s)',
    caseSensitive: false,
  );

  // "<keyword> [up to 5 words] là|:|= <value>"
  static final _assigned = RegExp(
    _key +
        r'(?:\s+[^\s:=.?!,;]+){0,5}?(\s*[:=]\s*|\s+la\s+)[\x22\x27“”]?([^\s\x22\x27“”,;!?]+)',
    caseSensitive: false,
  );

  // "<keyword> <up to 4 words>": one of the words may be the value itself.
  static final _near = RegExp(
    _key + r'((?:\s+[^\s.?!,;]+){1,4})',
    caseSensitive: false,
  );
  static final _bearer = RegExp(
    r'bearer\s+[A-Za-z0-9._~+/=-]{16,}',
    caseSensitive: false,
  );
  static final _longToken = RegExp(
    r'(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_-])',
  );

  // What follows "là" in a question, not a value.
  static const _questionWords = {
    'gi', 'sao', 'bao', 'dau', 'nao', 'the', 'may', 'ai', 'chi', 'vay', //
    'nhieu',
  };

  // A measurement or a year next to a keyword is not a secret.
  static final _unit = RegExp(
    r'^[0-9]+(?:[.,][0-9]+)?(?:w|kw|wh|kwh|a|ah|v|km|kg|k|d|h|p|%)$',
    caseSensitive: false,
  );
  static final _year = RegExp(r'^(?:19|20)[0-9]{2}$');
  static const _edge = '.,;:!?"\'“”()[]';

  static const _letters = {
    'a': 'àáạảãâầấậẩẫăằắặẳẵ',
    'e': 'èéẹẻẽêềếệểễ',
    'i': 'ìíịỉĩ',
    'o': 'òóọỏõôồốộổỗơờớợởỡ',
    'u': 'ùúụủũưừứựửữ',
    'y': 'ỳýỵỷỹ',
    'd': 'đ',
  };
  static final Map<String, String> _base = {
    for (final entry in _letters.entries)
      for (final char in entry.value.split('')) char: entry.key,
  };

  /// Vietnamese letters to their ASCII base, case kept ("Đổi" -> "Doi").
  static String foldKeepCase(String text) {
    final out = StringBuffer();
    for (final rune in text.runes) {
      final char = String.fromCharCode(rune);
      final lower = char.toLowerCase();
      final base = _base[lower];
      if (base == null) {
        out.write(char);
      } else {
        out.write(char == lower ? base : base.toUpperCase());
      }
    }
    return out.toString().replaceAll(RegExp(r'[̀-ͯ]'), '');
  }

  static String _trimEdge(String value) {
    var start = 0;
    var end = value.length;
    while (start < end && _edge.contains(value[start])) {
      start++;
    }
    while (end > start && _edge.contains(value[end - 1])) {
      end--;
    }
    return value.substring(start, end);
  }

  static bool _looksSecret(String raw, String sign, String keyword) {
    final value = _trimEdge(raw);
    if (value.length < 3 || _questionWords.contains(value.toLowerCase())) {
      return false;
    }
    if (RegExp(r'[0-9]').hasMatch(value) ||
        RegExp(r'[^A-Za-z0-9]').hasMatch(value)) {
      return true;
    }
    if (RegExp(r'[A-Z]').hasMatch(value.substring(1))) return true;
    // A plain word after "mật khẩu là" is usually Vietnamese ("là mình tự
    // đặt"); after ":" or "=", or after a key or token, a shorter one
    // already reads as a value.
    final loose =
        sign.trim() == ':' ||
        sign.trim() == '=' ||
        !_passwordWord.hasMatch(keyword);
    return value.length >= (loose ? 6 : 8);
  }

  static bool _valueLike(String raw) {
    final word = _trimEdge(raw);
    if (_unit.hasMatch(word) || _year.hasMatch(word)) return false;
    if (RegExp(r'[0-9]{4,}').hasMatch(word)) return true;
    return word.length >= 6 &&
        RegExp(r'[A-Za-z]').hasMatch(word) &&
        RegExp(r'[0-9]').hasMatch(word);
  }

  /// True when [text] carries a password, code, key or token value.
  static bool contains(String text) {
    final folded = foldKeepCase(text);
    if (folded.trim().isEmpty) return false;
    if (_bearer.hasMatch(folded) || _longToken.hasMatch(folded)) return true;
    for (final match in _assigned.allMatches(folded)) {
      if (_looksSecret(match.group(3)!, match.group(2)!, match.group(1)!)) {
        return true;
      }
    }
    for (final match in _near.allMatches(folded)) {
      final words = match.group(2)!.trim().split(RegExp(r'\s+'));
      if (words.any(_valueLike)) return true;
    }
    return false;
  }
}
