"""HTTP surface for Pinova Bot (Task 124) and its admin page (QA 172, GĐ5)."""
from __future__ import annotations

import json
import queue
import re
import threading
from datetime import datetime, timezone

from flask import Blueprint, Response, g, has_app_context, jsonify, request

from .config_store import ConfigUnavailable
from .eval_runner import playground_turn
from .feedback import MAX_BODY_BYTES as FEEDBACK_MAX_BYTES
from .feedback import FeedbackError, FeedbackLimiter, FeedbackStore, clean_feedback
from .gemini import GeminiUnavailable
from .engine import BOT_SERVER_VERSION, CHAT_DEADLINE_SECONDS
from .guardrails import check_emergency_sos
from .memory import SettingsError
from .tips import clean as clean_tip
from .turn_log import TurnLog, new_turn_id

# QA 164: a photo for Pinova Bot (Pro/Ultra). The relay takes 512 KB bodies,
# so the app sends a compressed JPEG; it is never stored.
IMAGE_MIME = ("image/jpeg", "image/png", "image/webp")
IMAGE_MAX_BYTES = 350 * 1024
IMAGE_DEFAULT_QUESTION = "Bạn xem giúp mình ảnh này."


def clean_image(raw) -> dict | None:
    """``{"mimeType", "data"}`` with base64 data of an allowed, small image."""
    import base64
    import binascii
    if not isinstance(raw, dict):
        return None
    mime = str(raw.get("mimeType") or "").lower()
    data = raw.get("data")
    if mime not in IMAGE_MIME or not isinstance(data, str) or not data:
        return None
    if len(data) > IMAGE_MAX_BYTES * 4 // 3 + 8:
        return None
    try:
        decoded = base64.b64decode(data, validate=True)
    except (binascii.Error, ValueError):
        return None
    if not decoded or len(decoded) > IMAGE_MAX_BYTES:
        return None
    signatures = {"image/jpeg": (b"\xff\xd8",), "image/png": (b"\x89PNG",), "image/webp": (b"RIFF",)}
    if not decoded.startswith(signatures[mime]):
        return None
    return {"mimeType": mime, "data": data}


# A password or access code typed into a settings box (QA 163).
_SECRET = re.compile(r"(mật khẩu|mat khau|password|passwd|token|api[ _-]?key|otp|mã pin)\s*[:=]", re.I)


def create_assistant_blueprint(*, engine, memory, quota, knowledge, auth_resolver, require_admin, db=None,
                               audit=None, tips=None, image_quota=None, feedback_store=None,
                               feedback_limiter=None):
    bp = Blueprint("assistant", __name__)
    # QA 173 (GĐ2): 👍/👎 under users/{uid}/assistantFeedback (Admin SDK only).
    feedback_store = feedback_store if feedback_store is not None else FeedbackStore(db)
    feedback_limiter = feedback_limiter if feedback_limiter is not None else FeedbackLimiter()

    def fail(status, code, message, retryable=False):
        return jsonify({"success": False, "error": {"code": code, "message": message, "retryable": retryable}}), status

    def user():
        uid, _email, _role = auth_resolver()
        return uid

    def admin_actor() -> tuple[str, str]:
        uid = getattr(request, "_uid", None) or "admin"
        email = getattr(request, "_email", None) or ""
        return str(uid), str(email)

    def request_id() -> str | None:
        # server.py keeps the request's id in ``g`` (the [access] line's rid).
        return getattr(g, "request_id", None) if has_app_context() else None

    def turn_extras(log: TurnLog) -> dict:
        """QA 173 (GĐ2): what the app sends back with 👍/👎 on this answer."""
        return {"turnId": log.get("turnId"), "tools": list(dict.fromkeys(log.get("tools") or [])),
                "promptVersion": log.get("prompt")}

    @bp.post("/api/assistant/chat")
    def chat():
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        body = request.get_json(silent=True) or {}
        # QA 173 (GĐ2): one [assistant] line per turn, whatever its end.
        log = TurnLog(rid=request_id(), turnId=new_turn_id(), bot=BOT_SERVER_VERSION,
                      stream=body.get("stream") is True, image=body.get("image") is not None)

        def answered(data: dict, outcome: str, **fields):
            log.write(outcome=outcome, **fields)
            return jsonify({"success": True, "data": {**data, "turnId": log["turnId"]}})

        def refused(status, code, message):
            log.write(outcome="refused", code=code)
            return fail(status, code, message)

        # QA 164: a photo (Pro/Ultra); without a question it gets a default one.
        image = None
        if body.get("image") is not None:
            image = clean_image(body.get("image"))
            if image is None:
                return refused(400, "INVALID_IMAGE", "Ảnh không đọc được hoặc quá lớn. Hãy chụp lại.")
            if not str(body.get("message") or "").strip():
                body = {**body, "message": IMAGE_DEFAULT_QUESTION}
        # Rule 9: Emergency SOS never costs quota and is never blocked by 429
        sos = check_emergency_sos(str(body.get("message") or ""))
        if sos:
            left = max(0, quota.limit_for(uid) - quota.used_today(uid))
            return answered({**sos, "remainingToday": left}, "sos")
        # Empty / secret-bearing messages are answered without the model and
        # never cost a message from the daily quota (Task 125).
        early = engine.precheck(body.get("message"))
        if early:
            left = max(0, quota.limit_for(uid) - quota.used_today(uid))
            return answered({**early, "remainingToday": left}, "secret" if early.get("sensitive") else "empty")
        # QA 142: lock, spam, tricks and violations are answered before
        # the quota and the model.
        _uid, email, _role = auth_resolver()
        gated = engine.conduct_gate(uid, body.get("message"), email=email, context=body.get("context"))
        if gated:
            left = max(0, quota.limit_for(uid) - quota.used_today(uid))
            return answered({**gated, "remainingToday": left}, "conduct",
                            cause=gated.get("guardrailReason") or gated.get("source"))
        if image is not None:
            if not engine.allows(uid, "assistant_image"):
                return refused(403, "PREMIUM_REQUIRED", "Gửi ảnh cho Pinova Bot thuộc gói Pro trở lên.")
            if image_quota is not None and not image_quota.take(uid)[0]:
                return refused(429, "IMAGE_QUOTA", "Hôm nay bạn đã dùng hết lượt ảnh AI.")
        allowed, remaining = quota.take(uid)
        if not allowed:
            if image is not None and image_quota is not None:
                image_quota.refund(uid)
            return refused(429, "ASSISTANT_QUOTA",
                           "Bạn đã dùng hết lượt trò chuyện hôm nay. Pinova Bot chuyển sang chế độ cơ bản.")

        def refund():
            quota.refund(uid)
            if image is not None and image_quota is not None:
                image_quota.refund(uid)

        if body.get("stream") is True:
            return _stream_chat(uid, body, remaining, image, refund, log)
        try:
            result = engine.chat(uid, body.get("message"), body.get("history"), body.get("context"),
                                 image=image, turn_log=log)
        except GeminiUnavailable as error:
            refund()
            code = "ASSISTANT_NOT_CONFIGURED" if str(error) == "notConfigured" else "ASSISTANT_UNAVAILABLE"
            log.write(outcome="error", code=code, cause=str(error))
            if code == "ASSISTANT_NOT_CONFIGURED":
                return fail(503, code, "Trợ lý AI chưa được cấu hình.")
            return fail(503, code, "Trợ lý AI tạm thời không phản hồi.", retryable=True)
        except Exception as error:
            # Firestore/tool/bug: the user got no answer, so no charge.
            refund()
            log.write(outcome="error", code="ASSISTANT_UNAVAILABLE", cause=type(error).__name__)
            return fail(503, "ASSISTANT_UNAVAILABLE", "Trợ lý AI tạm thời không phản hồi.", retryable=True)
        log.write()
        return jsonify({"success": True, "data": {**result, **turn_extras(log), "remainingToday": remaining}})

    def _sse(event: str, data) -> str:
        return f"event: {event}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n"

    def _stream_chat(uid: str, body: dict, remaining, image=None, refund=None, log: TurnLog | None = None):
        """QA 164: the same turn as JSON chat, as server-sent events: ``delta``
        while the model writes, ``status`` while a tool reads, ``reset`` when
        a later round replaces the text, then ``done`` with the whole checked
        result (the app shows that one) or ``error``. The model runs on its own
        thread, so a closed connection never leaves a turn half done (and its
        [assistant] line is written all the same)."""
        events: queue.Queue = queue.Queue()
        log = log if log is not None else TurnLog(turnId=new_turn_id(), bot=BOT_SERVER_VERSION, stream=True)

        def emit(kind, data):
            events.put(("event", kind, data))

        def run():
            try:
                result = engine.chat(uid, body.get("message"), body.get("history"), body.get("context"),
                                     on_event=emit, image=image, turn_log=log)
                log.write()
                events.put(("done", {**result, **turn_extras(log)}))
            except GeminiUnavailable as error:
                (refund or (lambda: quota.refund(uid)))()
                code = "ASSISTANT_NOT_CONFIGURED" if str(error) == "notConfigured" else "ASSISTANT_UNAVAILABLE"
                log.write(outcome="error", code=code, cause=str(error))
                events.put(("error", code))
            except Exception as error:
                (refund or (lambda: quota.refund(uid)))()
                log.write(outcome="error", code="ASSISTANT_UNAVAILABLE", cause=type(error).__name__)
                events.put(("error", "ASSISTANT_UNAVAILABLE"))

        threading.Thread(target=run, name="assistant-stream", daemon=True).start()

        def generate():
            # A first byte at once: proxies open the stream, the app knows
            # the turn is under way.
            yield _sse("start", {"botVersion": BOT_SERVER_VERSION})
            while True:
                try:
                    item = events.get(timeout=CHAT_DEADLINE_SECONDS + 15)
                except queue.Empty:
                    yield _sse("error", {"code": "ASSISTANT_UNAVAILABLE",
                                         "message": "Trợ lý AI tạm thời không phản hồi."})
                    return
                if item[0] == "event":
                    _, kind, data = item
                    if kind == "delta":
                        yield _sse("delta", {"text": data})
                    elif kind == "status":
                        yield _sse("status", {"text": data})
                    elif kind == "reset":
                        yield _sse("reset", {})
                elif item[0] == "done":
                    yield _sse("done", {**item[1], "remainingToday": remaining})
                    return
                else:
                    yield _sse("error", {"code": item[1], "message": "Trợ lý AI tạm thời không phản hồi."})
                    return

        return Response(generate(), mimetype="text/event-stream",
                        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})

    @bp.post("/api/assistant/feedback")
    def feedback():
        """QA 173 (GĐ2): 👍/👎 on one answer. Always the rating and the
        answer's numbers (versions, tools, step times), never words; the
        question and the answer only on a 👎 the owner chose to send them
        with. Kept 90 days (``feedback.FEEDBACK_DAYS``)."""
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        if (request.content_length or 0) > FEEDBACK_MAX_BYTES or \
                len(request.get_data(cache=True)) > FEEDBACK_MAX_BYTES:
            return fail(413, "FEEDBACK_TOO_LARGE", "Đánh giá quá dài.")
        body = request.get_json(silent=True)
        if not isinstance(body, dict):
            return fail(400, "INVALID_FEEDBACK", "Đánh giá không hợp lệ.")
        try:
            doc = clean_feedback(body)
        except FeedbackError as error:
            return fail(400, error.code, error.message)
        if not feedback_limiter.allow(uid):
            return fail(429, "FEEDBACK_RATE", "Bạn gửi đánh giá hơi nhanh. Thử lại sau ít phút nhé.",
                        retryable=True)
        try:
            feedback_store.save(uid, doc)
        except Exception as error:
            print(f"[error] route=/api/assistant/feedback cause={type(error).__name__}", flush=True)
            return fail(503, "FEEDBACK_UNAVAILABLE", "Chưa lưu được đánh giá. Thử lại sau nhé.", retryable=True)
        return jsonify({"success": True, "data": {
            "status": "received", "messageId": doc["messageId"], "rating": doc["rating"],
            "shared": doc["shared"], "expiresAt": doc["expiresAt"].isoformat()}})

    @bp.get("/api/assistant/memory")
    def get_memory():
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        facts = [{**item, "createdAt": item["createdAt"].isoformat() if hasattr(item.get("createdAt"), "isoformat")
                  else item.get("createdAt")} for item in memory.facts(uid)]
        return jsonify({"success": True, "data": {"settings": memory.settings(uid), "facts": facts,
                                                  "usage": {"usedToday": quota.used_today(uid), "limit": quota.limit_for(uid)}}})

    @bp.delete("/api/assistant/memory/<fact_id>")
    def delete_fact(fact_id):
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        return jsonify({"success": True, "data": {"deleted": memory.forget(uid, fact_id)}})

    @bp.delete("/api/assistant/memory")
    def clear_memory():
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        return jsonify({"success": True, "data": {"deleted": memory.clear(uid)}})

    def _settings_payload(uid: str) -> dict:
        """QA 163: the owner's Pinova Bot settings, today's messages, versions."""
        limit = quota.limit_for(uid)
        used = quota.used_today(uid)
        tier = engine.entitlements.tier(uid) if getattr(engine, "entitlements", None) else "ultra"
        return {**memory.settings(uid),
                "quota": {"used": used, "limit": limit, "left": max(0, limit - used)},
                "conciergeAllowed": tier != "free",
                "botVersion": BOT_SERVER_VERSION,
                "promptVersion": engine.config_store.active_version_id()
                if getattr(engine, "config_store", None) else None}

    @bp.get("/api/assistant/settings")
    def get_settings():
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        return jsonify({"success": True, "data": _settings_payload(uid)})

    @bp.put("/api/assistant/settings")
    def put_settings():
        uid = user()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        body = request.get_json(silent=True) or {}
        # QA 163: style, length, how to be called, what to know, follow-ups;
        # the old body (learningEnabled alone) still works.
        patch = {key: body[key] for key in ("learningEnabled", "persona", "length", "callMe",
                                            "aboutMe", "followUps") if key in body}
        if not patch:
            return fail(400, "invalidSettings", "Thiếu cài đặt")
        if any(_SECRET.search(str(patch.get(key) or "")) for key in ("callMe", "aboutMe")):
            return fail(400, "invalidSettings", "Đừng nhập mật khẩu hay mã truy cập vào đây.")
        tier = engine.entitlements.tier(uid) if getattr(engine, "entitlements", None) else "ultra"
        try:
            memory.set_settings(uid, patch, allow_concierge=tier != "free")
        except SettingsError as error:
            if str(error) == "personaPlan":
                return fail(403, "premiumRequired", "Giọng Lịch thiệp có ở gói Pro và Ultra.")
            return fail(400, "invalidSettings", "Cài đặt không hợp lệ.")
        return jsonify({"success": True, "data": _settings_payload(uid)})

    # -- QA 163: Mẹo nhỏ ------------------------------------------------------
    @bp.get("/api/tips")
    def get_tips():
        if not user():
            return fail(401, "unauthorized", "Cần đăng nhập")
        if tips is None:
            return fail(503, "tipsUnavailable", "Chưa có mẹo.", retryable=True)
        return jsonify({"success": True, "data": tips.listing()})

    @bp.get("/api/admin/tips")
    @require_admin
    def admin_tips():
        return jsonify({"success": True, "data": tips.admin_entries() if tips else []})

    @bp.put("/api/admin/tips/<tip_id>")
    @require_admin
    def admin_put_tip(tip_id):
        if tips is None or db is None:
            return fail(503, "tipsUnavailable", "Chưa cấu hình kho mẹo.")
        if not re.fullmatch(r"[a-z0-9-]{3,60}", tip_id or ""):
            return fail(400, "invalidTip", "Mã mẹo chỉ gồm chữ thường, số và dấu gạch.")
        body = request.get_json(silent=True) or {}
        base = next((t for t in tips.admin_entries() if t["id"] == tip_id), None)
        tip = clean_tip(tip_id, body, base)
        if tip is None:
            return fail(400, "invalidTip", "Cần tiêu đề, nội dung và nhóm hợp lệ.")
        doc = {**tip, "enabled": body.get("enabled") is not False,
               "updatedAt": datetime.now(timezone.utc).isoformat()}
        db.collection(tips.COLLECTION).document(tip_id).set(doc)
        tips.invalidate()
        if audit:
            audit("assistant_tip_put", "assistantTips", tip_id,
                  getattr(request, "_uid", "") or "", getattr(request, "_email", "") or "",
                  {"category": tip["category"], "enabled": doc["enabled"]})
        return jsonify({"success": True, "data": doc})

    @bp.delete("/api/admin/tips/<tip_id>")
    @require_admin
    def admin_hide_tip(tip_id):
        if tips is None or db is None:
            return fail(503, "tipsUnavailable", "Chưa cấu hình kho mẹo.")
        db.collection(tips.COLLECTION).document(tip_id).set(
            {"enabled": False, "updatedAt": datetime.now(timezone.utc).isoformat()}, merge=True)
        tips.invalidate()
        if audit:
            audit("assistant_tip_hide", "assistantTips", tip_id,
                  getattr(request, "_uid", "") or "", getattr(request, "_email", "") or "",
                  {"enabled": False})
        return jsonify({"success": True, "data": {"id": tip_id, "enabled": False}})

    # -- admin knowledge ----------------------------------------------------
    @bp.get("/api/admin/assistant/knowledge")
    @require_admin
    def list_knowledge():
        return jsonify({"success": True, "data": {
            "entries": knowledge.admin_entries(),
            "assistant": {"configured": engine.gemini.configured, "model": engine.gemini.model,
                          "dailyLimit": quota.limit}}})

    @bp.put("/api/admin/assistant/knowledge/<entry_id>")
    @require_admin
    def put_knowledge(entry_id):
        if not re.fullmatch(r"[a-z0-9-]{2,60}", entry_id or ""):
            return fail(400, "invalidId", "Mã mục chỉ gồm a-z, 0-9 và dấu gạch")
        body = request.get_json(silent=True) or {}
        title, text = str(body.get("title") or "").strip(), str(body.get("body") or "").strip()
        enabled = body.get("enabled") is not False
        if enabled and (not title or not text):
            return fail(400, "invalidEntry", "Cần tiêu đề và nội dung")
        if len(title) > 120 or len(text) > 2000:
            return fail(400, "entryTooLong", "Tiêu đề tối đa 120 ký tự, nội dung tối đa 2000 ký tự")
        raw_keywords = body.get("keywords") or []
        if not isinstance(raw_keywords, list):
            return fail(400, "invalidKeywords", "Từ khóa phải là danh sách")
        if db is None:
            return fail(503, "firestoreUnavailable", "Firestore chưa sẵn sàng")
        keywords = [str(k).strip()[:60] for k in raw_keywords if str(k).strip()][:20]
        actor = getattr(request, "_uid", None)
        db.collection(knowledge.COLLECTION).document(entry_id).set({
            "title": title, "body": text, "keywords": keywords, "enabled": enabled,
            "updatedAt": datetime.now(timezone.utc), "updatedBy": actor})
        knowledge.invalidate()
        if audit:
            audit("assistant_knowledge_update", "assistantKnowledge", entry_id, actor or "",
                  getattr(request, "_email", "") or "",
                  {"enabled": enabled, "titleLength": len(title), "bodyLength": len(text),
                   "keywords": len(keywords)})
        return jsonify({"success": True, "data": {"id": entry_id}})

    @bp.delete("/api/admin/assistant/knowledge/<entry_id>")
    @require_admin
    def delete_knowledge(entry_id):
        if not re.fullmatch(r"[a-z0-9-]{2,60}", entry_id or "") or db is None:
            return fail(400, "invalidId", "Mã mục không hợp lệ")
        db.collection(knowledge.COLLECTION).document(entry_id).delete()
        knowledge.invalidate()
        if audit:
            audit("assistant_knowledge_delete", "assistantKnowledge", entry_id,
                  getattr(request, "_uid", "") or "", getattr(request, "_email", "") or "", {})
        return jsonify({"success": True, "data": {"id": entry_id}})

    # -- Pinova Bot admin page (QA 172, GĐ5: only what is real) ----------------
    def actor_name() -> tuple[str, str, str]:
        uid, email = admin_actor()
        return uid, email, email or uid

    @bp.get("/api/admin/assistant/overview")
    @require_admin
    def admin_overview():
        from billing.features import TIERS, limit as plan_limit

        store = engine.config_store
        overview = store.get_overview()
        try:
            overview["questions"] = store.list_questions()
        except Exception:
            overview["questions"] = []
            overview["questionsUnavailable"] = True
        overview["knowledgeEntries"] = knowledge.admin_entries()
        overview["runtimeStatus"] = {
            "geminiConfigured": bool(getattr(engine.gemini, "configured", False)),
            "model": getattr(engine.gemini, "model", None),
            "botVersion": BOT_SERVER_VERSION,
            "dailyLimits": {tier: plan_limit(tier, "assistant_daily") for tier in TIERS},
            "killSwitchTtlSeconds": int(store.KILL_SWITCH_TTL),
            "versionsTtlSeconds": int(store.VERSIONS_TTL),
        }
        return jsonify({"success": True, "data": overview})

    @bp.post("/api/admin/assistant/kill-switch")
    @require_admin
    def admin_set_kill_switch():
        body = request.get_json(silent=True) or {}
        uid, email, actor = actor_name()
        try:
            ks = engine.config_store.set_kill_switch(
                mode=str(body.get("mode") or "normal"),
                reason=str(body.get("reason") or ""),
                actor=actor,
                fallback_message_vi=body.get("fallbackMessageVi"),
            )
        except ValueError as err:
            return fail(400, "invalidKillSwitch", str(err))
        except ConfigUnavailable as err:
            return fail(503, "configUnavailable", str(err), retryable=True)
        if audit:
            audit("pinova_kill_switch_change", "pinovaKillSwitch", ks["mode"], uid, email, {"reason": ks["reason"]})
        return jsonify({"success": True, "data": {
            **ks, "appliesWithinSeconds": int(engine.config_store.KILL_SWITCH_TTL)}})

    @bp.put("/api/admin/assistant/draft")
    @require_admin
    def admin_update_draft():
        body = request.get_json(silent=True) or {}
        uid, email, actor = actor_name()
        try:
            draft = engine.config_store.update_draft(body, actor=actor)
        except ValueError as err:
            return fail(400, "lintFailed", str(err))
        except ConfigUnavailable as err:
            return fail(503, "configUnavailable", str(err), retryable=True)
        if audit:
            audit("pinova_draft_update", "pinovaConfigVersion", draft["versionId"], uid, email,
                  {"releaseNote": draft.get("releaseNote", "")[:120]})
        return jsonify({"success": True, "data": draft})

    @bp.get("/api/admin/assistant/diff")
    @require_admin
    def admin_diff_versions():
        overview = engine.config_store.get_overview()
        base_id = request.args.get("base") or overview["activeVersionId"]
        target_id = request.args.get("target") or overview["draftVersionId"]
        return jsonify({"success": True, "data": engine.config_store.diff_versions(base_id, target_id)})

    @bp.post("/api/admin/assistant/playground")
    @require_admin
    def admin_playground():
        body = request.get_json(silent=True) or {}
        message = str(body.get("message") or "").strip()
        if not message:
            return fail(400, "emptyMessage", "Nhập câu muốn thử")
        if not getattr(engine.gemini, "configured", False):
            return fail(503, "geminiNotConfigured", "Máy chủ chưa cấu hình Gemini nên chưa thử được.")
        ctx = body.get("context") if isinstance(body.get("context"), dict) else {}
        try:
            # Always a made-up account: the Playground never reads or
            # changes a real owner's data (dry run, nothing remembered).
            out = playground_turn(
                engine=engine,
                uid="playground-demo",
                message=message,
                context={**ctx, "uid": "playground-demo"},
                version_id=body.get("versionId") or None,
                compare_version_id=body.get("compareVersionId") or None,
            )
        except GeminiUnavailable:
            return fail(503, "ASSISTANT_UNAVAILABLE", "Gemini tạm thời không phản hồi, thử lại sau.", retryable=True)
        return jsonify({"success": True, "data": out})

    @bp.post("/api/admin/assistant/questions/<question_id>/review")
    @require_admin
    def admin_review_question(question_id):
        body = request.get_json(silent=True) or {}
        uid, email, actor = actor_name()
        decision = str(body.get("decision") or "")
        try:
            updated = engine.config_store.review_question(
                question_id, decision=decision, note=str(body.get("note") or ""), actor=actor)
        except ValueError as err:
            return fail(400, "invalidDecision", str(err))
        except ConfigUnavailable as err:
            return fail(503, "configUnavailable", str(err), retryable=True)
        if not updated:
            return fail(404, "notFound", "Không tìm thấy câu hỏi này")
        if audit:
            audit("pinova_question_review", "assistantGeneralQuestions", question_id, uid, email,
                  {"decision": decision})
        return jsonify({"success": True, "data": updated})

    @bp.post("/api/admin/assistant/publish")
    @require_admin
    def admin_publish():
        body = request.get_json(silent=True) or {}
        uid, email, actor = actor_name()
        try:
            result = engine.config_store.publish_draft(actor=actor, release_note=body.get("releaseNote"))
        except ValueError as err:
            return fail(400, "publishBlocked", str(err))
        except ConfigUnavailable as err:
            return fail(503, "configUnavailable", str(err), retryable=True)
        if audit:
            audit("pinova_publish_version", "pinovaConfigVersion", result["activeVersionId"], uid, email,
                  {"previousVersionId": result.get("previousVersionId")})
        return jsonify({"success": True, "data": {
            **result, "appliesWithinSeconds": int(engine.config_store.VERSIONS_TTL)}})

    @bp.post("/api/admin/assistant/rollback")
    @require_admin
    def admin_rollback():
        body = request.get_json(silent=True) or {}
        uid, email, actor = actor_name()
        try:
            result = engine.config_store.rollback(
                reason=str(body.get("reason") or ""), actor=actor,
                target_version_id=body.get("targetVersionId") or None)
        except ValueError as err:
            return fail(400, "rollbackFailed", str(err))
        except ConfigUnavailable as err:
            return fail(503, "configUnavailable", str(err), retryable=True)
        if audit:
            audit("pinova_rollback", "pinovaConfigVersion", result["activeVersionId"], uid, email,
                  {"previousVersionId": result.get("previousVersionId"), "reason": result["rollbackReason"]})
        return jsonify({"success": True, "data": {
            **result, "appliesWithinSeconds": int(engine.config_store.VERSIONS_TTL)}})

    return bp
