"""Dashboard detector versions: upload checks, activation gate, phones' access,
and the scan route reading with the detector before the image model."""
import functools
import hashlib
import json

import pytest
from flask import Flask, request

from scan.detector import CLASSES
from scan.model_registry import RegistryError, ScanModelRegistry
from scan.model_routes import create_scan_model_blueprint
from scan.model_stats import ScanModelStats
from scan.routes import create_scan_blueprint


# ── fakes ──
class _Snap:
    def __init__(self, data):
        self._data = data
        self.exists = data is not None

    def to_dict(self):
        return dict(self._data) if self._data is not None else None


class _Doc:
    def __init__(self, db, path):
        self.db, self.path = db, path

    def get(self):
        return _Snap(self.db.data.get(self.path))

    def set(self, data, merge=False):
        old = self.db.data.get(self.path) if merge else None
        new = dict(old or {})
        for key, value in data.items():
            new[key] = (new.get(key) or 0) + value.n if isinstance(value, _Inc) else value
        self.db.data[self.path] = new


class _Inc:
    def __init__(self, n):
        self.n = n


class _Query:
    def __init__(self, db, name, field=None, desc=False, n=None):
        self.db, self.name, self.field, self.desc, self.n = db, name, field, desc, n

    def order_by(self, field, direction="ASCENDING"):
        return _Query(self.db, self.name, field, direction == "DESCENDING", self.n)

    def limit(self, n):
        return _Query(self.db, self.name, self.field, self.desc, n)

    def stream(self):
        rows = [v for k, v in self.db.data.items() if k.startswith(self.name + "/")]
        if self.field:
            rows.sort(key=lambda r: r.get(self.field) or "", reverse=self.desc)
        return [_Snap(r) for r in rows[: self.n]]


class _Col(_Query):
    def document(self, doc_id):
        return _Doc(self.db, f"{self.name}/{doc_id}")


class _Batch:
    def __init__(self):
        self.ops = []

    def set(self, ref, data, merge=False):
        self.ops.append((ref, data, merge))

    def commit(self):
        for ref, data, merge in self.ops:
            ref.set(data, merge=merge)


class FakeDb:
    def __init__(self):
        self.data = {}

    def collection(self, name):
        return _Col(self, name)

    def batch(self):
        return _Batch()


class MemoryStore:
    def __init__(self):
        self.files = {}

    def put(self, path, data, content_type):
        assert path not in self.files
        self.files[path] = data

    def get(self, path):
        return self.files[path]


def _manifest(version, onnx=b"onnx-bytes", tflite=b"tflite-bytes", passed=True):
    return {
        "version": version, "classes": list(CLASSES), "imgsz": 640, "note": "test",
        "files": {"onnx": {"sha256": hashlib.sha256(onnx).hexdigest()},
                  "tflite": {"sha256": hashlib.sha256(tflite).hexdigest()}},
        "bench": {"onnx": {"passed": passed}, "tflite": {"passed": passed}},
    }


FILES = {"onnx": b"onnx-bytes", "tflite": b"tflite-bytes"}


@pytest.fixture
def registry():
    return ScanModelRegistry(lambda: FakeDb_instance, MemoryStore())


FakeDb_instance = None


@pytest.fixture(autouse=True)
def _db():
    global FakeDb_instance
    FakeDb_instance = FakeDb()
    yield


def test_upload_checks_and_stores(registry):
    doc = registry.upload(_manifest("v-one"), FILES, "owner@test")
    assert doc["status"] == "candidate"
    assert registry.store.files["dashboard/v-one/model.tflite"] == b"tflite-bytes"
    with pytest.raises(RegistryError) as dup:
        registry.upload(_manifest("v-one"), FILES, "owner@test")
    assert dup.value.code == "versionExists"
    bad = _manifest("v-two")
    bad["files"]["tflite"]["sha256"] = "0" * 64
    with pytest.raises(RegistryError) as sha:
        registry.upload(bad, FILES, "owner@test")
    assert sha.value.code == "checksumMismatch"
    wrong = _manifest("v-three")
    wrong["classes"] = list(CLASSES)[::-1]
    with pytest.raises(RegistryError) as classes:
        registry.upload(wrong, FILES, "owner@test")
    assert classes.value.code == "badClasses"
    odd = _manifest("v-four")
    odd["input"] = "bgr"
    with pytest.raises(RegistryError) as kind:
        registry.upload(odd, FILES, "owner@test")
    assert kind.value.code == "badInput"
    assert not any(p.startswith("dashboard/v-two") or p.startswith("dashboard/v-three")
                   for p in registry.store.files)


def test_activation_needs_the_bench_and_rolls_back(registry):
    registry.upload(_manifest("v-fail", passed=False), FILES, "o")
    with pytest.raises(RegistryError) as gate:
        registry.activate("v-fail", "o")
    assert gate.value.code == "benchNotPassed"
    registry.upload(_manifest("v-a"), FILES, "o")
    registry.upload(_manifest("v-b"), FILES, "o")
    registry.activate("v-a", "o")
    registry.activate("v-b", "o")
    assert registry.state() == {**registry.state(), "active": "v-b", "previous": "v-a"}
    assert registry.version("v-a")["status"] == "retired"
    registry.rollback("o")
    assert registry.state()["active"] == "v-a"
    assert registry.version("v-b")["status"] == "retired"


def _app(registry, role="user", reader=None, quota=None, stats=None):
    app = Flask(__name__)
    audits = []

    def auth():
        return ("u1", "u1@test", role)

    def require_admin(f):
        @functools.wraps(f)
        def wrapped(*a, **k):
            if role != "admin":
                return {"code": "forbidden"}, 403
            request._uid, request._email = "admin", "admin@test"
            return f(*a, **k)
        return wrapped

    app.register_blueprint(create_scan_model_blueprint(
        registry=registry, auth_resolver=auth, require_admin=require_admin,
        audit=lambda *args: audits.append(args), stats=stats))
    if reader is not None:
        app.register_blueprint(create_scan_blueprint(
            reader=reader, quota=quota, auth_resolver=auth, detector_getter=registry.detector))
    return app, audits


def test_phones_get_the_active_version_only(registry):
    app, _ = _app(registry)
    client = app.test_client()
    assert client.get("/api/scan/model").status_code == 204
    registry.upload(_manifest("v-a"), FILES, "o")
    registry.upload(_manifest("v-cand"), FILES, "o")
    registry.activate("v-a", "o")
    body = client.get("/api/scan/model").get_json()["data"]
    assert body["version"] == "v-a"
    assert body["input"] == "gray"
    assert body["sha256"] == hashlib.sha256(b"tflite-bytes").hexdigest()
    got = client.get(body["path"])
    assert got.status_code == 200 and got.data == b"tflite-bytes"
    assert client.get(body["path"], headers={"If-None-Match": f'"{body["sha256"]}"'}).status_code == 304
    # A candidate is not served to phones.
    assert client.get("/api/scan/model/v-cand/tflite").status_code == 404
    # Admin pages need the admin role.
    assert client.get("/api/admin/scan-models").status_code == 403


def test_admin_upload_and_activate_over_http(registry):
    app, audits = _app(registry, role="admin")
    client = app.test_client()
    import io

    response = client.post("/api/admin/scan-models", data={
        "manifest": json.dumps(_manifest("v-web")),
        "onnx": (io.BytesIO(FILES["onnx"]), "model.onnx"),
        "tflite": (io.BytesIO(FILES["tflite"]), "model.tflite"),
    }, content_type="multipart/form-data")
    assert response.status_code == 201, response.get_json()
    assert client.post("/api/admin/scan-models/v-web/activate").status_code == 200
    listing = client.get("/api/admin/scan-models").get_json()["data"]
    assert listing["state"]["active"] == "v-web"
    assert [a[0] for a in audits] == ["scan_model_upload", "scan_model_activate"]


class _Reader:
    configured = True

    def __init__(self):
        self.calls = 0

    def read(self, image, mime, last):
        self.calls += 1
        return {"soc": 50, "odoKm": 1000.0, "confidence": 0.9}


class _Quota:
    def __init__(self):
        self.taken = 0

    def take(self, uid):
        self.taken += 1
        return True, 4

    def refund(self, uid):
        self.taken -= 1


class _Detector:
    version = "v-a"

    def __init__(self, result):
        self.result = result

    def read(self, image, last):
        return {**self.result, "model": "v-a"}


PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="


def test_scan_reads_with_the_detector_first(registry, monkeypatch):
    reader, quota = _Reader(), _Quota()
    monkeypatch.setattr(registry, "detector", lambda version=None: _Detector(
        {"soc": 68, "odoKm": 4818, "tempC": 31, "confidence": 0.9}))
    app, _ = _app(registry, reader=reader, quota=quota)
    body = app.test_client().post("/api/scan/dashboard", json={"image": PNG}).get_json()
    assert body["data"]["source"] == "detector"
    assert (body["data"]["soc"], body["data"]["odoKm"], body["data"]["tempC"]) == (68, 4818, 31)
    assert reader.calls == 0 and quota.taken == 0


def test_scan_falls_back_to_the_image_model(registry, monkeypatch):
    reader, quota = _Reader(), _Quota()
    monkeypatch.setattr(registry, "detector", lambda version=None: _Detector(
        {"soc": None, "odoKm": None, "tempC": None, "confidence": 0.0}))
    app, _ = _app(registry, reader=reader, quota=quota)
    body = app.test_client().post("/api/scan/dashboard", json={"image": PNG}).get_json()
    assert body["data"]["source"] == "gemini" and reader.calls == 1 and quota.taken == 1


def test_idle_detector_leaves_memory(registry, monkeypatch):
    import scan.model_registry as mr

    clock = [0.0]
    registry._clock = lambda: clock[0]
    timers = []

    class _Timer:
        def __init__(self, delay, fn):
            self.fn = fn
            timers.append(self)
            self.daemon = True

        def start(self):
            pass

    monkeypatch.setattr(mr.threading, "Timer", _Timer)
    registry._detector = object()
    registry._used_at = 0.0
    registry._schedule_unload()
    clock[0] = mr.IDLE_UNLOAD_S / 2
    timers[-1].fn()          # not idle long enough: checks again later
    assert registry._detector is not None and len(timers) == 2
    clock[0] = mr.IDLE_UNLOAD_S + 1
    timers[-1].fn()
    assert registry._detector is None


def test_scan_stats_count_numbers_only(registry):
    stats = ScanModelStats(lambda: FakeDb_instance, increment=_Inc)
    app, _ = _app(registry, role="admin", stats=stats)
    client = app.test_client()
    for lock in (1800, 2200):
        assert client.post("/api/scan/stats", json={
            "model": "v-a", "result": "locked", "frames": 10, "yoloFrames": 9, "trackedFrames": 6,
            "msSum": 3000, "lockMs": lock, "ai": False}).status_code == 200
    client.post("/api/scan/stats", json={"model": "v-a", "result": "closed", "frames": 4, "msSum": 999999})
    client.post("/api/scan/stats", json={"model": "v-a", "kind": "label", "socScanned": True,
                                         "socChanged": True, "odoScanned": True, "odoChanged": False})
    client.post("/api/scan/stats", json={"model": "v-a", "result": "bogus"})
    doc = FakeDb_instance.data["scanModelStats/v-a"]
    assert doc["scans"] == 3 and doc["msSum"] == 6000 + 600000  # capped
    usage = client.get("/api/admin/scan-models").get_json()["data"]["stats"]["v-a"]
    assert usage["lockMsAvg"] == 2000
    assert usage["detectorShare"] == round(18 / 24, 4)
    assert usage["socFixedShare"] == 1.0 and usage["odoFixedShare"] == 0.0
    assert usage["results"]["closed"] == 1
    # Nothing that identifies the owner or the reading is stored.
    assert not {"uid", "soc", "odoKm", "image"} & set(doc)

