"""QA 170 R-04: /api/learning/<vid>/status and /health read Firestore in
parallel (p50 4.4 s and 2.6 s in production when the reads ran one after
another), and still refuse a vehicle that is not the caller's."""
from __future__ import annotations

import time

import pytest

from shelly.providers.fake import FakeShellyProvider
from shelly.repositories import SmartChargeRepository
from shelly.service import SmartChargeError, SmartChargeService

DELAY = 0.25


class _SlowRepository(SmartChargeRepository):
    """Every read the two endpoints make waits like a Firestore round trip."""

    def vehicle_for_owner(self, uid, vehicle_id):
        time.sleep(DELAY)
        return super().vehicle_for_owner(uid, vehicle_id)

    def get_personal_profile(self, uid, vehicle_id):
        time.sleep(DELAY)
        return super().get_personal_profile(uid, vehicle_id)

    history_reads = 0

    def history(self, uid, limit=20):
        self.history_reads += 1
        time.sleep(DELAY)
        return super().history(uid, limit=limit)

    def trip_samples(self, uid, vehicle_id, limit=1000):
        time.sleep(DELAY)
        return super().trip_samples(uid, vehicle_id, limit=limit)

    def battery_readings(self, uid, vehicle_id, limit=30):
        time.sleep(DELAY)
        return super().battery_readings(uid, vehicle_id, limit=limit)


def _service():
    repo = _SlowRepository()
    repo.register_vehicle_owner("owner", "car", verified_capacity_wh=2340)
    return SmartChargeService(repo, FakeShellyProvider(), None, sleeper=lambda _: None)


def _warm():
    # The first call imports what the step marks need (Flask, once per
    # process); the timing below is about the reads, not that.
    service = _service()
    service.learning_status("owner", "car")
    service.battery_health("owner", "car")


def _timed(call):
    started = time.perf_counter()
    value = call()
    return value, time.perf_counter() - started


def test_status_reads_run_together():
    _warm()
    service = _service()
    status, seconds = _timed(lambda: service.learning_status("owner", "car"))
    assert status["vehicleId"] == "car" and "charge" in status and "trip" in status
    # Vehicle, profile, charges and rides together; the charges are read
    # once for the gauge trust and km/% (no trained trip model here).
    assert service.repository.history_reads == 1
    assert seconds < DELAY * 2.5, seconds


def test_health_reads_run_together():
    _warm()
    service = _service()
    health, seconds = _timed(lambda: service.battery_health("owner", "car"))
    assert health["vehicleId"] == "car"
    assert seconds < DELAY * 2.5, seconds


@pytest.mark.parametrize("call", ["learning_status", "battery_health"])
def test_other_owner_is_refused(call):
    service = _service()
    with pytest.raises(SmartChargeError) as error:
        getattr(service, call)("stranger", "car")
    assert error.value.code == "vehicleForbidden"


# --- QA 170 R-04 (2nd pass): the reads that still waited on each other ----

from datetime import datetime, timezone
from types import SimpleNamespace


class _Snap:
    def __init__(self, path):
        self.reference = SimpleNamespace(path=path)
        self.exists = False

    def to_dict(self):
        return None


class _Ref:
    def __init__(self, db, path):
        self.db, self.path = db, path

    def collection(self, name):
        return _Query(self.db, f"{self.path}/{name}")

    def get(self):
        self.db.trips += 1
        time.sleep(DELAY)
        return _Snap(self.path)


class _Query:
    def __init__(self, db, path):
        self.db, self.path = db, path

    def document(self, doc_id):
        return _Ref(self.db, f"{self.path}/{doc_id}")

    def where(self, *args, **kwargs):
        return self

    def order_by(self, *args, **kwargs):
        return self

    def limit(self, _):
        return self

    def stream(self):
        self.db.trips += 1
        self.db.queries.append(self.path.split("/")[-1])
        time.sleep(DELAY)
        return iter(())


class _SlowFirestore:
    """Every round trip waits like Firestore from Azure East Asia."""

    def __init__(self):
        self.trips = 0
        self.queries: list[str] = []

    def collection(self, name):
        return _Query(self, name)

    def get_all(self, refs):
        self.trips += 1
        time.sleep(DELAY)
        return [_Snap(ref.path) for ref in refs]


def test_missing_profile_is_one_round_trip():
    db = _SlowFirestore()
    repo = SmartChargeRepository(db)
    profile, seconds = _timed(lambda: repo.get_personal_profile("owner", "car"))
    assert profile is None
    assert db.trips == 1
    assert seconds < DELAY * 1.8, seconds


def test_account_without_charge_logs_reads_both_together_next_time():
    db = _SlowFirestore()
    repo = SmartChargeRepository(db)
    first, seconds_first = _timed(lambda: repo.history("owner", limit=60))
    assert first == [] and db.queries == ["ChargeLogs", "smartChargingSessions"]
    assert seconds_first >= DELAY * 1.8  # learnt: no ChargeLogs here
    second, seconds_second = _timed(lambda: repo.history("owner", limit=60))
    assert second == []
    assert sorted(db.queries[2:]) == ["ChargeLogs", "smartChargingSessions"]
    assert seconds_second < DELAY * 1.8, seconds_second


def test_account_with_charge_logs_runs_one_query():
    db = _SlowFirestore()
    repo = SmartChargeRepository(db)
    row = SimpleNamespace(session_id="s1", hidden_at=None,
                          created_at=datetime(2026, 11, 20, tzinfo=timezone.utc))
    repo._charge_log_history = lambda uid, limit: (db.queries.append("ChargeLogs") or [row])
    for _ in range(2):
        assert [item.session_id for item in repo.history("owner", limit=60)] == ["s1"]
    assert db.queries == ["ChargeLogs", "ChargeLogs"]
