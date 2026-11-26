"""QA 167: anomaly detection while charging, the process and the score.

Synthetic sessions use what was measured on the owner's 17 curves: steady
448 W from the energy counter, the Cloud's apower frozen at one value, reads
about once a minute with jitter, the counter updated at minute boundaries.
Faults are injected on top and must be caught; normal sessions must not.
"""
import math
import random

from shelly import charge_anomaly as ca

P = 448.0
WH_PCT = 26.5


def _session(minutes=150, *, seed=0, power=lambda m: P, apower=lambda m, p: 444.4, temp=None,
             start_soc=20.0, extra=None, temp_step=None):
    """Reads (dicts) and the stored samples of one session. With ``temp_step``
    the plug temperature is reported as the Cloud does: only once it moved a
    step, and the value at the start may be stale by up to a step either way."""
    rng = random.Random(seed)
    t0, t, energy, reads, samples = 1_800_000_000.0, 0.0, 0.0, [], []
    last_minute_energy = 0.0
    reported_temp = None
    while t < minutes * 60:
        dt = 60 + rng.uniform(-8, 8)
        m = t / 60.0
        p = power(m)
        energy += p * dt / 3600.0
        t += dt
        # the Cloud's counter is the value at the last minute boundary
        reported = energy - p * ((t0 + t) % 60) / 3600.0
        last_minute_energy = max(last_minute_energy, reported)
        value = temp(m) if temp else None
        if value is not None and temp_step:
            if reported_temp is None:
                reported_temp = temp(0) + rng.uniform(-0.95, 0.95) * temp_step
            if abs(value - reported_temp) >= temp_step:
                reported_temp = round(value, 2)
            value = reported_temp
        read = {"relay": True, "powerW": apower(m, p), "energyWh": last_minute_energy,
                "voltageV": 228.0, "tempC": value}
        if extra:
            read.update(extra(m) or {})
        reads.append((t0 + t, read))
        samples.append({"t": t0 + t, "p": read["powerW"], "wh": last_minute_energy,
                        "temp_shelly": read["tempC"], "v": 228.0})
    return t0, reads, samples, start_soc


def _run(session, ref, *, live=True, wh=WH_PCT, rated=None):
    t0, reads, _, start = session
    ctx = {"startedAt": t0, "startSoc": start, "trust": "medium", "whPerPct": wh,
           "warningsLive": live, "ratedW": rated}
    state, raised = {}, []
    for now, read in reads:
        state, new = ca.step(state, read, ref, ctx, now)
        raised.extend((now - t0) / 60.0 for _ in new)
        for event in new:
            event["_minute"] = (now - t0) / 60.0
    return state, list(state.get("events", {}).values())


def _reference(n=6, temp=None):
    ref = ca.empty_reference()
    for seed in range(n):
        _, _, samples, _ = _session(seed=100 + seed, temp=temp)
        ref = ca.update_reference(ref, ca.session_features(samples), normal=True, at=f"2026-11-{seed + 1:02d}")
    ref["evaluated"] = ca.SHADOW_SESSIONS
    return ref


def _kinds(events, level=None):
    return {e["kind"] for e in events if level is None or e["level"] == level}


def test_the_reference_is_the_vehicles_own_steady_power():
    values = ca.reference_values(_reference())
    assert abs(values["powerW"] - P) < 3
    assert values["windowSigmaW"] > 0


def test_normal_sessions_raise_nothing():
    ref = _reference()
    for seed in range(40):
        _, events = _run(_session(seed=seed), ref)
        assert not [e for e in events if e["level"] in ("warning", "alarm")], (seed, events)


def test_power_far_above_normal_is_an_alarm_that_cuts():
    ref = _reference()
    hot = _session(power=lambda m: P * 1.35 if m > 60 else P, apower=lambda m, p: p)
    _, events = _run(hot, ref)
    alarm = [e for e in events if e["kind"] == "power_high" and e["level"] == "alarm"]
    assert alarm and "power_high" in ca.CUT_KINDS


def test_a_sustained_drop_is_seen_from_the_energy_counter_although_apower_is_frozen():
    ref = _reference()
    weak = _session(minutes=200, power=lambda m: P * 0.9 if m > 40 else P)
    _, events = _run(weak, ref)
    assert "power_low" in _kinds(events, "warning")
    assert "power_high" not in _kinds(events)


def test_full_power_beyond_a_full_battery_is_an_alarm():
    ref = _reference()
    # 50 % start, 26.5 Wh per 1 %: about 1 325 Wh to full, still at 448 W after 5 h
    _, events = _run(_session(minutes=300, start_soc=50.0), ref)
    assert "energy_excess" in _kinds(events, "alarm")


def test_the_scooter_stopping_midway_is_a_warning():
    ref = _reference()
    stop = _session(power=lambda m: P if m < 60 else 3.0, apower=lambda m, p: 444.4 if m < 60 else 3.0)
    _, events = _run(stop, ref)
    assert "idle_midway" in _kinds(events, "warning")


def test_a_real_full_tail_is_not_a_stop_midway():
    ref = _reference()
    def power(m):
        return P if m < 100 else 180 if m < 103 else 90 if m < 105 else 3.8
    _, events = _run(_session(minutes=115, power=power, apower=lambda m, p: p, start_soc=80.0), ref)
    assert "idle_midway" not in _kinds(events)


def test_on_off_cycles_are_unstable_charging():
    ref = _reference()
    def power(m):
        return 2.0 if 50 < m % 20 < 53 or (m > 50 and int(m) % 7 == 0) else P
    _, events = _run(_session(power=power, apower=lambda m, p: p), ref)
    assert "unstable" in _kinds(events)


def test_plug_heating_beyond_its_usual_warm_up_cuts():
    warm = lambda m: 32 + 14 * (1 - 2.718 ** (-m / 25))    # noqa: E731
    ref = _reference(temp=warm)
    assert "riseC" in ca.reference_values(ref)
    _, events = _run(_session(temp=warm), ref)
    assert not _kinds(events, "alarm")
    hot = lambda m: warm(m) + (max(0, m - 60) * 0.6)        # noqa: E731
    _, events = _run(_session(temp=hot), ref)
    assert "temperature_rise" in _kinds(events, "alarm")


def _warm_up(seed):
    """A true warm-up like the owner's plug at 450 W: reported 4.2-11.3 °C.
    Its own random stream: sharing the session's seed tied the rise to the
    stale start value."""
    rng = random.Random(f"warm-up-{seed}")
    start, rise, tau = rng.uniform(33, 45), rng.uniform(5.5, 11.5), rng.uniform(12, 45)
    return lambda m: start + rise * (1 - math.exp(-m / tau))


def _stepped_reference(group):
    ref = ca.empty_reference()
    for i in range(10):
        seed = 1000 * group + i
        _, _, samples, _ = _session(minutes=STEPPED_MINUTES[i % 5], seed=seed, temp=_warm_up(seed),
                                    temp_step=ca.TEMP_STEP_C)
        ref = ca.update_reference(ref, ca.session_features(samples), normal=True, at=f"2026-11-{i + 1:02d}")
    ref["evaluated"] = ca.SHADOW_SESSIONS
    return ref


STEPPED_MINUTES = (80, 120, 150, 200, 250)


def test_plug_temperature_in_cloud_steps_is_not_heating():
    """Measured 26/11/2026: the Cloud reports the plug temperature in steps of
    about 5 °C, so one session warms up one step and the next two. The old
    values (1.5 °C floor, cut at z 8) gave 8 false warnings in 120 and caught
    17 of 24 faults of +25 °C; the warning budget is 1 in 20."""
    warned = sessions = caught = faults = 0
    for group in range(1, 7):
        ref = _stepped_reference(group)
        assert ca.reference_values(ref)["riseSigmaC"] >= ca.TEMP_STEP_C / math.sqrt(6)
        for i in range(20):
            seed = 1000 * group + 100 + i
            session = _session(minutes=STEPPED_MINUTES[i % 5], seed=seed, temp=_warm_up(seed),
                               temp_step=ca.TEMP_STEP_C)
            _, events = _run(session, ref)
            assert not _kinds(events, "alarm"), (seed, events)
            warned += "temperature_rise" in _kinds(events, "warning")
            sessions += 1
        for i in range(4):
            seed = 1000 * group + 500 + i
            warm = _warm_up(seed)
            hot = _session(seed=seed, temp=lambda m, w=warm: w(m) + (25.0 if m > 60 else 0.0),
                           temp_step=ca.TEMP_STEP_C)
            caught += "temperature_rise" in _kinds(_run(hot, ref)[1], "alarm")
            faults += 1
    assert warned <= sessions / 20, warned
    assert caught >= faults - 1, (caught, faults)


def test_the_plugs_own_flags():
    ref = _reference()
    flagged = _session(extra=lambda m: {"errors": ["overtemp"]} if m > 30 else None)
    _, events = _run(flagged, ref)
    assert "device_overtemp" in _kinds(events, "alarm")


def test_voltage_outside_the_band_needs_two_reads():
    ref = _reference()
    sag = _session(extra=lambda m: {"voltageV": 195.0} if 40 < m < 50 else None)
    _, events = _run(sag, ref)
    assert "voltage" in _kinds(events, "warning")


def test_warnings_stay_in_shadow_alarms_never_do():
    ref = _reference()
    ref["evaluated"] = 3
    assert not ca.warnings_live(ref, True)
    assert not ca.warnings_live(dict(ref, evaluated=10), False)
    weak = _session(minutes=200, power=lambda m: P * 0.9 if m > 40 else P)
    _, events = _run(weak, ref, live=False)
    assert all(e["shadow"] for e in events if e["level"] == "warning")
    _, events = _run(_session(minutes=300, start_soc=50.0), ref, live=False)
    assert any(e["level"] == "alarm" and not e["shadow"] for e in events)
    assert ca.live_level(events) == "alarm"


def test_without_a_reference_only_alarms_from_the_session_itself():
    hot = _session(power=lambda m: P * 1.4 if m > 80 else P, apower=lambda m, p: p)
    _, events = _run(hot, ca.empty_reference())
    assert "power_high" in _kinds(events, "alarm")
    weak = _session(minutes=200, power=lambda m: P * 0.9 if m > 40 else P)
    _, events = _run(weak, ca.empty_reference())
    assert not _kinds(events, "warning")


def test_a_session_far_from_the_reference_does_not_teach_it():
    ref = _reference()
    _, _, samples, _ = _session(seed=7, power=lambda m: 380.0)
    after = ca.update_reference(ref, ca.session_features(samples), normal=True, at="x")
    assert len(after["history"]) == len(ref["history"])
    assert after["evaluated"] == ref["evaluated"] + 1


def test_reset_starts_a_new_epoch_and_keeps_the_shadow_count():
    ref = _reference()
    reset = ca.reset_reference(ref, reason="charger", at="2026-11-19T10:00:00")
    assert reset["history"] == [] and reset["evaluated"] == ref["evaluated"]
    assert ca.reference_values(reset) == {}


def test_phases_of_a_full_charge():
    def power(m):
        return 5 if m < 1 else P if m < 100 else 180 if m < 103 else 90 if m < 105 else 3.8
    _, _, samples, _ = _session(minutes=112, power=power, apower=lambda m, p: p)
    names = [p["phase"] for p in ca.phases(samples)]
    assert names[:2] == ["startup", "steady"] and "taper" in names and names[-1] == "standby"
    features = ca.session_features(samples)
    assert abs(features["plateauW"] - P) < 6 and features["standbyW"] == 3.8


def test_a_gap_is_its_own_phase_and_lowers_monitoring():
    _, _, samples, _ = _session(minutes=180)
    holed = [s for s in samples if not 1_800_000_000 + 3600 < s["t"] < 1_800_000_000 + 6000]
    assert "gap" in [p["phase"] for p in ca.phases(holed)]
    parts = ca.components(ca.session_features(holed), [], _reference())
    assert parts["monitoring"] < 85 and parts["normal"] == 100


def test_score_is_an_equal_mean_capped_by_the_worst_live_event():
    parts = {"normal": 100, "habits": 90, "efficiency": 80, "monitoring": 90}
    assert ca.overall(parts, []) == {"score": 90, "label": "Tốt", "cap": None}
    warning = [{"kind": "power_low", "level": "warning", "shadow": False}]
    assert ca.overall(parts, warning)["score"] == 70
    alarm = [{"kind": "power_high", "level": "alarm", "shadow": False}]
    assert ca.overall(parts, alarm) == {"score": 40, "label": "Cần chú ý", "cap": 40.0}
    shadow = [{"kind": "power_low", "level": "warning", "shadow": True}]
    assert ca.overall(parts, shadow)["score"] == 90
    assert ca.overall({"normal": 100, "habits": None, "efficiency": None, "monitoring": 60}, [])["score"] == 80


def test_band_score_is_full_inside_two_sigma():
    assert ca._band_score(1.9) == 100 and ca._band_score(-3) == 75 and ca._band_score(7) == 0


def test_messages_are_numbers_only_and_never_use_a_tilde():
    for kind in ca.MESSAGES:
        text = ca.message(kind, 412.4, 448.0)
        assert "~" not in text and "≈" not in text


def test_the_module_is_standard_library_only():
    import ast
    import pathlib
    tree = ast.parse(pathlib.Path(ca.__file__).read_text(encoding="utf-8"))
    names = {alias.name.split(".")[0] for node in ast.walk(tree) if isinstance(node, ast.Import) for alias in node.names}
    names |= {node.module.split(".")[0] for node in ast.walk(tree) if isinstance(node, ast.ImportFrom) and node.module}
    assert names <= {"__future__", "math", "statistics"}
