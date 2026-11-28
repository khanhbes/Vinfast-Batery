"""How each dashboard-model version does in real scans (numbers only).

The scanner sends one small report when it closes (which reader read, how
many frames, time per frame, time to lock, how it ended) and the reading
sheet one when the owner saves (did they change the scanned number). They
become counters in `scanModelStats/{version}`: no image, no user id, no
number read. The admin page turns them into lock time, ms per frame, the
detector's share of frames and how often a scanned number was corrected.
"""
from __future__ import annotations

import re
from datetime import datetime, timezone
from typing import Callable

COLLECTION = "scanModelStats"
NO_MODEL = "none"  # scans with the 7-segment reader only
RESULTS = ("locked", "partial", "photo", "gallery", "manual", "closed")
_VERSION_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{2,63}$")
# Caps so one odd report cannot skew the averages.
MAX_FRAMES = 2000
MAX_MS_SUM = 600_000
MAX_LOCK_MS = 120_000


def _int(value, cap: int) -> int:
    try:
        n = int(value)
    except (TypeError, ValueError):
        return 0
    return max(0, min(cap, n))


def _version(value) -> str:
    text = str(value or "")
    return text if _VERSION_RE.match(text) else NO_MODEL


class ScanModelStats:
    def __init__(self, db_getter: Callable[[], object], increment: Callable[[int], object] | None = None):
        self._db = db_getter
        self._increment = increment

    def _inc(self, n: int):
        if self._increment is not None:
            return self._increment(n)
        from google.cloud import firestore as gfs

        return gfs.Increment(n)

    def record(self, event: dict) -> bool:
        """Adds one report; False when it is not one we count."""
        db = self._db()
        if db is None or not isinstance(event, dict):
            return False
        version = _version(event.get("model"))
        kind = event.get("kind") or "scan"
        fields: dict[str, int] = {}
        if kind == "scan":
            result = event.get("result")
            if result not in RESULTS:
                return False
            frames = _int(event.get("frames"), MAX_FRAMES)
            fields = {
                "scans": 1,
                f"result_{result}": 1,
                "frames": frames,
                "yoloFrames": min(frames, _int(event.get("yoloFrames"), MAX_FRAMES)),
                "trackedFrames": min(frames, _int(event.get("trackedFrames"), MAX_FRAMES)),
                "msSum": _int(event.get("msSum"), MAX_MS_SUM),
                "ai": 1 if event.get("ai") is True else 0,
            }
            lock = event.get("lockMs")
            if lock is not None and result == "locked":
                fields["lockN"] = 1
                fields["lockMsSum"] = _int(lock, MAX_LOCK_MS)
        elif kind == "label":
            for key in ("soc", "odo"):
                if event.get(f"{key}Scanned") is True:
                    fields[f"{key}Labels"] = 1
                    fields[f"{key}Fixed"] = 1 if event.get(f"{key}Changed") is True else 0
            if not fields:
                return False
        else:
            return False
        update = {k: self._inc(v) for k, v in fields.items() if v}
        if not update:
            return False
        update["version"] = version
        update["updatedAt"] = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        db.collection(COLLECTION).document(version).set(update, merge=True)
        return True

    def all(self, limit: int = 50) -> dict[str, dict]:
        db = self._db()
        if db is None:
            return {}
        rows = db.collection(COLLECTION).order_by("updatedAt", direction="DESCENDING").limit(limit).stream()
        return {d.get("version"): summary(d) for d in (s.to_dict() or {} for s in rows) if d.get("version")}


def summary(doc: dict) -> dict:
    """The counters and what the admin page shows from them."""
    def n(key):
        return int(doc.get(key) or 0)

    def share(a, b):
        return round(a / b, 4) if b else None

    return {
        "scans": n("scans"),
        "results": {r: n(f"result_{r}") for r in RESULTS},
        "lockedShare": share(n("result_locked"), n("scans")),
        "lockMsAvg": round(n("lockMsSum") / n("lockN")) if n("lockN") else None,
        "msPerFrame": round(n("msSum") / n("frames")) if n("frames") else None,
        "detectorShare": share(n("yoloFrames"), n("frames")),
        "trackedShare": share(n("trackedFrames"), n("frames")),
        "aiShare": share(n("ai"), n("scans")),
        "socFixedShare": share(n("socFixed"), n("socLabels")),
        "odoFixedShare": share(n("odoFixed"), n("odoLabels")),
        "labels": {"soc": n("socLabels"), "odo": n("odoLabels")},
        "updatedAt": doc.get("updatedAt"),
    }
