"""QA 171: the manual (Theo giờ) start gives the plug as many readbacks as the
target start: a real start was declared `timerNotArmed` after four reads
(about 5 s) while the plug was still switching."""
from __future__ import annotations

import unittest

from shelly.models import DeviceStatus
from shelly.providers import FakeShellyProvider
from shelly.repositories import SmartChargeRepository
from shelly.service import ON_READBACK_ATTEMPTS, SmartChargeError, SmartChargeService


class LaggingProvider(FakeShellyProvider):
    """Shows relay on with a timer only from the `armed_from`-th read after ON."""

    def __init__(self, armed_from):
        super().__init__()
        self.armed_from = armed_from
        self.on_sent = 0
        self.reads_after_on = 0
        self.reads_before_off = None
        self.off_calls = 0

    def turn_on_with_timer(self, binding, duration_seconds):
        self.on_sent += 1
        super().turn_on_with_timer(binding, duration_seconds)

    def get_status(self, binding):
        if self.on_sent and not self.off_calls:
            self.reads_after_on += 1
            if self.reads_after_on < self.armed_from:
                return DeviceStatus(online=True, relay=False, timer_remaining=0,
                                    power_w=0.0, device_id=binding.device_id)
        return super().get_status(binding)

    def turn_off(self, binding):
        if self.reads_before_off is None:
            self.reads_before_off = self.reads_after_on
        self.off_calls += 1
        super().turn_off(binding)


def predictor(_payload):
    return {"predictedDurationSeconds": 1800, "predictedMinutes": 30,
            "modelSource": "ai_model", "modelVersion": "t", "runtimeHealth": "loaded",
            "confidence": 88, "aiChargeEligible": True}


class OnReadbackTests(unittest.TestCase):
    def build(self, armed_from):
        repo = SmartChargeRepository()
        repo.claim_worker_lease("qa-worker")
        repo.publish_worker_heartbeat("qa-worker", healthy=True)
        provider = LaggingProvider(armed_from)
        service = SmartChargeService(repo, provider, predictor, sleeper=lambda _: None)
        repo.save_binding("user-a", provider.list_devices("user-a")[0])
        repo.register_vehicle_owner("user-a", "VF-001")
        return service, provider

    def test_the_constant_is_ten(self):
        self.assertEqual(ON_READBACK_ATTEMPTS, 10)

    def test_a_late_timer_is_accepted_without_a_second_on_or_an_off(self):
        service, provider = self.build(armed_from=7)
        session = service.manual_on("user-a", 600, "late-key")
        self.assertTrue(session.timer_verified)
        self.assertEqual(provider.on_sent, 1)
        self.assertEqual(provider.off_calls, 0)

    def test_a_timer_that_never_shows_fails_after_ten_reads_and_sends_off_once(self):
        service, provider = self.build(armed_from=10**6)
        with self.assertRaises(SmartChargeError) as caught:
            service.manual_on("user-a", 600, "never-key")
        self.assertEqual(caught.exception.code, "timerNotArmed")
        self.assertEqual(provider.reads_before_off, ON_READBACK_ATTEMPTS)
        self.assertEqual(provider.on_sent, 1)
        self.assertEqual(provider.off_calls, 1)


if __name__ == "__main__":
    unittest.main()
