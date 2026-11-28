"""HTTP surface of the dashboard detector versions (phones and the admin page)."""
from __future__ import annotations

import json

from flask import Blueprint, Response, jsonify, request

from .model_registry import KINDS, RegistryError, public_view
from .reader import ScanError, decode_image

PREDICT_MAX_BYTES = 8 * 1024 * 1024


def create_scan_model_blueprint(*, registry, auth_resolver, require_admin, audit, stats=None):
    bp = Blueprint("scan_models", __name__)

    def fail(status, code, message):
        return jsonify({"success": False, "code": code, "userMessage": message,
                        "error": {"code": code, "message": message, "userMessage": message}}), status

    def registry_fail(error: RegistryError):
        return fail(error.status, error.code, error.message)

    # ── phones ──
    @bp.get("/api/scan/model")
    def active_model():
        uid, _email, _role = auth_resolver()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        doc = registry.active()
        if doc is None:
            return Response(status=204)
        tflite = (doc.get("files") or {}).get("tflite") or {}
        return jsonify({"success": True, "data": {
            "version": doc["version"], "imgsz": doc.get("imgsz", 640), "classes": doc.get("classes"),
            "input": doc.get("input") or "gray",
            "sha256": tflite.get("sha256"), "bytes": tflite.get("bytes"),
            "path": f"/api/scan/model/{doc['version']}/tflite",
        }})

    @bp.post("/api/scan/stats")
    def scan_stats():
        """One scan's numbers (no image, no reading): see model_stats."""
        uid, _email, _role = auth_resolver()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        if stats is not None:
            try:
                stats.record(request.get_json(silent=True) or {})
            except Exception:
                pass  # a counter must never bother the scanner
        return jsonify({"success": True})

    @bp.get("/api/scan/model/<version>/<kind>")
    def model_file(version, kind):
        uid, _email, role = auth_resolver()
        if not uid:
            return fail(401, "unauthorized", "Cần đăng nhập")
        if kind not in KINDS:
            return fail(404, "notFound", "Không có file này.")
        try:
            state = registry.state()
            # Phones get the active or the previous version; candidates only the admin.
            if role != "admin" and version not in (state.get("active"), state.get("previous")):
                return fail(404, "notFound", "Không có file này.")
            doc = registry.version(version)
            if doc is None:
                return fail(404, "notFound", "Không có file này.")
            data = registry.file(version, kind)
        except RegistryError as error:
            return registry_fail(error)
        sha = ((doc.get("files") or {}).get(kind) or {}).get("sha256", "")
        if sha and request.headers.get("If-None-Match", "").strip('"') == sha:
            return Response(status=304)
        response = Response(data, mimetype="application/octet-stream")
        response.headers["ETag"] = f'"{sha}"'
        response.headers["Cache-Control"] = "private, max-age=31536000, immutable"
        response.headers["Content-Disposition"] = f'attachment; filename="{version}.{kind}"'
        return response

    # ── admin ──
    def actor():
        return getattr(request, "_uid", "") or "", getattr(request, "_email", "") or ""

    @bp.get("/api/admin/scan-models")
    @require_admin
    def list_models():
        try:
            versions = [public_view(d) for d in registry.list()]
            state = registry.state()
        except RegistryError as error:
            return registry_fail(error)
        usage = {}
        if stats is not None:
            try:
                usage = stats.all()
            except Exception:
                usage = {}
        return jsonify({"success": True, "data": {"versions": versions, "state": state, "stats": usage}})

    @bp.post("/api/admin/scan-models")
    @require_admin
    def upload_model():
        raw = request.form.get("manifest") or (request.files["manifest"].read().decode("utf-8")
                                                if "manifest" in request.files else "")
        try:
            manifest = json.loads(raw)
        except (TypeError, ValueError):
            return fail(400, "badManifest", "manifest.json không đọc được.")
        if not isinstance(manifest, dict):
            return fail(400, "badManifest", "manifest.json không đọc được.")
        files = {kind: request.files[kind].read() for kind in KINDS if kind in request.files}
        uid, email = actor()
        try:
            doc = registry.upload(manifest, files, email or uid)
        except RegistryError as error:
            return registry_fail(error)
        audit("scan_model_upload", "scanModel", doc["version"], uid, email,
              {"bench": doc.get("bench"), "files": doc.get("files")})
        return jsonify({"success": True, "data": public_view(doc)}), 201

    @bp.post("/api/admin/scan-models/<version>/activate")
    @require_admin
    def activate(version):
        uid, email = actor()
        try:
            doc = registry.activate(version, email or uid)
        except RegistryError as error:
            return registry_fail(error)
        audit("scan_model_activate", "scanModel", version, uid, email, {})
        return jsonify({"success": True, "data": public_view(doc)})

    @bp.post("/api/admin/scan-models/rollback")
    @require_admin
    def rollback():
        uid, email = actor()
        try:
            doc = registry.rollback(email or uid)
        except RegistryError as error:
            return registry_fail(error)
        audit("scan_model_rollback", "scanModel", doc["version"], uid, email, {})
        return jsonify({"success": True, "data": public_view(doc)})

    @bp.post("/api/admin/scan-models/<version>/predict")
    @require_admin
    def predict(version):
        """Try a version on one photo; nothing about the photo is kept."""
        if "image" in request.files:
            image = request.files["image"].read()
        else:
            body = request.get_json(silent=True) or {}
            try:
                image, _mime = decode_image(body.get("image"), body.get("mimeType"))
            except ScanError as error:
                return fail(error.status, error.code, error.message)
        if not image or len(image) > PREDICT_MAX_BYTES:
            return fail(400, "badImage", "Ảnh không hợp lệ.")
        last = request.form.get("lastOdoKm") or (request.get_json(silent=True) or {}).get("lastOdoKm")
        try:
            last = float(last) if last not in (None, "") else None
        except (TypeError, ValueError):
            last = None
        try:
            detector = registry.detector(version)
        except RegistryError as error:
            return registry_fail(error)
        if detector is None:
            return fail(404, "versionNotFound", "Không có phiên bản này.")
        try:
            result = detector.read(image, last)
        except Exception:
            return fail(400, "badImage", "Không đọc được ảnh này.")
        return jsonify({"success": True, "data": result})

    return bp

