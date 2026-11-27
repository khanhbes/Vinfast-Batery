"""HTTP surface for the dashboard image reader (QA 135)."""
from __future__ import annotations

from flask import Blueprint, jsonify, request

from assistant.gemini import GeminiUnavailable

from .reader import ScanError, decode_image


def create_scan_blueprint(*, reader, quota, auth_resolver, detector_getter=None):
    bp = Blueprint("scan", __name__)

    def fail(status, code, message, retryable=False):
        return jsonify({"success": False, "code": code, "userMessage": message, "retryable": retryable,
                        "error": {"code": code, "message": message, "userMessage": message}}), status

    @bp.post("/api/scan/dashboard")
    def read_dashboard():
        uid, _email, _role = auth_resolver()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        detector = None
        if detector_getter is not None:
            try:
                detector = detector_getter()
            except Exception:
                detector = None
        if not reader.configured and detector is None:
            return fail(503, "scanAiUnavailable", "Chưa bật đọc ảnh bằng AI.")
        body = request.get_json(silent=True) or {}
        try:
            image, mime = decode_image(body.get("image"), body.get("mimeType"))
        except ScanError as error:
            return fail(error.status, error.code, error.message)
        last = body.get("lastOdoKm")
        try:
            last = float(last) if last not in (None, "") else None
        except (TypeError, ValueError):
            last = None
        if detector is not None:
            # The owner's detector first (no quota, nothing sent out); the
            # image model only when it read neither % nor ODO.
            try:
                found = detector.read(image, last)
            except Exception:
                found = None
            if found is not None and (found.get("soc") is not None or found.get("odoKm") is not None):
                return jsonify({"success": True, "data": {
                    "soc": found.get("soc"), "odoKm": found.get("odoKm"), "tempC": found.get("tempC"),
                    "confidence": found.get("confidence"), "source": "detector", "model": found.get("model"),
                }})
            if not reader.configured:
                return jsonify({"success": True, "data": {
                    "soc": None, "odoKm": None, "tempC": None, "confidence": 0.0,
                    "source": "detector", "model": found.get("model") if found else None,
                }})
        allowed, remaining = quota.take(uid)
        if not allowed:
            return fail(429, "scanAiQuota", "Đã dùng hết lượt đọc ảnh bằng AI hôm nay.")
        try:
            result = reader.read(image, mime, last)
        except GeminiUnavailable:
            quota.refund(uid)
            return fail(503, "scanAiUnavailable", "Đọc ảnh bằng AI tạm thời không phản hồi.", retryable=True)
        except Exception:
            quota.refund(uid)
            return fail(503, "scanAiUnavailable", "Đọc ảnh bằng AI tạm thời không phản hồi.", retryable=True)
        # Nothing about the image is kept; only the count for the daily limit.
        return jsonify({"success": True, "data": {**result, "source": "gemini", "remainingToday": remaining}})

    return bp
