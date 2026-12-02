"""QA 173 (GĐ2, owner's choice 01/12/2026): 👍/👎 on a Pinova Bot answer.

Always the rating and the turn's technical numbers (message id, turn id,
versions, tools, actions, step times), never words. The question and the
answer come along only when the owner ticked "Gửi kèm câu hỏi và câu trả lời"
on a 👎; a secret value or an email in them drops both.

Kept at ``users/{uid}/assistantFeedback/{messageId}`` through the Admin SDK
only (no client rule reaches it; deleting the account deletes it with the
user's tree), with ``expiresAt`` 90 days on. An owner's expired ratings are
deleted when they send the next one; Firestore's TTL policy on
``assistantFeedback.expiresAt`` (set at deploy) deletes the rest."""
from __future__ import annotations

import re
import threading
import time
from collections import deque
from datetime import datetime, timedelta, timezone

from .secret_text import contains_secret

COLLECTION = "assistantFeedback"
FEEDBACK_DAYS = 90
MAX_BODY_BYTES = 24 * 1024
MAX_QUESTION = 1000  # = engine.MAX_MESSAGE
MAX_ANSWER = 4000  # = the reply cap in AssistantEngine.chat
CLEANUP_BATCH = 20
# Per account and API replica: 30 in 10 minutes, 200 a day.
RATE_SHORT = (30, 600)
RATE_DAY = (200, 86_400)

_RATINGS = {"up": "up", "like": "up", "positive": "up",
            "down": "down", "dislike": "down", "negative": "down"}
_MESSAGE_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}")
_TURN_ID = re.compile(r"[A-Za-z0-9_-]{1,40}")
_VERSION = re.compile(r"[0-9]{1,3}(?:\.[0-9]{1,3}){1,3}")
_PROMPT_VERSION = re.compile(r"[A-Za-z0-9_.:-]{1,64}")
_SOURCE = re.compile(r"[a-z][a-z0-9_]{0,31}")
_NAME = re.compile(r"[a-z][a-z0-9_]{0,47}")
_KEY = re.compile(r"[A-Za-z][A-Za-z0-9]{0,23}")
_EMAIL = re.compile(r"[^\s@]+@[^\s@]+\.[^\s@]+")


class FeedbackError(ValueError):
    def __init__(self, code: str, message: str):
        super().__init__(code)
        self.code = code
        self.message = message


def _match(pattern, value) -> str | None:
    return value if isinstance(value, str) and pattern.fullmatch(value) else None


def _names(values, limit: int) -> list[str]:
    out: list[str] = []
    for value in values if isinstance(values, list) else []:
        if _match(_NAME, value) and value not in out:
            out.append(value)
        if len(out) >= limit:
            break
    return out


def _timings(values) -> dict[str, int]:
    out: dict[str, int] = {}
    for key, value in (values.items() if isinstance(values, dict) else []):
        if len(out) >= 12:
            break
        if not _match(_KEY, key) or isinstance(value, bool) or not isinstance(value, (int, float)):
            continue
        if 0 <= value <= 600_000:
            out[key] = int(value)
    return out


def _text(value, limit: int) -> str:
    return value.strip()[:limit] if isinstance(value, str) else ""


def _private(text: str) -> bool:
    return contains_secret(text) or bool(_EMAIL.search(text))


def clean_feedback(body: dict, now: datetime | None = None) -> dict:
    """The document to keep for ``body``, or ``FeedbackError``."""
    now = now or datetime.now(timezone.utc)
    rating = _RATINGS.get(str(body.get("rating") or "").strip().lower())
    if rating is None:
        raise FeedbackError("INVALID_RATING", "Đánh giá không hợp lệ.")
    message_id = _match(_MESSAGE_ID, body.get("messageId"))
    if message_id is None:
        raise FeedbackError("INVALID_MESSAGE", "Thiếu tin nhắn được đánh giá.")
    doc: dict = {"rating": rating, "messageId": message_id, "createdAt": now,
                 "expiresAt": now + timedelta(days=FEEDBACK_DAYS), "shared": False}
    for key, pattern in (("turnId", _TURN_ID), ("botVersion", _VERSION),
                         ("appBotVersion", _VERSION), ("promptVersion", _PROMPT_VERSION),
                         ("source", _SOURCE)):
        value = _match(pattern, body.get(key))
        if value is not None:
            doc[key] = value
    tools = _names(body.get("tools"), 12)
    actions = _names(body.get("actions"), 4)
    timings = _timings(body.get("timingsMs"))
    if tools:
        doc["tools"] = tools
    if actions:
        doc["actions"] = actions
    if timings:
        doc["timingsMs"] = timings
    # The words only on a 👎 the owner chose to send them with.
    if rating == "down" and body.get("share") is True:
        question = _text(body.get("question"), MAX_QUESTION)
        answer = _text(body.get("answer"), MAX_ANSWER)
        if question or answer:
            if _private(question) or _private(answer):
                doc["textDropped"] = "private"
            else:
                doc["shared"] = True
                if question:
                    doc["question"] = question
                if answer:
                    doc["answer"] = answer
    return doc


class FeedbackLimiter:
    """How often one account may send, in this API replica: 30 in 10
    minutes and 200 a day. A refused rating does not count."""

    def __init__(self, clock=time.monotonic, short=RATE_SHORT, daily=RATE_DAY):
        self._clock = clock
        self.short, self.daily = short, daily
        self._sent: dict[str, deque] = {}
        self._lock = threading.Lock()

    def allow(self, uid: str) -> bool:
        now = self._clock()
        with self._lock:
            sent = self._sent.setdefault(uid, deque())
            while sent and sent[0] <= now - self.daily[1]:
                sent.popleft()
            recent = sum(1 for at in sent if at > now - self.short[1])
            if len(sent) >= self.daily[0] or recent >= self.short[0]:
                return False
            sent.append(now)
            if len(self._sent) > 10_000:  # forget accounts quiet for a day
                for key in [k for k, v in self._sent.items() if not v or v[-1] <= now - self.daily[1]]:
                    del self._sent[key]
            return True


class FeedbackStore:
    """``users/{uid}/assistantFeedback``; in memory without Firestore."""

    def __init__(self, db=None):
        self.db = db
        self._local: dict[str, dict[str, dict]] = {}
        self._lock = threading.Lock()

    def save(self, uid: str, doc: dict) -> None:
        now = doc["createdAt"]
        if self.db is None:
            with self._lock:
                items = self._local.setdefault(uid, {})
                for key in [k for k, v in items.items() if v["expiresAt"] <= now]:
                    del items[key]
                items[doc["messageId"]] = dict(doc)
            return
        collection = self.db.collection("users").document(uid).collection(COLLECTION)
        try:
            # Past its 90 days: gone before the new one is kept.
            expired = (collection.where("expiresAt", "<=", now).order_by("expiresAt")
                       .limit(CLEANUP_BATCH).stream())
            for snapshot in expired:
                snapshot.reference.delete()
        except Exception:
            pass  # the clean-up never stops a rating; the TTL policy catches up
        # One document per answer: a new rating replaces the old one (and
        # its words, when the new one has none).
        collection.document(doc["messageId"]).set(doc)

    def items(self, uid: str) -> dict[str, dict]:
        """In-memory documents (tests and local runs)."""
        with self._lock:
            return {key: dict(value) for key, value in self._local.get(uid, {}).items()}
