"""Versions of the dashboard detector (owner's YOLO26-s): upload, activate, serve.

The owner exports on the laptop (`tools/publish_dashboard_model.ps1`): one
ONNX for the server, one TFLite for the phone, a manifest with their
checksums and the bench result. Each upload is a candidate; the owner tries
it on the web dashboard and activates it; phones download the active TFLite
and the server reads with the active ONNX. A version that did not pass the
bench is never activated (QA 156 gate).

Files live in a private Blob container (`SCAN_MODEL_CONTAINER`, default
`scan-models`, in the `VEHICLE_MEDIA_ACCOUNT` account); phones get them
through the API, signed in. Versions: Firestore `scanModels/{version}`, the
active one in `scanModelState/dashboard` (Admin SDK only, no rules).
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import threading
import time
from datetime import datetime, timezone
from typing import Callable, Protocol

from .detector import CLASSES

# What the model was benched on: grey frames (the scanner's default) or
# colour. The export writes it; the phone feeds the model that input.
INPUTS = ("gray", "rgb")
KINDS = {"onnx": ("model.onnx", "application/octet-stream"),
         "tflite": ("model.tflite", "application/octet-stream")}
MAX_FILE_BYTES = 80 * 1024 * 1024
VERSION_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{2,63}$")
STATE_COLLECTION = "scanModelState"
STATE_DOC = "dashboard"
VERSIONS = "scanModels"
ACTIVE_TTL_S = 60.0
IDLE_UNLOAD_S = 15 * 60  # the ONNX model leaves memory after this idle time


class RegistryError(RuntimeError):
    def __init__(self, code: str, message: str, status: int = 400):
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status


# ─────────────────────────────── File stores ───────────────────────────────


class ModelStore(Protocol):
    def put(self, path: str, data: bytes, content_type: str) -> None: ...

    def get(self, path: str) -> bytes: ...


class AzureBlobModelStore:
    """Private container; the API reads and writes with its managed identity."""

    def __init__(self, account: str, container: str, client_id: str | None = None):
        if not re.fullmatch(r"[a-z0-9]{3,24}", account):
            raise ValueError("Invalid storage account name")
        if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{1,61}[a-z0-9])", container):
            raise ValueError("Invalid container name")
        self.account, self.container, self.client_id = account, container, client_id
        self._client = None

    def _container(self):
        if self._client is None:
            from azure.identity import DefaultAzureCredential, ManagedIdentityCredential
            from azure.storage.blob import BlobServiceClient

            credential = (ManagedIdentityCredential(client_id=self.client_id) if self.client_id
                          else DefaultAzureCredential(exclude_interactive_browser_credential=True))
            service = BlobServiceClient(f"https://{self.account}.blob.core.windows.net", credential=credential)
            self._client = service.get_container_client(self.container)
        return self._client

    def put(self, path: str, data: bytes, content_type: str) -> None:
        from azure.storage.blob import ContentSettings

        self._container().upload_blob(name=path, data=data, overwrite=False,
                                      content_settings=ContentSettings(content_type=content_type))

    def get(self, path: str) -> bytes:
        return self._container().download_blob(path).readall()


class LocalModelStore:
    """Development: files under a local folder."""

    def __init__(self, root: str):
        self.root = root

    def _path(self, path: str) -> str:
        full = os.path.abspath(os.path.join(self.root, path))
        if not full.startswith(os.path.abspath(self.root) + os.sep):
            raise ValueError("path outside the store")
        return full

    def put(self, path: str, data: bytes, content_type: str) -> None:
        full = self._path(path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "xb") as fh:
            fh.write(data)

    def get(self, path: str) -> bytes:
        with open(self._path(path), "rb") as fh:
            return fh.read()


def configured_model_store() -> ModelStore | None:
    account = os.environ.get("VEHICLE_MEDIA_ACCOUNT", "").strip()
    if account:
        return AzureBlobModelStore(account, os.environ.get("SCAN_MODEL_CONTAINER", "scan-models").strip()
                                   or "scan-models", os.environ.get("AZURE_CLIENT_ID", "").strip() or None)
    local = os.environ.get("SCAN_MODEL_DIR", "").strip()
    return LocalModelStore(local) if local else None


# ─────────────────────────────── Registry ───────────────────────────────


def _now() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _bench_passed(manifest: dict, kind: str) -> bool:
    bench = (manifest.get("bench") or {}).get(kind) or {}
    return bench.get("passed") is True


def public_view(doc: dict) -> dict:
    """A version as the admin page shows it."""
    keys = ("version", "status", "imgsz", "input", "classes", "files", "bench", "note", "uploadedAt",
            "uploadedBy", "activatedAt", "source")
    return {k: doc.get(k) for k in keys if k in doc}


class ScanModelRegistry:
    def __init__(self, db_getter: Callable[[], object], store: ModelStore | None,
                 clock: Callable[[], float] = time.monotonic):
        self._db = db_getter
        self.store = store
        self._clock = clock
        self._lock = threading.Lock()
        self._active: tuple[float, dict | None] | None = None
        self._files: dict[tuple[str, str], bytes] = {}
        self._detector = None

    # ── helpers ──
    def _client(self):
        db = self._db()
        if db is None or self.store is None:
            raise RegistryError("scanModelsUnavailable", "Chưa cấu hình kho mô hình.", 503)
        return db

    def _forget(self):
        with self._lock:
            self._active = None

    # ── upload ──
    def upload(self, manifest: dict, files: dict[str, bytes], actor: str) -> dict:
        db = self._client()
        version = str(manifest.get("version") or "")
        if not VERSION_RE.match(version):
            raise RegistryError("badVersion", "Tên phiên bản không hợp lệ.")
        if list(manifest.get("classes") or []) != list(CLASSES):
            raise RegistryError("badClasses", "Danh sách nhãn không khớp 19 nhãn của bộ đọc.")
        try:
            imgsz = int(manifest.get("imgsz"))
        except (TypeError, ValueError):
            imgsz = 0
        if not 160 <= imgsz <= 1280:
            raise RegistryError("badImgsz", "Kích thước ảnh vào không hợp lệ.")
        input_kind = str(manifest.get("input") or "gray")
        if input_kind not in INPUTS:
            raise RegistryError("badInput", "Kiểu ảnh vào phải là gray hoặc rgb.")
        declared = manifest.get("files") or {}
        info = {}
        for kind in KINDS:
            data = files.get(kind)
            if not data:
                raise RegistryError("missingFile", f"Thiếu file {kind}.")
            if len(data) > MAX_FILE_BYTES:
                raise RegistryError("fileTooLarge", f"File {kind} quá lớn.", 413)
            digest = hashlib.sha256(data).hexdigest()
            if (declared.get(kind) or {}).get("sha256") != digest:
                raise RegistryError("checksumMismatch", f"Mã kiểm tra của file {kind} không khớp.")
            info[kind] = {"sha256": digest, "bytes": len(data)}
        ref = db.collection(VERSIONS).document(version)
        if ref.get().exists:
            raise RegistryError("versionExists", "Phiên bản này đã có.", 409)
        for kind, (name, ctype) in KINDS.items():
            self.store.put(f"dashboard/{version}/{name}", files[kind], ctype)
        clean = {**manifest, "files": info}
        self.store.put(f"dashboard/{version}/manifest.json",
                       json.dumps(clean, ensure_ascii=False, indent=1).encode("utf-8"), "application/json")
        doc = {
            "version": version, "status": "candidate", "imgsz": imgsz, "input": input_kind,
            "classes": list(CLASSES),
            "files": info, "bench": manifest.get("bench") or {}, "note": str(manifest.get("note") or "")[:500],
            "source": manifest.get("source") or {}, "uploadedAt": _now(), "uploadedBy": actor,
        }
        ref.set(doc)
        return doc

    # ── list / state ──
    def list(self, limit: int = 50) -> list[dict]:
        db = self._client()
        query = db.collection(VERSIONS).order_by("uploadedAt", direction="DESCENDING").limit(limit)
        return [s.to_dict() for s in query.stream()]

    def state(self) -> dict:
        snap = self._client().collection(STATE_COLLECTION).document(STATE_DOC).get()
        return (snap.to_dict() or {}) if snap.exists else {}

    def version(self, version: str) -> dict | None:
        snap = self._client().collection(VERSIONS).document(version).get()
        return snap.to_dict() if snap.exists else None

    def active(self) -> dict | None:
        """The active version (cached a minute: every replica follows within 60 s)."""
        with self._lock:
            cached = self._active
        if cached is not None and self._clock() - cached[0] < ACTIVE_TTL_S:
            return cached[1]
        try:
            name = self.state().get("active")
            doc = self.version(name) if name else None
        except RegistryError:
            doc = None
        with self._lock:
            self._active = (self._clock(), doc)
        return doc

    def activate(self, version: str, actor: str) -> dict:
        db = self._client()
        doc = self.version(version)
        if doc is None:
            raise RegistryError("versionNotFound", "Không có phiên bản này.", 404)
        if not (_bench_passed(doc, "onnx") and _bench_passed(doc, "tflite")):
            raise RegistryError("benchNotPassed", "Phiên bản này chưa đạt bài đo nên không kích hoạt được.", 409)
        state = self.state()
        previous = state.get("active")
        if previous == version:
            return doc
        now = _now()
        batch = db.batch()
        if previous:
            batch.set(db.collection(VERSIONS).document(previous), {"status": "retired"}, merge=True)
        batch.set(db.collection(VERSIONS).document(version), {"status": "active", "activatedAt": now}, merge=True)
        batch.set(db.collection(STATE_COLLECTION).document(STATE_DOC),
                  {"active": version, "previous": previous, "updatedAt": now, "updatedBy": actor})
        batch.commit()
        self._forget()
        return {**doc, "status": "active", "activatedAt": now}

    def rollback(self, actor: str) -> dict:
        previous = self.state().get("previous")
        if not previous:
            raise RegistryError("noPrevious", "Không có phiên bản trước để quay lại.", 409)
        return self.activate(previous, actor)

    # ── files / detector ──
    def file(self, version: str, kind: str) -> bytes:
        if kind not in KINDS:
            raise RegistryError("badKind", "Loại file không hợp lệ.", 404)
        key = (version, kind)
        with self._lock:
            data = self._files.get(key)
        if data is None:
            self._client()
            data = self.store.get(f"dashboard/{version}/{KINDS[kind][0]}")
            with self._lock:
                # Keep only the newest two versions in memory.
                if len(self._files) >= 4:
                    self._files.pop(next(iter(self._files)))
                self._files[key] = data
        return data

    def detector(self, version: str | None = None):
        """The ONNX detector of [version] (default: active), loaded once."""
        doc = self.version(version) if version else self.active()
        if doc is None:
            return None
        now = self._clock()
        with self._lock:
            current = self._detector
            self._used_at = now
        if current is not None and current.version == doc["version"]:
            return current
        from .detector import OnnxDashboardDetector

        data = self.file(doc["version"], "onnx")
        detector = OnnxDashboardDetector(data, imgsz=int(doc.get("imgsz") or 640), version=doc["version"])
        with self._lock:
            self._detector = detector
            # The session holds the model; the bytes are not kept twice.
            self._files.pop((doc["version"], "onnx"), None)
        self._schedule_unload()
        return detector

    def _schedule_unload(self):
        """Drop the ONNX session after IDLE_UNLOAD_S without a read."""
        def check():
            with self._lock:
                self._unload_timer = None
                idle = self._clock() - getattr(self, "_used_at", 0.0)
                if self._detector is None:
                    return
                if idle >= IDLE_UNLOAD_S:
                    self._detector = None
                    return
            self._schedule_unload()

        with self._lock:
            if getattr(self, "_unload_timer", None) is not None:
                return
            timer = threading.Timer(IDLE_UNLOAD_S / 3, check)
            timer.daemon = True
            self._unload_timer = timer
        timer.start()
