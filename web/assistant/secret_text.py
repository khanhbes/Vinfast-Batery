"""Secrets in chat text (QA 172).

A message is refused only when it carries a secret value, not when it talks
about one: "Quên mật khẩu đăng nhập thì làm sao?" is a help question and
reaches Pinova Bot; "mật khẩu là Hoa@2024" is a secret and never does.

The app checks the same rules on the phone (``SecretText`` in
``app/lib/core/utils/secret_text.dart``). Both suites read
``web/tests/fixtures/secret_text_vectors.json``; change both together.

Every rule runs on the text with the Vietnamese accents removed and the case
kept, and uses ASCII classes only, so Python and Dart match the same way.
"""
from __future__ import annotations

import re
import unicodedata

# A word that names a secret. Bounded by non-alphanumerics, so "passenger"
# or "tokenize" are not keywords.
_KEY = (
    r"(?<![A-Za-z0-9])(mat\s*khau|password|passwd|pass\s*wifi|otp|"
    r"ma\s*(?:pin|otp|xac\s*(?:thuc|nhan|minh))|cloud[\s_-]*key|auth[\s_-]*key|"
    r"api[\s_-]*key|secret[\s_-]*key|token|khoa\s*(?:bi\s*mat|truy\s*cap|api))(?![A-Za-z0-9])"
)
# A password or code word; the rest name a key or a token.
_PASSWORD_WORD = re.compile(r"(?:mat|pass|otp|ma\s)", re.IGNORECASE)
# "<keyword> [up to 5 words] là|:|= <value>"
_ASSIGNED = re.compile(
    _KEY + r"(?:\s+[^\s:=.?!,;]+){0,5}?(\s*[:=]\s*|\s+la\s+)[\"'“”]?([^\s\"'“”,;!?]+)",
    re.IGNORECASE,
)
# "<keyword> <up to 4 words>" — one of the words may be the value itself.
_NEAR = re.compile(_KEY + r"((?:\s+[^\s.?!,;]+){1,4})", re.IGNORECASE)
_BEARER = re.compile(r"bearer\s+[A-Za-z0-9._~+/=-]{16,}", re.IGNORECASE)
_LONG_TOKEN = re.compile(r"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_-])")
# What follows "là" in a question, not a value.
_QUESTION_WORDS = frozenset({"gi", "sao", "bao", "dau", "nao", "the", "may", "ai", "chi", "vay", "nhieu"})
# A measurement or a year next to a keyword is not a secret ("2500W", "2025").
_UNIT = re.compile(r"[0-9]+(?:[.,][0-9]+)?(?:w|kw|wh|kwh|a|ah|v|km|kg|k|d|h|p|%)", re.IGNORECASE)
_YEAR = re.compile(r"(?:19|20)[0-9]{2}")
_EDGE = ".,;:!?\"'“”()[]"


def fold_keep_case(text: str) -> str:
    """Vietnamese letters to their ASCII base, case kept ("Đổi" -> "Doi")."""
    out = []
    for char in unicodedata.normalize("NFD", str(text or "")):
        if unicodedata.category(char) == "Mn":
            continue
        out.append({"đ": "d", "Đ": "D"}.get(char, char))
    return "".join(out)


def _looks_secret(value: str, sign: str, keyword: str) -> bool:
    value = value.strip(_EDGE)
    if len(value) < 3 or value.lower() in _QUESTION_WORDS:
        return False
    if re.search(r"[0-9]", value) or re.search(r"[^A-Za-z0-9]", value):
        return True
    if re.search(r"[A-Z]", value[1:]):
        return True  # "hoaMai"
    # A plain word after "mật khẩu là" is usually Vietnamese ("là mình tự
    # đặt"); after ":" or "=", or after a key or token, a shorter one
    # already reads as a value.
    loose = sign.strip() in (":", "=") or not _PASSWORD_WORD.match(keyword)
    return len(value) >= (6 if loose else 8)


def _value_like(word: str) -> bool:
    word = word.strip(_EDGE)
    if _UNIT.fullmatch(word) or _YEAR.fullmatch(word):
        return False
    if re.search(r"[0-9]{4,}", word):
        return True
    return len(word) >= 6 and bool(re.search(r"[A-Za-z]", word)) and bool(re.search(r"[0-9]", word))


def contains_secret(text) -> bool:
    """True when ``text`` carries a password, code, key or token value."""
    folded = fold_keep_case(str(text or ""))
    if not folded.strip():
        return False
    if _BEARER.search(folded) or _LONG_TOKEN.search(folded):
        return True
    for match in _ASSIGNED.finditer(folded):
        if _looks_secret(match.group(3), match.group(2), match.group(1)):
            return True
    for match in _NEAR.finditer(folded):
        if any(_value_like(word) for word in match.group(2).split()):
            return True
    return False
