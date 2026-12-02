"""QA 173 (GĐ2): one JSON line per Pinova Bot chat turn, ``[assistant] {...}``,
next to the request's ``[access]`` line (``server.py``) and joined to it by
``rid``; ``turnId`` is the id the app sends back with 👍/👎.

The line holds the bot and prompt versions, the plan, the model rounds, the
tools the model called, the actions returned, the ToolGate decisions, the
error code, the step times and Gemini's token counts. Never words: the
owner's message, Pinova Bot's answer, tool arguments and gate reasons stay
out. Every value kept is a number, a boolean or a short code (letters,
digits, ``_.:-``, no space), checked here whatever the caller passes."""
from __future__ import annotations

import json
import math
import re
import time
import uuid

_CODE = re.compile(r"[A-Za-z0-9_.:-]{1,64}")
_NAME = re.compile(r"[a-z][a-z0-9_]{0,47}")
_KEY = re.compile(r"[A-Za-z][A-Za-z0-9]{0,23}")

# The line's fields, in this order; anything else is dropped.
FIELDS = ("rid", "turnId", "bot", "prompt", "tier", "mode", "outcome", "code", "cause",
          "stream", "image", "driving", "rounds", "tools", "actions", "gate",
          "historyTurns", "cardResults", "promptChars", "memoryChanged", "timingsMs", "tokens", "ms")
_FLAGS = {"stream", "image", "driving", "memoryChanged"}
_COUNTS = {"rounds", "historyTurns", "cardResults", "promptChars", "ms"}
_NAMES = {"tools", "actions"}
_MAPS = {"timingsMs", "tokens"}


def new_turn_id() -> str:
    return uuid.uuid4().hex[:16]


def code(value) -> str | None:
    """``value`` when it is a short code, else None."""
    text = "" if value is None or isinstance(value, bool) else str(value)
    return text if _CODE.fullmatch(text) else None


def names(values, known=None, limit: int = 12) -> list[str]:
    """Tool or action names; one that is not a name (or not in ``known``)
    is written "other"."""
    out = []
    for value in list(values or [])[:limit]:
        name = value if isinstance(value, str) else ""
        ok = bool(_NAME.fullmatch(name)) and (known is None or name in known)
        out.append(name if ok else "other")
    return out


def counts(mapping, limit: int = 16) -> dict[str, int]:
    """Whole, non-negative numbers under short keys (step times, tokens)."""
    out: dict[str, int] = {}
    if not isinstance(mapping, dict):
        return out
    for key, value in list(mapping.items())[:limit]:
        if not isinstance(key, str) or not _KEY.fullmatch(key):
            continue
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            continue
        if not math.isfinite(value) or value < 0:
            continue
        out[key] = int(value)
    return out


def _count(value) -> int | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return int(value) if math.isfinite(value) and value >= 0 else None


def _clean(key: str, value):
    if value is None:
        return None
    if key in _FLAGS:
        return bool(value)
    if key in _COUNTS:
        return _count(value)
    if key in _NAMES:
        return names(value)
    if key in _MAPS:
        return counts(value) or None
    if key == "gate":
        return [item for item in (code(v) for v in list(value or [])[:12]) if item]
    return code(value)


def line(fields: dict) -> str:
    entry = {}
    for key in FIELDS:
        value = _clean(key, fields.get(key))
        if value is not None:
            entry[key] = value
    return "[assistant] " + json.dumps(entry, ensure_ascii=True, separators=(",", ":"))


class TurnLog(dict):
    """The fields of one turn: the route and ``AssistantEngine.chat`` fill
    it, the route writes it once (a second ``write`` does nothing)."""

    def __init__(self, **fields):
        super().__init__(fields)
        self._started = time.perf_counter()
        self._written = False

    def write(self, **fields) -> None:
        if self._written:
            return
        self._written = True
        self.update(fields)
        self.setdefault("ms", int((time.perf_counter() - self._started) * 1000))
        try:
            print(line(self), flush=True)
        except Exception:
            pass
