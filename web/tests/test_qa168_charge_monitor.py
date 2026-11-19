"""QA 168: Giám sát sạc — the owner's settings per vehicle and the monitor view."""
from datetime import datetime, timezone

from shelly import charge_anomaly as ca
from tests.test_qa167_service import _curve, _poll, _running


def test_settings_default_and_clean():
    assert ca.clean_settings(None) == ca.DEFAULT_SETTINGS
    cleaned = ca.clean_settings({"warnings": False, "sensitivity": "x", "kinds": {"voltage": False, "bad": False},
                                 "quietHours": {"start": "22:00", "end": "06:00"}})
    assert cleaned["warnings"] is False and cleaned["sensitivity"] == "balanced"
    assert cleaned["kinds"]["voltage"] is False and "bad" not in cleaned["kinds"]
    assert ca.clean_settings({"quietHours": {"start": "25:00", "end": "06:00"}})["quietHours"] is None


def test_quiet_hours_cross_midnight():
    settings = {"quietHours": {"start": "22:00", "end": "06:00"}}
    assert ca.in_quiet_hours(settings, 23 * 60) and ca.in_quiet_hours(settings, 5 * 60)
    assert not ca.in_quiet_hours(settings, 12 * 60)
    assert ca.in_quiet_hours({"quietHours": {"start": "13:00", "end": "15:00"}}, 14 * 60)


def test_sensitivity_moves_only_the_warning_threshold():
    import tests.test_qa167_anomaly as t
    ref = t._reference()
    weak = lambda: t._session(minutes=240, power=lambda m: t.P * 0.95 if m > 40 else t.P)   # noqa: E731
    found = {}
    for level in ("low", "balanced", "high"):
        ctx_events = []
        t0, reads, _, start = weak()
        state = {}
        ctx = {"startedAt": t0, "startSoc": start, "trust": "medium", "whPerPct": t.WH_PCT,
               "warningsLive": True, "sensitivity": level}
        for now, read in reads:
            state, new = ca.step(state, read, ref, ctx, now)
            ctx_events += [(now - t0) / 60 for e in new if e["kind"] == "power_low"]
        found[level] = ctx_events[0] if ctx_events else None
    assert found["high"] is not None and found["balanced"] is not None
    assert found["high"] <= found["balanced"]
    assert found["low"] is None or found["low"] >= found["balanced"]


def test_a_turned_off_kind_is_recorded_not_sent(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch)
    session = repo.get_session("owner", session_id)
    session.anomaly_state["ctx"]["settings"] = ca.clean_settings({"kinds": {"voltage": False}})
    repo.save_session("owner", session)
    provider.status.voltage_v = 196.0
    _poll(service, provider)
    clock.advance(seconds=30)
    session = _poll(service, provider)
    event = next(e for e in session.anomaly_events if e["kind"] == "voltage")
    assert event["action"] == "muted" and not sent


def test_quiet_hours_hold_warnings_not_alarms(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch)
    session = repo.get_session("owner", session_id)
    session.anomaly_state["ctx"]["settings"] = ca.clean_settings({"quietHours": {"start": "00:00", "end": "23:59"}})
    repo.save_session("owner", session)
    provider.status.voltage_v = 196.0
    _poll(service, provider)
    clock.advance(seconds=30)
    _poll(service, provider)
    assert not sent
    provider.status.errors = ("overvoltage",)
    _poll(service, provider)
    assert [e["kind"] for e in sent] == ["device_voltage"]


def test_the_owner_switch_turns_warnings_off(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch)
    repo.save_charge_monitor("owner", "car", {"warnings": False})
    service._anomaly_setup("owner", repo.get_session("owner", session_id), {}, 26.0)
    session = repo.get_session("owner", session_id)
    assert session.anomaly_state["ctx"]["warningsLive"] is False


def test_monitor_view_and_settings(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    session = repo.get_session("owner", session_id)
    session.telemetry_samples = _curve()
    session.energy_used_wh = 880.0
    session.anomaly_events = [{"kind": "voltage", "level": "warning", "message": "Điện áp 196 V.", "shadow": False}]
    repo.save_session("owner", session)
    view = service.charge_monitor("owner", "car")
    assert view["status"]["evaluated"] == ca.SHADOW_SESSIONS and view["status"]["learning"] is False
    assert view["reference"]["powerW"] == 448.0
    assert view["events"][0]["kind"] == "voltage" and view["events"][0]["sessionId"] == session_id
    assert view["settings"] == ca.DEFAULT_SETTINGS
    assert view["scores"]["items"] and view["scores"]["average"] is not None
    saved = service.set_charge_monitor("owner", "car", {"sensitivity": "high", "warnings": False})
    assert saved["settings"]["sensitivity"] == "high"
    assert service.charge_monitor("owner", "car")["status"]["warningsLive"] is False


def test_free_plans_get_the_monitor_without_scores(monkeypatch):
    service, repo, *_ = _running(monkeypatch)
    service.entitlements = type("E", (), {"allows": staticmethod(lambda uid, feature: feature != "charge_report")})()
    view = service.charge_monitor("owner", "car")
    assert view["full"] is False and "scores" not in view and "settings" in view
