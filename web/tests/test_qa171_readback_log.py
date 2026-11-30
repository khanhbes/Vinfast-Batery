"""QA 171: a readback that is not accepted leaves one console line, so a
failed start can be told apart (Cloud status lagging vs the plug never
switching). Control flow of `_read_until` is unchanged."""
from __future__ import annotations

from types import SimpleNamespace

import pytest

from shelly.providers import ProviderError
from shelly.service import SmartChargeService


class _Provider:
    def __init__(self, items):
        self.items = list(items)

    def get_status(self, binding):
        item = self.items.pop(0)
        if isinstance(item, Exception):
            raise item
        return item


def _service(items):
    service = SmartChargeService.__new__(SmartChargeService)
    service.provider = _Provider(items)
    service.sleep = lambda seconds: None
    return service


def test_rejected_reads_are_logged_and_none_is_returned(capsys):
    status = SimpleNamespace(relay=True, timer_remaining=0, power_w=3.2)
    service = _service([status] * 4)
    assert service._read_until(None, lambda s: False, 4) is None
    lines = [l for l in capsys.readouterr().out.splitlines() if l.startswith("[shelly-readback]")]
    assert len(lines) == 4
    assert lines[0] == "[shelly-readback] attempt=1/4 relay=True timer=0 power=3.2"
    assert lines[3].startswith("[shelly-readback] attempt=4/4 ")


def test_an_accepted_first_read_logs_nothing(capsys):
    status = SimpleNamespace(relay=True, timer_remaining=600, power_w=0)
    service = _service([status])
    assert service._read_until(None, lambda s: True, 4) is status
    assert "[shelly-readback]" not in capsys.readouterr().out


def test_a_retried_transient_error_is_logged(capsys):
    from shelly.service import TRANSIENT_READ_CODES

    code = sorted(TRANSIENT_READ_CODES)[0]
    status = SimpleNamespace(relay=True, timer_remaining=600, power_w=0)
    service = _service([ProviderError(code, "x"), status])
    assert service._read_until(None, lambda s: True, 4) is status
    assert f"[shelly-readback] attempt=1/4 error={code}" in capsys.readouterr().out


def test_a_status_without_the_fields_does_not_raise(capsys):
    service = _service([object(), object()])
    assert service._read_until(None, lambda s: False, 2) is None
    out = capsys.readouterr().out
    assert "relay=None timer=None power=None" in out
