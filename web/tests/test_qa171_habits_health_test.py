"""QA 171 A8: a charge that went low and then to full on a trusted gauge is a
battery test, not a deep discharge, in Thói quen sạc."""
from __future__ import annotations

from shelly.habits import charge_habits

from tests.test_qa140_habits import NOW, _session

TEST_TEXT = "lần đi xuống thấp rồi sạc đầy là bài kiểm tra pin, không tính là xả sâu."


def _charge(days_ago, start, end, trust=None, reason="battery_full"):
    session = _session(days_ago, 21, start, end, reason=reason)
    if trust is not None:
        session.gauge_trust_level = trust
    return session


def _sessions(trust):
    return [_charge(1, 11, 100, trust)] + [_charge(d, 40, 85, reason="planned_timer") for d in (3, 5, 7, 9)]


def _texts(out):
    return [c["text"] for c in out["comments"]]


def test_trusted_low_to_full_is_a_health_test_not_a_deep_discharge():
    out = charge_habits(_sessions("high"), now=NOW)
    assert out["stats"]["healthTests"] == 1
    assert out["stats"]["lowStartShare"] == 0
    assert any(f"1 {TEST_TEXT}" == t for t in _texts(out))


def test_same_charge_with_low_or_missing_trust_still_counts():
    for trust in ("low", "medium", None):
        out = charge_habits(_sessions(trust), now=NOW)
        assert out["stats"]["healthTests"] == 0
        assert out["stats"]["lowStartShare"] == 0.2
        assert not any(TEST_TEXT in t for t in _texts(out))


def test_a_low_start_that_does_not_end_full_is_not_a_health_test():
    sessions = [_charge(1, 11, 60, "high", reason="planned_timer")] + _sessions("high")[1:]
    out = charge_habits(sessions, now=NOW)
    assert out["stats"]["healthTests"] == 0
    assert out["stats"]["lowStartShare"] == 0.2


def test_lead_acid_is_unchanged():
    out = charge_habits(_sessions("high"), now=NOW, lead_acid=True)
    assert out["stats"]["healthTests"] == 0
    assert out["stats"]["lowStartShare"] == 0.2
    assert not any(TEST_TEXT in t for t in _texts(out))


def test_night_is_21_to_06_vietnam_time():
    from datetime import datetime
    from shelly.habits import NIGHT_END_HOUR, NIGHT_START_HOUR, VN, is_night

    assert (NIGHT_START_HOUR, NIGHT_END_HOUR) == (21, 6)

    def at(hour, minute):
        return datetime(2026, 11, 20, hour, minute, tzinfo=VN)

    assert not is_night(at(20, 59))
    assert is_night(at(21, 0))
    assert is_night(at(5, 59))
    assert not is_night(at(6, 0))


def test_night_share_counts_by_the_same_window():
    from shelly.habits import charge_habits
    from tests.test_qa140_habits import NOW, _session

    def share(hour):
        sessions = [_session(d, hour, 30, 85) for d in range(1, 5)]
        return charge_habits(sessions, now=NOW)["stats"]["nightShare"]

    assert share(20) == 0
    assert share(21) == 1
    assert share(5) == 1
    assert share(6) == 0
