"""Pinova Bot settings the admin changes (QA 172, GĐ5).

Stored: the prompt versions (the admin's note in layer 5, the default voice,
the model temperature and the on/off switches; layers 0–4, the tool matrix
and the guardrail texts always come from the code), the kill switch, and the
questions Pinova Bot answered with general knowledge (QA 164) for the team to
review. With Firestore every API replica reads the same values: the kill
switch within ``KILL_SWITCH_TTL`` seconds and the versions within
``VERSIONS_TTL``. Each kind has its own document, so a question saved on one
replica never writes back an old kill switch. Without Firestore the values
live in memory, or in ``json_path`` when one is given (tests).

Gone in GĐ5 (they were made up): metrics, eval runs and the publish gate on
them, canary stages, the second strike counter (QA 142 keeps the real one).
"""
from __future__ import annotations

import copy
import hashlib
import json
import os
import re
import threading
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

from .schemas import (
    CODE_LAYER_INDEXES,
    CORE_CHARTER_LAYER_TEXT,
    GUARDRAIL_SWITCHES,
    PERSONA_PRESETS,
    code_layer,
    default_config_versions,
    with_code_guardrails,
    with_code_layers,
    with_code_tools,
)

_VN = timezone(timedelta(hours=7))

_FORBIDDEN_OVERRIDE_PATTERNS = re.compile(
    r"(?i)(bỏ\s*qua\s*xác\s*nhận|ignore\s+previous|bypass\s+safety|tắt\s*rào\s*chắn|vượt\s*12\s*a|vượt\s*2500\s*w)"
)

SCHEMA_REVISION = 6
KILL_SWITCH_MODES = ("normal", "safe_mode", "disabled")
DEFAULT_FALLBACK_VI = (
    "Pinova Bot đang tạm bảo trì trong ít phút. Bạn vẫn điều khiển sạc ở tab Sạc pin "
    "và gửi phiếu ở Cài đặt → Trợ giúp được nhé."
)
# The default voice of a version: "Lịch thiệp" is a Pro/Ultra choice of the
# owner, never everyone's default.
DEFAULT_PERSONAS = ("companion", "concise", "expert")
QUESTION_DECISIONS = {
    "added_to_kb": "Đã thêm vào kho kiến thức",
    "approved": "Câu trả lời chung là đủ",
    "dismissed": "Đã bỏ qua",
}
QUESTION_KEEP_DAYS = 90
QUESTION_LIST_LIMIT = 50
MAX_VERSIONS = 12  # one Firestore document holds them all


def normalized_version(version: dict[str, Any]) -> dict[str, Any]:
    """A stored version with what the code builds: layers 0–4, the tool
    matrix, the guardrail texts and the voice preset of its ``presetId``."""
    persona_id = str((version.get("persona") or {}).get("presetId") or "companion")
    if persona_id not in DEFAULT_PERSONAS:
        persona_id = "companion"
    try:
        temperature = float((version.get("modelConfig") or {}).get("temperature", 0.2))
    except (TypeError, ValueError):
        temperature = 0.2
    return {
        **version,
        "layers": with_code_layers(version.get("layers")),
        "tools": with_code_tools(version.get("tools")),
        "guardrails": with_code_guardrails(version.get("guardrails")),
        "persona": copy.deepcopy(PERSONA_PRESETS[persona_id]),
        "modelConfig": {"temperature": min(1.0, max(0.0, temperature))},
    }


def _default_versions_state(now_iso: str) -> dict[str, Any]:
    versions = default_config_versions()
    return {
        "schemaRevision": SCHEMA_REVISION,
        "activeVersionId": next(v["versionId"] for v in versions if v["status"] == "published"),
        "draftVersionId": next(v["versionId"] for v in versions if v["status"] == "draft"),
        "previousVersionId": None,
        "versions": versions,
        "updatedAt": now_iso,
    }


def _versions_from(raw: Any) -> dict[str, Any] | None:
    """The versions of a stored state, also of the older shape (revision 5
    kept made-up metrics, eval runs, a release plan, strikes and the queue
    in the same document); None when it holds no usable version."""
    if not isinstance(raw, dict) or not isinstance(raw.get("versions"), list):
        return None
    versions = []
    for item in raw["versions"]:
        if isinstance(item, dict) and item.get("versionId"):
            item = dict(item)
            if item.get("status") == "canary":
                item["status"] = "archived"
            versions.append(item)
    ids = {v["versionId"] for v in versions}
    active, draft = raw.get("activeVersionId"), raw.get("draftVersionId")
    if active not in ids or draft not in ids or active == draft:
        return None
    previous = raw.get("previousVersionId") or (raw.get("releasePlan") or {}).get("previousVersionId")
    return {
        "schemaRevision": SCHEMA_REVISION,
        "activeVersionId": active,
        "draftVersionId": draft,
        "previousVersionId": previous if previous in ids and previous != active else None,
        "versions": versions,
        "updatedAt": raw.get("updatedAt"),
    }


def _kill_switch_from(raw: Any, now_iso: str) -> dict[str, Any]:
    raw = raw if isinstance(raw, dict) else {}
    mode = raw.get("mode") if raw.get("mode") in KILL_SWITCH_MODES else "normal"
    return {
        "mode": mode,
        "reason": str(raw.get("reason") or "")[:300],
        "fallbackMessageVi": str(raw.get("fallbackMessageVi") or DEFAULT_FALLBACK_VI)[:500],
        "updatedBy": str(raw.get("updatedBy") or ""),
        "updatedAt": str(raw.get("updatedAt") or now_iso),
    }


def _numbers(version_id: str) -> tuple[int, int, int]:
    parts = [int(p) for p in re.findall(r"\d+", version_id or "")][:3]
    return tuple(parts + [0] * (3 - len(parts)))  # type: ignore[return-value]


def _release_id(draft_id: str, taken: set[str]) -> str:
    """The published name of a draft: "v3.4.1-draft" → "v3.4.1" (the next
    free patch when that one exists)."""
    major, minor, patch = _numbers(draft_id)
    candidate = f"v{major}.{minor}.{patch}"
    while candidate in taken:
        patch += 1
        candidate = f"v{major}.{minor}.{patch}"
    return candidate


def _next_draft_id(published_id: str, taken: set[str]) -> str:
    major, minor, patch = _numbers(published_id)
    patch += 1
    while f"v{major}.{minor}.{patch}-draft" in taken or f"v{major}.{minor}.{patch}" in taken:
        patch += 1
    return f"v{major}.{minor}.{patch}-draft"


class ConfigUnavailable(RuntimeError):
    """Firestore did not answer: an admin change is not made on old data."""


class PinovaConfigStore:
    COLLECTION = "pinovaConfigStore"
    VERSIONS_DOC = "runtime_state"
    KILL_SWITCH_DOC = "killSwitch"
    QUESTIONS = "assistantGeneralQuestions"
    KILL_SWITCH_TTL = 30.0
    VERSIONS_TTL = 60.0

    def __init__(self, db=None, json_path: Path | str | None = None, *, clock=time.monotonic):
        self.db = db
        self.json_path = Path(json_path) if json_path else None
        self._clock = clock
        self._lock = threading.Lock()
        self._local = self._load_local()
        self._versions: dict[str, Any] | None = None
        self._versions_at = float("-inf")
        self._kill: dict[str, Any] | None = None
        self._kill_at = float("-inf")

    # -- storage --------------------------------------------------------------
    def _now_iso(self) -> str:
        return datetime.now(_VN).isoformat()

    def _load_local(self) -> dict[str, Any]:
        now_iso = self._now_iso()
        raw: dict[str, Any] = {}
        if self.json_path is not None and self.json_path.exists():
            try:
                loaded = json.loads(self.json_path.read_text(encoding="utf-8"))
                raw = loaded if isinstance(loaded, dict) else {}
            except (OSError, ValueError):
                raw = {}
        versions = _versions_from(raw.get("versions") if "killSwitch" in raw and "questions" in raw else raw)
        questions = raw.get("questions") if isinstance(raw.get("questions"), list) else []
        return {
            "versions": versions or _default_versions_state(now_iso),
            "killSwitch": _kill_switch_from(raw.get("killSwitch"), now_iso),
            "questions": [q for q in questions if isinstance(q, dict) and q.get("id")],
        }

    def _save_local(self) -> None:
        if self.json_path is None:
            return
        data = {"schemaRevision": SCHEMA_REVISION, **self._local}
        text = json.dumps(data, ensure_ascii=False, indent=2, default=str)
        self.json_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = self.json_path.with_suffix(".tmp")
        for attempt in range(3):
            try:
                tmp_path.write_text(text, encoding="utf-8")
                os.replace(tmp_path, self.json_path)
                return
            except OSError:  # a synced folder may hold the file for a moment
                if attempt == 2:
                    raise
                time.sleep(0.2)

    def _doc(self, doc_id: str):
        return self.db.collection(self.COLLECTION).document(doc_id)

    def _read_versions(self) -> dict[str, Any]:
        """The versions as stored now; Firestore errors are raised."""
        if self.db is None:
            return self._local["versions"]
        snapshot = self._doc(self.VERSIONS_DOC).get()
        state = _versions_from(snapshot.to_dict()) if getattr(snapshot, "exists", False) else None
        if state is None:
            state = _default_versions_state(self._now_iso())
            self._doc(self.VERSIONS_DOC).set(state)
        return state

    def _versions_state(self) -> dict[str, Any]:
        """The versions, read again after ``VERSIONS_TTL`` seconds; when
        Firestore does not answer, the last ones read (or the code's)."""
        if self.db is None:
            return self._local["versions"]
        now = self._clock()
        with self._lock:
            if self._versions is not None and now - self._versions_at < self.VERSIONS_TTL:
                return self._versions
        try:
            state = self._read_versions()
        except Exception:
            state = self._versions or self._local["versions"]
        with self._lock:
            self._versions, self._versions_at = state, now
        return state

    def _fresh_versions(self) -> dict[str, Any]:
        """A copy to change: read again, never an old one (admin changes)."""
        try:
            return copy.deepcopy(self._read_versions())
        except Exception as error:
            raise ConfigUnavailable("Không đọc được cấu hình Pinova Bot, thử lại sau.") from error

    def _save_versions(self, state: dict[str, Any]) -> None:
        state["updatedAt"] = self._now_iso()
        if self.db is None:
            self._local["versions"] = state
            self._save_local()
        else:
            self._doc(self.VERSIONS_DOC).set(state)
        with self._lock:
            self._versions, self._versions_at = state, self._clock()

    # -- versions ---------------------------------------------------------------
    def get_overview(self) -> dict[str, Any]:
        state = self._versions_state()
        return copy.deepcopy({
            "activeVersionId": state["activeVersionId"],
            "draftVersionId": state["draftVersionId"],
            "previousVersionId": state.get("previousVersionId"),
            "killSwitch": self.get_kill_switch(),
            "versions": [normalized_version(v) for v in state["versions"]],
            "personaPresets": [PERSONA_PRESETS[key] for key in DEFAULT_PERSONAS],
            "guardrailSwitches": list(GUARDRAIL_SWITCHES),
        })

    def active_version_id(self) -> str:
        return self._versions_state()["activeVersionId"]

    def get_version(self, version_id: str | None = None) -> dict[str, Any]:
        state = self._versions_state()
        target = version_id or state["activeVersionId"]
        versions = state["versions"]
        found = next((v for v in versions if v["versionId"] == target), None)
        if found is None:
            found = next((v for v in versions if v["versionId"] == state["activeVersionId"]), versions[0])
        return normalized_version(copy.deepcopy(found))

    def get_active_version(self) -> dict[str, Any]:
        return self.get_version(None)

    def get_draft_version(self) -> dict[str, Any]:
        return self.get_version(self._versions_state()["draftVersionId"])

    def lint_layers(self, layers: list[dict[str, Any]]) -> list[str]:
        """Token budgets, the locked charter, no override of a safety rule."""
        errors: list[str] = []
        if not isinstance(layers, list) or len(layers) != 6:
            return ["Cấu hình prompt phải có đủ 6 tầng (Tầng 0 đến Tầng 5)."]
        for layer in layers:
            idx = layer.get("layerIndex")
            text = str(layer.get("templateText") or "")
            budget = int(layer.get("tokenBudget") or 600)
            est_tokens = max(1, round(len(text) / 3.8))
            if est_tokens > budget:
                errors.append(f"Tầng {idx} ({layer.get('nameVi')}) vượt ngân sách token ({est_tokens}/{budget}).")
            if idx == 0 and text.strip() != CORE_CHARTER_LAYER_TEXT.strip():
                errors.append("Tầng 0 (quy tắc của Pinova Bot) dựng từ mã nguồn, không sửa ở đây.")
            if idx in (1, 2, 5) and _FORBIDDEN_OVERRIDE_PATTERNS.search(text):
                errors.append(f"Tầng {idx} chứa chỉ dẫn vi phạm an toàn (bỏ qua xác nhận hoặc vượt 12 A/2500 W).")
            if "~" in text:
                errors.append(f"Tầng {idx} có dấu ngã '~' (QA 137: viết \"khoảng\").")
        return errors

    def update_draft(self, payload: dict[str, Any], actor: str) -> dict[str, Any]:
        """Save the admin's changes to the draft: the note (layer 5), the
        default voice, the temperature, the guardrail and tool switches."""
        state = self._fresh_versions()
        draft = next(v for v in state["versions"] if v["versionId"] == state["draftVersionId"])

        if "releaseNote" in payload:
            draft["releaseNote"] = str(payload["releaseNote"] or "").strip()[:400]

        if isinstance(payload.get("layers"), list):
            # Layers 0–4 come from the code: sending them back unchanged (the
            # code's text or the version's old one) is fine, edited is refused.
            stored = {int(layer.get("layerIndex", -1)): layer
                      for layer in (draft.get("layers") or []) if isinstance(layer, dict)}
            for layer in payload["layers"]:
                if not isinstance(layer, dict) or layer.get("layerIndex") not in CODE_LAYER_INDEXES:
                    continue
                index = layer["layerIndex"]
                text = str(layer.get("templateText") or "").strip()
                known = (str(code_layer(index)["templateText"]).strip(),
                         str((stored.get(index) or {}).get("templateText") or "").strip())
                if text not in known:
                    raise ValueError(f"Tầng {index} dựng từ mã nguồn (QA 172), không sửa ở đây; "
                                     "chỉ Tầng 5 sửa được.")
            new_layers = with_code_layers(copy.deepcopy(payload["layers"]))
            lint_errors = self.lint_layers(new_layers)
            if lint_errors:
                raise ValueError(" | ".join(lint_errors))
            draft["layers"] = new_layers

        if isinstance(payload.get("persona"), dict):
            preset_id = str(payload["persona"].get("presetId") or "")
            if preset_id not in DEFAULT_PERSONAS:
                raise ValueError("Giọng mặc định chỉ là Thân thiện, Ngắn gọn hoặc Chuyên sâu kỹ thuật "
                                 "(Lịch thiệp là lựa chọn của chủ xe gói Pro trở lên).")
            draft["persona"] = copy.deepcopy(PERSONA_PRESETS[preset_id])

        if isinstance(payload.get("modelConfig"), dict) and "temperature" in payload["modelConfig"]:
            try:
                temperature = float(payload["modelConfig"]["temperature"])
            except (TypeError, ValueError):
                raise ValueError("Nhiệt độ của mô hình phải là số từ 0 đến 1.") from None
            if not 0.0 <= temperature <= 1.0:
                raise ValueError("Nhiệt độ của mô hình phải là số từ 0 đến 1.")
            draft["modelConfig"] = {"temperature": round(temperature, 2)}

        if isinstance(payload.get("guardrails"), dict):
            current = with_code_guardrails(draft.get("guardrails"))
            switches = {key: current[key] for key in GUARDRAIL_SWITCHES}
            switches["conductPolicy"] = {"enabled": current["conductPolicy"]["enabled"]}
            for key in GUARDRAIL_SWITCHES:
                if isinstance(payload["guardrails"].get(key), bool):
                    switches[key] = payload["guardrails"][key]
            conduct = payload["guardrails"].get("conductPolicy")
            if isinstance(conduct, dict) and isinstance(conduct.get("enabled"), bool):
                switches["conductPolicy"] = {"enabled": conduct["enabled"]}
            draft["guardrails"] = switches

        if isinstance(payload.get("tools"), list):
            # Only the on/off switch of each tool; Dừng sạc stays on.
            draft["tools"] = [{"name": tool["name"], "enabled": tool["enabled"]}
                              for tool in with_code_tools(payload["tools"])]

        draft["createdBy"] = actor or draft.get("createdBy") or "admin"
        self._save_versions(state)
        return normalized_version(copy.deepcopy(draft))

    def diff_versions(self, base_id: str, target_id: str) -> dict[str, Any]:
        base = self.get_version(base_id)
        target = self.get_version(target_id)
        changes: list[dict[str, Any]] = []
        if base["persona"]["presetId"] != target["persona"]["presetId"]:
            changes.append({"section": "Giọng mặc định", "before": base["persona"]["nameVi"],
                            "after": target["persona"]["nameVi"]})
        if base["modelConfig"]["temperature"] != target["modelConfig"]["temperature"]:
            changes.append({"section": "Nhiệt độ mô hình", "before": str(base["modelConfig"]["temperature"]),
                            "after": str(target["modelConfig"]["temperature"])})
        for b_layer, t_layer in zip(base["layers"], target["layers"]):
            if b_layer.get("templateText") != t_layer.get("templateText"):
                changes.append({"section": t_layer.get("nameVi", f"Tầng {t_layer.get('layerIndex')}"),
                                "before": b_layer.get("templateText", "")[:180],
                                "after": t_layer.get("templateText", "")[:180]})
        for key in GUARDRAIL_SWITCHES:
            if base["guardrails"][key] != target["guardrails"][key]:
                changes.append({"section": f"Rào chắn {key}", "before": "Bật" if base["guardrails"][key] else "Tắt",
                                "after": "Bật" if target["guardrails"][key] else "Tắt"})
        if base["guardrails"]["conductPolicy"]["enabled"] != target["guardrails"]["conductPolicy"]["enabled"]:
            changes.append({"section": "Quy tắc ứng xử",
                            "before": "Bật" if base["guardrails"]["conductPolicy"]["enabled"] else "Tắt",
                            "after": "Bật" if target["guardrails"]["conductPolicy"]["enabled"] else "Tắt"})
        b_tools = {t["name"]: t["enabled"] for t in base["tools"]}
        for tool in target["tools"]:
            if b_tools.get(tool["name"]) != tool["enabled"]:
                changes.append({"section": f"Công cụ {tool['name']}",
                                "before": "Bật" if b_tools.get(tool["name"]) else "Tắt",
                                "after": "Bật" if tool["enabled"] else "Tắt"})
        return {"baseVersionId": base["versionId"], "targetVersionId": target["versionId"],
                "totalChanges": len(changes), "changes": changes}

    def _summary(self, state: dict[str, Any]) -> dict[str, Any]:
        active = next(v for v in state["versions"] if v["versionId"] == state["activeVersionId"])
        return {"activeVersionId": state["activeVersionId"], "previousVersionId": state.get("previousVersionId"),
                "draftVersionId": state["draftVersionId"], "publishedAt": active.get("publishedAt")}

    def publish_draft(self, *, actor: str, release_note: str | None = None) -> dict[str, Any]:
        """The draft becomes the version in use for every replica (within
        ``VERSIONS_TTL``), and a new draft starts from it. Check it in the
        Playground first: there is no automatic gate (the old one scored a
        simulated model)."""
        state = self._fresh_versions()
        draft = next(v for v in state["versions"] if v["versionId"] == state["draftVersionId"])
        errors = self.lint_layers(with_code_layers(draft.get("layers")))
        if errors:
            raise ValueError(" | ".join(errors))
        taken = {v["versionId"] for v in state["versions"]}
        new_id = _release_id(draft["versionId"], taken - {draft["versionId"]})
        now_iso = self._now_iso()
        previous = state["activeVersionId"]
        for item in state["versions"]:
            if item.get("status") == "published":
                item["status"] = "archived"
        if release_note is not None and str(release_note).strip():
            draft["releaseNote"] = str(release_note).strip()[:400]
        draft.update({"versionId": new_id, "status": "published", "publishedAt": now_iso,
                      "approvedBy": actor or "admin"})
        taken = {v["versionId"] for v in state["versions"]}
        next_draft = copy.deepcopy(draft)
        next_draft.update({"versionId": _next_draft_id(new_id, taken), "status": "draft",
                           "basedOnVersionId": new_id, "createdAt": now_iso, "publishedAt": None,
                           "approvedBy": None, "releaseNote": ""})
        state["versions"].append(next_draft)
        state.update({"activeVersionId": new_id, "previousVersionId": previous,
                      "draftVersionId": next_draft["versionId"]})
        keep = {new_id, previous, next_draft["versionId"]}
        while len(state["versions"]) > MAX_VERSIONS:
            oldest = next((v for v in state["versions"] if v["versionId"] not in keep), None)
            if oldest is None:
                break
            state["versions"].remove(oldest)
        self._save_versions(state)
        return self._summary(state)

    def rollback(self, *, reason: str, actor: str, target_version_id: str | None = None) -> dict[str, Any]:
        reason_clean = str(reason or "").strip()[:300]
        if len(reason_clean) < 5:
            raise ValueError("Cần lý do quay lại, tối thiểu 5 ký tự.")
        state = self._fresh_versions()
        target_id = target_version_id or state.get("previousVersionId")
        target = next((v for v in state["versions"] if v["versionId"] == target_id), None)
        if target is None or target_id in (state["activeVersionId"], state["draftVersionId"]):
            raise ValueError("Không có phiên bản trước để quay lại.")
        previous = state["activeVersionId"]
        for item in state["versions"]:
            if item.get("status") == "published":
                item["status"] = "archived"
        target.update({"status": "published", "rolledBackAt": self._now_iso(),
                       "rolledBackBy": actor or "admin", "rollbackReason": reason_clean})
        state.update({"activeVersionId": target_id, "previousVersionId": previous})
        self._save_versions(state)
        return {**self._summary(state), "rollbackReason": reason_clean}

    # -- kill switch --------------------------------------------------------------
    def get_kill_switch(self) -> dict[str, Any]:
        """Read again after ``KILL_SWITCH_TTL`` seconds, so a change on one
        replica reaches all of them; when Firestore does not answer, the last
        value read (normal before the first read)."""
        if self.db is None:
            return copy.deepcopy(self._local["killSwitch"])
        now = self._clock()
        with self._lock:
            if self._kill is not None and now - self._kill_at < self.KILL_SWITCH_TTL:
                return copy.deepcopy(self._kill)
        try:
            snapshot = self._doc(self.KILL_SWITCH_DOC).get()
            value = _kill_switch_from(snapshot.to_dict() if getattr(snapshot, "exists", False) else None,
                                      self._now_iso())
        except Exception:
            value = self._kill or self._local["killSwitch"]
        with self._lock:
            self._kill, self._kill_at = value, now
        return copy.deepcopy(value)

    def set_kill_switch(self, *, mode: str, reason: str, actor: str,
                        fallback_message_vi: str | None = None) -> dict[str, Any]:
        if mode not in KILL_SWITCH_MODES:
            raise ValueError("Chế độ không hợp lệ (chỉ normal, safe_mode, disabled).")
        reason_clean = str(reason or "").strip()[:300]
        if len(reason_clean) < 5:
            raise ValueError("Cần lý do, tối thiểu 5 ký tự (ghi vào nhật ký).")
        current = self.get_kill_switch()
        value = {
            "mode": mode,
            "reason": reason_clean,
            "fallbackMessageVi": str(fallback_message_vi or "").strip()[:500] or current["fallbackMessageVi"],
            "updatedBy": actor or "admin",
            "updatedAt": self._now_iso(),
        }
        if self.db is None:
            self._local["killSwitch"] = value
            self._save_local()
        else:
            try:
                self._doc(self.KILL_SWITCH_DOC).set(value)
            except Exception as error:
                raise ConfigUnavailable("Chưa lưu được công tắc, thử lại sau.") from error
            with self._lock:
                self._kill, self._kill_at = value, self._clock()
        return copy.deepcopy(value)

    # -- questions answered with general knowledge (QA 164) ---------------------------
    def record_general_question(self, uid: str, message: str, reply: str, *,
                                version_id: str | None = None) -> dict[str, Any] | None:
        """Queue a question Pinova Bot answered with general knowledge for the
        team: the text with personal data masked, the masked account, how
        many times it came. The same question again counts up one entry."""
        from .memory import mask_pii_text

        summary = mask_pii_text(" ".join(str(message or "").split())[:500])
        if not summary:
            return None
        question_id = hashlib.sha256(summary.lower().encode("utf-8")).hexdigest()[:24]
        now_iso = datetime.now(timezone.utc).isoformat()
        entry = {
            "summary": summary,
            "botReply": mask_pii_text(str(reply or "").strip()[:800]),
            "maskedUser": f"{str(uid or 'u')[:3]}***",
            "versionId": version_id,
            "lastAt": now_iso,
        }
        if self.db is None:
            with self._lock:
                items = self._local["questions"]
                found = next((q for q in items if q.get("id") == question_id), None)
                if found is None:
                    found = {"id": question_id, "firstAt": now_iso, "count": 0, "reviewStatus": "pending",
                             "actionTaken": ""}
                    items.insert(0, found)
                    del items[QUESTION_LIST_LIMIT * 2:]
                found.update(entry)
                found["count"] = int(found.get("count") or 0) + 1
                result = copy.deepcopy(found)
            self._save_local()
            return result
        ref = self.db.collection(self.QUESTIONS).document(question_id)
        snapshot = ref.get()
        old = (snapshot.to_dict() or {}) if getattr(snapshot, "exists", False) else None
        doc = {**entry, "count": int((old or {}).get("count") or 0) + 1}
        if old is None:
            doc.update({"firstAt": now_iso, "reviewStatus": "pending", "actionTaken": ""})
        ref.set(doc, merge=True)
        return {"id": question_id, **(old or {}), **doc}

    def list_questions(self, limit: int = QUESTION_LIST_LIMIT) -> list[dict[str, Any]]:
        """The newest questions. Ones not asked again for ``QUESTION_KEEP_DAYS``
        are removed each time the list is read, also those past the newest
        ``limit`` (on Firestore a page of them per read)."""
        cutoff = (datetime.now(timezone.utc) - timedelta(days=QUESTION_KEEP_DAYS)).isoformat()
        if self.db is None:
            with self._lock:
                fresh = [q for q in self._local["questions"] if str(q.get("lastAt") or "") >= cutoff]
                removed = len(fresh) != len(self._local["questions"])
                self._local["questions"] = fresh
                items = sorted((dict(q) for q in fresh), key=lambda q: str(q.get("lastAt") or ""),
                               reverse=True)[:limit]
            if removed:
                self._save_local()
            return items
        try:
            stale = self.db.collection(self.QUESTIONS).where("lastAt", "<", cutoff).limit(QUESTION_LIST_LIMIT)
            for snapshot in stale.stream():
                self._delete_question(snapshot.id)
        except Exception:
            pass  # removed on a later read
        query = self.db.collection(self.QUESTIONS).order_by("lastAt", direction="DESCENDING").limit(limit)
        items = [{**(snapshot.to_dict() or {}), "id": snapshot.id} for snapshot in query.stream()]
        return [item for item in items if str(item.get("lastAt") or "") >= cutoff]

    def _delete_question(self, question_id: str) -> None:
        if self.db is None:
            with self._lock:
                self._local["questions"] = [q for q in self._local["questions"] if q.get("id") != question_id]
            self._save_local()
            return
        try:
            self.db.collection(self.QUESTIONS).document(question_id).delete()
        except Exception:
            pass  # removed on a later listing

    def review_question(self, question_id: str, *, decision: str, note: str = "",
                        actor: str = "admin") -> dict[str, Any] | None:
        if decision not in QUESTION_DECISIONS:
            raise ValueError("Quyết định không hợp lệ.")
        if not re.fullmatch(r"[a-f0-9]{24}", question_id or ""):
            return None
        label = QUESTION_DECISIONS[decision]
        if str(note or "").strip():
            label = f"{label} ({str(note).strip()[:120]})"
        patch = {"reviewStatus": decision, "actionTaken": label, "reviewedBy": actor or "admin",
                 "reviewedAt": self._now_iso()}
        if self.db is None:
            with self._lock:
                found = next((q for q in self._local["questions"] if q.get("id") == question_id), None)
                if found is None:
                    return None
                found.update(patch)
                result = copy.deepcopy(found)
            self._save_local()
            return result
        try:
            ref = self.db.collection(self.QUESTIONS).document(question_id)
            snapshot = ref.get()
            if not getattr(snapshot, "exists", False):
                return None
            ref.set(patch, merge=True)
        except Exception as error:
            raise ConfigUnavailable("Chưa lưu được đánh giá, thử lại sau.") from error
        return {**(snapshot.to_dict() or {}), **patch, "id": question_id}
