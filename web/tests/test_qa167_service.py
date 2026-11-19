"""QA 167: the anomaly detector inside the real service loop (fake plug)."""
import pytest

from shelly import charge_anomaly as ca
from shelly import push_notifications
from shelly.providers.vault_cloud import VaultCloudControlProvider
from shelly.repositories import _expand_compact_sample, _limit_samples
from shelly.service import SmartChargeError
from tests.test_task126_charge_model import _service, _start_target


def _reference(evaluated=ca.SHADOW_SESSIONS):
    history = [{"at": f"2026-11-{day:02d}", "powerW": 448.0 + (day % 3) - 1, "windowNoiseW": 8.0,
                "standbyW": 3.8, "riseC": 12.0, "tauMin": 25.0} for day in range(1, 7)]
    return {"version": 1, "epoch": "e0", "evaluated": evaluated, "history": history}


def _poll(service, provider):
    """One worker/live read of the running session."""
    session = service.repository.current_session("owner", device_id=provider.status.device_id)
    binding = service.session_binding("owner", session)
    try:
        service._apply_safety("owner", binding, provider.get_status(binding), [session])
    except SmartChargeError:
        pass
    return service.repository.get_session("owner", session.session_id)


def _running(monkeypatch, *, evaluated=ca.SHADOW_SESSIONS, warnings="on"):
    monkeypatch.setenv("CHARGE_ANOMALY_WARNINGS", warnings)
    service, repo, provider, clock = _service()
    repo.save_charge_reference("owner", "car", _reference(evaluated))
    sent = []
    service.anomaly_alert = lambda uid, **kwargs: sent.append(kwargs["event"])
    service._emit_anomaly_push = lambda uid, session, event: sent.append(dict(event))
    _, session = _start_target(service)
    provider.status.power_w = 444.4
    provider.status.temperature_c = 35.0
    clock.advance(seconds=360)
    return service, repo, provider, clock, session.session_id, sent


def test_the_session_starts_with_the_vehicles_reference(monkeypatch):
    service, repo, _provider, _clock, session_id, _sent = _running(monkeypatch)
    state = repo.get_session("owner", session_id).anomaly_state
    assert state["ref"]["values"]["powerW"] == pytest.approx(448.0)
    assert state["ctx"]["warningsLive"] is True and state["ctx"]["learn"] is True


def test_power_far_above_normal_cuts_with_its_own_reason(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    _poll(service, provider)
    provider.status.power_w = 620.0          # far above 448 W, below the 2 450 W hard limit
    _poll(service, provider)
    assert provider.status.relay is True     # one read is not enough
    clock.advance(seconds=30)
    session = _poll(service, provider)
    assert provider.status.relay is False
    assert session.stop_reason == "anomaly_cutoff" and session.state == "interrupted"
    cut = [e for e in session.anomaly_events if e["kind"] == "power_high"]
    assert cut and cut[0]["level"] == "alarm" and cut[0]["action"] == "cut"
    assert "anomaly_cutoff" in push_notifications.URGENT_STOP_REASONS


def test_warnings_in_shadow_are_recorded_not_sent(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch, evaluated=3)
    provider.status.voltage_v = 196.0        # outside 200-250, inside the 190-255 hard band
    _poll(service, provider)
    clock.advance(seconds=30)
    session = _poll(service, provider)
    event = next(e for e in session.anomaly_events if e["kind"] == "voltage")
    assert event["shadow"] is True and not sent
    assert provider.status.relay is True


def test_live_warnings_are_sent_once(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch)
    provider.status.voltage_v = 196.0
    for _ in range(4):
        _poll(service, provider)
        clock.advance(seconds=30)
    assert [e["kind"] for e in sent] == ["voltage"] and sent[0]["level"] == "warning"


def test_warnings_need_the_owners_switch(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch, warnings="")
    provider.status.voltage_v = 196.0
    _poll(service, provider)
    clock.advance(seconds=30)
    _poll(service, provider)
    assert not sent


def test_an_alarm_outside_the_dangerous_group_notifies_without_cutting(monkeypatch):
    service, repo, provider, clock, session_id, sent = _running(monkeypatch, warnings="")
    provider.status.errors = ("overvoltage",)
    session = _poll(service, provider)
    assert provider.status.relay is True
    assert sent and sent[0]["kind"] == "device_voltage" and sent[0]["level"] == "alarm"
    assert session.state == "active"


def test_the_plugs_overtemp_flag_cuts(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    provider.status.errors = ("overtemp",)
    session = _poll(service, provider)
    assert provider.status.relay is False and session.stop_reason == "anomaly_cutoff"


def test_hard_limits_are_unchanged(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    provider.status.power_w = 2500.0
    _poll(service, provider)
    clock.advance(seconds=30)
    session = _poll(service, provider)
    assert provider.status.relay is False
    assert session.stop_reason in {"safety_cutoff", "anomaly_cutoff"}


def _curve(minutes=120):
    t0 = 1_800_000_000
    return [{"t": t0 + 60 * m, "p": 444.4, "wh": round(448.0 * m / 60.0, 2), "v": 228.0,
             "temp_shelly": 34.0 + min(12.0, m / 5)} for m in range(minutes)]


def test_the_end_of_a_charge_reports_and_teaches_the_reference(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch, evaluated=4)
    session = repo.get_session("owner", session_id)
    session.telemetry_samples = _curve()
    session.energy_used_wh = 880.0
    service._anomaly_finish("owner", session)
    assert session.anomaly_report["components"]["normal"] == 100.0
    assert [p["phase"] for p in session.anomaly_report["phases"]][-1] == "steady"
    stored = repo.get_charge_reference("owner", "car")
    assert stored["evaluated"] == 5 and len(stored["history"]) == 7


def test_learning_off_keeps_the_reference_untouched(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch, evaluated=4)
    session = repo.get_session("owner", session_id)
    session.anomaly_state["ctx"]["learn"] = False
    session.telemetry_samples = _curve()
    session.energy_used_wh = 880.0
    service._anomaly_finish("owner", session)
    assert repo.get_charge_reference("owner", "car")["evaluated"] == 4


def test_the_report_and_its_score(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    session = repo.get_session("owner", session_id)
    session.telemetry_samples = _curve()
    repo.save_session("owner", session)
    report = service.charge_report("owner", session_id)
    assert report["full"] and report["level"] == "normal"
    assert set(report["components"]) == {"normal", "efficiency", "monitoring", "habits"}
    assert report["score"]["score"] is not None and report["phases"]
    with pytest.raises(SmartChargeError):
        service.charge_report("owner", "missing")


def test_free_plans_get_the_events_not_the_score(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    service.entitlements = type("E", (), {"allows": staticmethod(lambda uid, feature: feature != "charge_report")})()
    report = service.charge_report("owner", session_id)
    assert report["full"] is False and "score" not in report and "events" in report


def test_a_new_charger_starts_a_new_reference(monkeypatch):
    service, repo, *_ = _running(monkeypatch)
    result = service.reset_charge_reference("owner", "car", "charger")
    stored = repo.get_charge_reference("owner", "car")
    assert stored["history"] == [] and stored["resetReason"] == "charger" and result["reason"] == "charger"
    with pytest.raises(SmartChargeError):
        service.reset_charge_reference("owner", "car", "other")


def test_live_samples_keep_minute_energy_flags_and_temperatures(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    provider.status.energy_minute_wh = 7.47
    provider.status.minute_ts = 1_800_000_000
    provider.status.temperature_c = 41.0
    session = repo.get_session("owner", session_id)
    service._record_live_sample(session, provider.status, clock())
    sample = session.telemetry_samples[-1]
    assert sample["bm"] == 7.47 and sample["mts"] == 1_800_000_000
    assert session.temperature_start_c == 41.0 and session.shelly_temperature_max_c == 41.0


def test_the_chart_gets_the_plug_temperature_and_the_whole_session():
    point = _expand_compact_sample({"t": 1_800_000_000, "p": 448, "temp_shelly": 46.5, "wh": 12.0, "bm": 7.4})
    assert point["temperatureC"] == 46.5 and point["sessionEnergyWh"] == 12.0 and point["energyMinuteWh"] == 7.4
    values = [{"timestamp": str(i)} for i in range(420)]
    thinned = _limit_samples(values, 300, None)
    assert len(thinned) == 300 and thinned[0] is values[0] and thinned[-1] is values[-1]
    assert _limit_samples(values, 120, "x") == values[-120:]


def test_the_cloud_parser_reads_minute_energy_and_flags():
    fields = VaultCloudControlProvider._minute_fields(
        {"total": 1000.0, "by_minute": [7470.0, 7400.0, 7460.0], "minute_ts": 1_800_000_000},
        {"errors": ["overtemp"]})
    assert fields == {"energy_minute_wh": 7.47, "minute_ts": 1_800_000_000.0, "errors": ("overtemp",)}
    assert VaultCloudControlProvider._minute_fields({"total": 1.0}, {}) == {}
    assert VaultCloudControlProvider._minute_fields({"by_minute": ["x"], "minute_ts": 5}, {}) == {}


def test_anomaly_push_rings_only_for_alarms_and_once(monkeypatch):
    calls = []
    monkeypatch.setattr(push_notifications, "send_user_push", lambda uid, **kwargs: calls.append(kwargs) or {"sent": 1})
    seen = set()
    warning = {"kind": "voltage", "level": "warning", "message": "Điện áp 196 V."}
    alarm = {"kind": "device_voltage", "level": "alarm", "message": "Ổ Shelly báo điện áp bất thường."}
    push_notifications.send_anomaly_push("u", session_id="s", event=warning, local_deliveries=seen)
    push_notifications.send_anomaly_push("u", session_id="s", event=warning, local_deliveries=seen)
    push_notifications.send_anomaly_push("u", session_id="s", event=alarm, local_deliveries=seen)
    push_notifications.send_anomaly_push("u", session_id="s", event=dict(warning, kind="x", shadow=True),
                                         local_deliveries=seen)
    assert [c["urgent"] for c in calls] == [False, True]
    assert calls[1]["data"]["urgent"] == "1" and calls[1]["data"]["event"] == "smart_charge_anomaly"


def test_a_finished_session_cached_without_its_curve_still_gets_a_report(monkeypatch):
    service, repo, provider, clock, session_id, _sent = _running(monkeypatch)
    session = repo.get_session("owner", session_id)
    curve = _curve()
    session.telemetry_samples = []
    monkeypatch.setattr(repo, "session_samples", lambda uid, sid: curve)
    report = service.charge_report("owner", session_id)
    assert report["score"]["score"] is not None and report["phases"]
