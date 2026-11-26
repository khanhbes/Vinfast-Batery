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


def _timed(call):
    started = time.perf_counter()
    value = call()
    return value, time.perf_counter() - started


def test_status_reads_run_together():
    service = _service()
    status, seconds = _timed(lambda: service.learning_status("owner", "car"))
    assert status["vehicleId"] == "car" and "charge" in status and "trip" in status
    # Vehicle, profile, charges and rides together; the charges are read
    # once for the gauge trust and km/% (no trained trip model here).
    assert service.repository.history_reads == 1
    assert seconds < DELAY * 2.5, seconds


def test_health_reads_run_together():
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
