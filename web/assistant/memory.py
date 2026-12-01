"""Per-account Pinova Bot memory: facts the owner told it and their settings.

Firestore ``users/{uid}/assistantMemory/{id}`` (one doc per fact) and
``users/{uid}/assistant/settings``. Learning is on by default; the user can
turn it off or delete facts from the app at any time. Transcripts are never
stored server-side.
"""
from __future__ import annotations

import re
import threading
import uuid
from datetime import datetime, timedelta, timezone
from typing import Any

MAX_FACTS = 60
CATEGORIES = {"habit", "preference", "vehicle", "trip", "personal", "profile", "location_safe", "other"}
CATEGORY_LABELS_VI = {
    "habit": "Thói quen sạc/lái",
    "preference": "Sở thích hội thoại",
    "vehicle": "Xe & Thiết bị",
    "trip": "Lộ trình thường đi",
    "personal": "Hồ sơ",
    "profile": "Hồ sơ",
    "location_safe": "Địa điểm quen thuộc",
    "other": "Khác",
}
_SECRET = re.compile(
    r"(mat khau|mật khẩu|password|otp|cvv|cccd|cmnd|auth[_ -]?key|api[_ -]?key|bearer\s|\b\d{9,}\b|[^\s@]+@[^\s@]+\.|bệnh\s*án|tiểu\s*đường|huyết\s*áp|tôn\s*giáo|chính\s*trị)",
    re.IGNORECASE,
)
# What a saved fact keeps in Firestore (QA 172).
STORED_FIELDS = ("text", "category", "createdAt", "confidence", "status", "source", "scope",
                 "sensitivity", "expiresAt")


def is_expired(value, now: datetime | None = None) -> bool:
    """A fact's ``expiresAt`` (ISO text or a datetime) has passed."""
    if not value:
        return False
    try:
        when = value if isinstance(value, datetime) else datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return False
    if when.tzinfo is None:
        when = when.replace(tzinfo=timezone.utc)
    return when <= (now or datetime.now(timezone.utc))


def fact_shape(text: str) -> str:
    """A fact without its numbers, accents and case: "Đi làm 12 km" and
    "đi làm 15,5 km" have the same shape (a number in parts is one)."""
    from .knowledge import fold

    return re.sub(r"#(?: #)*", "#", re.sub(r"\d+", "#", fold(text)))


def mask_pii_text(text: str) -> str:
    """Mask emails, phone numbers, device IDs,plates, and district names for default Admin view."""
    out = str(text or "")
    out = re.sub(r"([a-zA-Z0-9])[a-zA-Z0-9._%+-]*@([a-zA-Z0-9.-]+\.[a-zA-Z]{2,})", r"\1***@\2", out)
    out = re.sub(r"\b(\d{2}[A-Z]\d?[-.\s]?)\d{3}([.\s]?\d{2})\b", r"\1***\2", out)
    out = re.sub(r"\b([0-9a-fA-F]{4})[0-9a-fA-F]{4,8}([0-9a-fA-F]{4})\b", r"\1***\2", out)
    out = re.sub(r"(Quận\s+|Phường\s+|Đường\s+)([A-ZÀ-Ỹa-zà-ỹ0-9\s]{2,15})", r"\1***", out)
    return out


# QA 163: what the owner may set for Pinova Bot.
PERSONAS = ("companion", "concise", "expert", "concierge")
LENGTHS = ("short", "medium", "long")
CALL_ME_MAX = 30
ABOUT_ME_MAX = 500


class SettingsError(ValueError):
    pass


def settings_view(data: dict) -> dict:
    """The stored settings with their defaults."""
    persona = data.get("persona") if data.get("persona") in PERSONAS else "companion"
    length = data.get("length") if data.get("length") in LENGTHS else "medium"
    return {
        "learningEnabled": data.get("learningEnabled") is not False,
        # Only a style the owner picked replaces the prompt version's.
        "personaChosen": data.get("persona") in PERSONAS,
        "persona": persona,
        "length": length,
        "callMe": str(data.get("callMe") or "")[:CALL_ME_MAX],
        "aboutMe": str(data.get("aboutMe") or "")[:ABOUT_ME_MAX],
        "followUps": data.get("followUps") is not False,
    }


def clean_settings(patch: dict, *, allow_concierge: bool) -> dict:
    """The writable part of ``patch``; raises SettingsError on a bad value."""
    out: dict = {}
    for key in ("learningEnabled", "followUps"):
        if key in patch:
            if not isinstance(patch[key], bool):
                raise SettingsError(key)
            out[key] = patch[key]
    if "persona" in patch:
        if patch["persona"] not in PERSONAS:
            raise SettingsError("persona")
        if patch["persona"] == "concierge" and not allow_concierge:
            raise SettingsError("personaPlan")
        out["persona"] = patch["persona"]
    if "length" in patch:
        if patch["length"] not in LENGTHS:
            raise SettingsError("length")
        out["length"] = patch["length"]
    for key, limit in (("callMe", CALL_ME_MAX), ("aboutMe", ABOUT_ME_MAX)):
        if key in patch:
            value = patch[key]
            if not isinstance(value, str) or len(value.strip()) > limit:
                raise SettingsError(key)
            out[key] = " ".join(value.split()) if key == "callMe" else value.strip()
    if not out:
        raise SettingsError("empty")
    return out


class AssistantMemory:
    def __init__(self, db=None):
        self.db = db
        self._local_facts: dict[str, dict[str, dict[str, Any]]] = {}
        self._local_settings: dict[str, dict[str, Any]] = {}
        self._lock = threading.Lock()

    # -- settings ---------------------------------------------------------
    def settings(self, uid: str) -> dict:
        data = {}
        if self.db is not None:
            snapshot = self.db.collection("users").document(uid).collection("assistant").document("settings").get()
            data = snapshot.to_dict() or {} if snapshot.exists else {}
        else:
            with self._lock:
                data = dict(self._local_settings.get(uid, {}))
        return settings_view(data)

    def set_settings(self, uid: str, patch: dict, *, allow_concierge: bool) -> dict:
        """QA 163: the owner's Pinova Bot settings (style, length, how to be
        called, what the bot should know, follow-up questions). Unknown or
        out-of-range values are refused before anything is written."""
        payload = clean_settings(patch, allow_concierge=allow_concierge)
        payload["updatedAt"] = datetime.now(timezone.utc)
        if self.db is not None:
            (self.db.collection("users").document(uid).collection("assistant")
             .document("settings").set(payload, merge=True))
        else:
            with self._lock:
                self._local_settings.setdefault(uid, {}).update(payload)
        return self.settings(uid)

    def set_learning(self, uid: str, enabled: bool) -> dict:
        payload = {"learningEnabled": bool(enabled), "updatedAt": datetime.now(timezone.utc)}
        if self.db is not None:
            (self.db.collection("users").document(uid).collection("assistant")
             .document("settings").set(payload, merge=True))
        else:
            with self._lock:
                self._local_settings.setdefault(uid, {}).update(payload)
        return self.settings(uid)

    # -- facts ------------------------------------------------------------
    def _collection(self, uid: str):
        return self.db.collection("users").document(uid).collection("assistantMemory")

    def _stored(self, uid: str, *, limit: int = MAX_FACTS * 2) -> list[dict]:
        """Every saved fact, oldest first: active, waiting for confirmation or
        past its date. QA 172: the newest ones (it read any 60 by id)."""
        if self.db is not None:
            items = []
            query = self._collection(uid).order_by("createdAt", direction="DESCENDING").limit(limit)
            for snapshot in query.stream():
                data = snapshot.to_dict() or {}
                items.append({
                    "id": snapshot.id,
                    "text": data.get("text", ""),
                    "category": data.get("category", "other"),
                    "createdAt": data.get("createdAt"),
                    "confidence": float(data.get("confidence", 1.0)),
                    "status": data.get("status", "active"),
                    "source": data.get("source", "user_explicit"),
                    "scope": data.get("scope", "user"),
                    "sensitivity": data.get("sensitivity", "normal"),
                    "expiresAt": data.get("expiresAt"),
                })
        else:
            with self._lock:
                items = [dict(item) for item in self._local_facts.get(uid, {}).values()]
        items.sort(key=lambda item: str(item.get("createdAt") or ""))
        return items

    def facts(self, uid: str) -> list[dict]:
        """The active facts that are not past their date, oldest first: what
        the owner sees in "Pinova Bot đang nhớ gì" and the prompt may use."""
        now = datetime.now(timezone.utc)
        return [item for item in self._stored(uid)
                if item.get("status", "active") == "active" and not is_expired(item.get("expiresAt"), now)]

    @staticmethod
    def clean(text: str) -> str | None:
        text = re.sub(r"\s+", " ", str(text or "")).strip()[:200]
        if len(text) < 3 or _SECRET.search(text):
            return None  # never store credentials, ids, emails, health/political PII or long numbers
        return text

    def remember(
        self,
        uid: str,
        text: str,
        category: str = "other",
        *,
        confidence: float = 0.95,
        source: str = "user_explicit",
        scope: str = "user",
        sensitivity: str = "normal",
    ) -> dict | None:
        if not self.settings(uid)["learningEnabled"]:
            return None
        text = self.clean(text)
        if text is None:
            return None
        category = category if category in CATEGORIES else "other"
        status = "active" if float(confidence) >= 0.85 else "pending_confirmation"
        now_utc = datetime.now(timezone.utc)
        kept = []
        for item in self._stored(uid):
            if is_expired(item.get("expiresAt"), now_utc):
                self.forget(uid, item["id"])  # past its date: gone, not counted (QA 172)
                continue
            if item["text"].lower() == text.lower() and (item.get("status") == status or status != "active"):
                return item
            if item.get("category") == category and fact_shape(item["text"]) == fact_shape(text):
                # QA 172: the same fact with a new number ("đi làm 12 km" then
                # "15 km"): the new one replaces it instead of both staying.
                self.forget(uid, item["id"])
                continue
            kept.append(item)
        while len(kept) >= MAX_FACTS:
            self.forget(uid, kept.pop(0)["id"])  # oldest goes first

        ttl_days = 180 if category in ("habit", "preference", "vehicle") else (None if category in ("personal", "profile") else 30)
        expires_at = (now_utc + timedelta(days=ttl_days)).isoformat() if ttl_days else None
        fact = {
            "id": uuid.uuid4().hex[:16],
            "text": text,
            "maskedText": mask_pii_text(text),
            "category": category,
            "categoryLabelVi": CATEGORY_LABELS_VI.get(category, "Khác"),
            "confidence": round(float(confidence), 2),
            "sensitivity": sensitivity,
            "status": status,
            "source": source,
            "scope": scope,
            "createdAt": now_utc,
            "expiresAt": expires_at,
        }
        if self.db is not None:
            # QA 172: the date, status and confidence are kept too (only the
            # text, group and time were, so nothing ever expired).
            self._collection(uid).document(fact["id"]).set({key: fact[key] for key in STORED_FIELDS})
        else:
            with self._lock:
                self._local_facts.setdefault(uid, {})[fact["id"]] = fact
        return fact

    def forget(self, uid: str, fact_id: str) -> bool:
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", fact_id or ""):
            return False
        if self.db is not None:
            self._collection(uid).document(fact_id).delete()
            return True
        with self._lock:
            return self._local_facts.get(uid, {}).pop(fact_id, None) is not None

    def forget_matching(self, uid: str, text: str) -> int:
        """Forget the one fact the user meant (accent-insensitive). A short
        word like "sạc" used to delete every fact containing it (Task 125)."""
        from .knowledge import fold

        needle = fold(text or "")
        words = set(re.findall(r"\w+", needle))
        if len(needle) < 3 or not words:
            return 0
        best, best_score, tie = None, 0.0, False
        for item in self.facts(uid):
            folded = fold(item["text"])
            if needle == folded or (len(needle) >= 8 and needle in folded):
                score = 1.0
            else:
                fact_words = set(re.findall(r"\w+", folded))
                score = len(words & fact_words) / max(len(words), 1)
            if score > best_score:
                best, best_score, tie = item, score, False
            elif score == best_score and score > 0:
                tie = True
        if best is None or best_score < 0.6 or tie:
            return 0
        return int(self.forget(uid, best["id"]))

    def clear(self, uid: str) -> int:
        """Every saved fact, also the ones waiting or past their date."""
        removed = 0
        for item in self._stored(uid, limit=500):
            removed += int(self.forget(uid, item["id"]))
        return removed
