"""QA 167: anomalies while charging, the charging process and a session score.

Pure standard library (the worker image has no numpy). The detector compares
what the plug measures with what this vehicle normally does:

- the reference (``learned.chargeReference``) is learned from the vehicle's own
  normal sessions: steady power from the energy counter, its noise, standby
  power after full, how much the plug warms up;
- ``step`` runs on every status read; the statistics advance once per minute
  (the Cloud updates the energy counter per minute, and ``apower`` only on
  large changes: measured on the owner's 17 curves, 2-5 distinct values per
  session), fast rules need two reads in a row;
- warnings may run in shadow (recorded, not sent); the dangerous group always
  acts: abnormal plug heating, power far above normal, full power when the
  battery should already be full, the plug's own overtemp/overpower flag.

Thresholds marked "prior" are starting values until the owner's extended
export is replayed (web/scripts/qa167_anomaly_replay.py); the warning budget
is about 1 false warning in 20 sessions, alarms none on any real session.
The plug temperature was measured on that export (26/11/2026): like apower,
the Cloud changes it only in steps of about 5 °C while charging steadily, so
the temperature rules work in steps, not tenths of a degree.
"""
from __future__ import annotations

import math
import statistics

VERSION = 1

# Levels, worst last.
LEVELS = ("info", "warning", "alarm")
# Alarm kinds that switch the charger off (owner's choice, QA 167).
CUT_KINDS = {"temperature_rise", "power_high", "energy_excess", "device_overtemp", "device_overpower"}

IDLE_W = 15.0                 # charge_model.IDLE_POWER_W
STARTUP_S = 300               # inrush and soft start (night rule)
BASELINE_FROM_S = 600         # in-session baseline: minutes 10-25 of steady charging
BASELINE_TO_S = 1500
WINDOW_S = 600                # features: 10-min energy windows (robust SD 4-13 W measured)
BLOCK_S = 1200                # detector without per-minute energy: non-overlapping 20-min blocks
CLIP_SIGMAS = 3.0             # Huber clip: one misaligned read cannot fill the CUSUM
EPOCH_POWER_CHANGE = 0.08     # charge_model.HEALTH_EPOCH_POWER_CHANGE
POWER_ALARM_RATIO = 1.25      # night rule's ratio, owner-approved for night charging
RATED_ALARM_RATIO = 1.6       # prior: before the vehicle has a reference, vs the catalog charger
STEADY_RATIO = 0.85           # below this the charger is tapering (learn_taper)
CUSUM_SHIFT = 0.05            # sustained shift worth a warning: 5 % of steady power
CUSUM_H_SIGMAS = 4.0          # prior decision interval (replay: 0 warnings on 14 real sessions)
POWER_SIGMA_FLOOR = 0.01      # 1 % of steady power
TEMP_WARN_C = 65.0            # SmartChargeSafetyPolicy.warning_temperature_c (defined, unused before)
TEMP_WARN_Z = 4.0             # 600 simulated 5 °C-step sessions: 1.3-1.8 % false warnings
# Measured 26/11/2026 on the owner's 14 sessions: during steady charging the
# Cloud reports the plug temperature only when it moved about 5 °C (steps
# 4.2-5.8 °C); the reported warm-up is one or two steps (4.2-11.3 °C).
TEMP_STEP_C = 5.0
# The start and the peak each lag the true value by up to one step: the SD of
# that difference is step/sqrt(6). Below it a one-step difference looked like
# heating (1.5 °C gave a false warning on a real session, 8-14 % simulated).
TEMP_SIGMA_FLOOR_C = TEMP_STEP_C / math.sqrt(6)
# Real sessions reach z 3.1 at most (x1.5 = 4.7). 6 keeps the cut about
# 12 °C above the usual warm-up, as before; 8 missed 16 % of +25 °C faults.
TEMP_ALARM_Z = 6.0
TEMP_ALARM_FLOOR_C = 10.0     # never cut for less than 10 °C above the expected warm-up (two steps)
VOLT_MIN, VOLT_MAX = 200.0, 250.0   # SmartChargeSafetyPolicy warning band
ENERGY_WARN_SIGMAS = 2.0
ENERGY_ALARM_SIGMAS = 3.0
CAPACITY_SIGMA = 0.03         # prior: capacity known to about 3 %
GAUGE_SIGMA_PTS = {"high": 0.5, "medium": 3.8, "low": 6.8}   # charge_model.HEALTH_DRIFT_POINTS
UNSTABLE_WINDOW_S = 1800
UNSTABLE_WARN = 2
UNSTABLE_ALARM = 4
IDLE_HOLD_S = 180
STALE_S = 300
SHADOW_SESSIONS = 10          # owner's choice: 10 evaluated sessions before live warnings
REFERENCE_MIN = 3             # sessions before the vehicle's own reference is used
HISTORY_MAX = 10
EVENTS_MAX = 20

# QA 168 (owner's choice): the owner picks the warning sensitivity per
# vehicle. Only warnings move; alarms and the hard limits never do.
SENSITIVITY = {
    "low": {"cusumH": 6.0, "tempWarnZ": 5.0},       # Ít báo nhầm
    "balanced": {"cusumH": CUSUM_H_SIGMAS, "tempWarnZ": TEMP_WARN_Z},
    "high": {"cusumH": 3.0, "tempWarnZ": 3.0},      # Nhạy
}
# Warning groups the owner can turn off (alarms are never filtered).
GROUPS = {
    "power_high": "power", "power_low": "power",
    "temperature_rise": "temperature", "temperature_high": "temperature",
    "voltage": "voltage", "unstable": "unstable", "idle_midway": "idle",
    "energy_excess": "energy",
}
GROUP_NAMES = ("power", "temperature", "voltage", "unstable", "idle", "energy")
DEFAULT_SETTINGS = {"warnings": True, "sensitivity": "balanced",
                    "kinds": {name: True for name in GROUP_NAMES}, "quietHours": None}


def clean_settings(value: dict | None) -> dict:
    """Owner settings with defaults; anything unknown dropped."""
    value = value if isinstance(value, dict) else {}
    kinds = value.get("kinds") if isinstance(value.get("kinds"), dict) else {}
    quiet = value.get("quietHours")
    if isinstance(quiet, dict):
        start, end = str(quiet.get("start") or ""), str(quiet.get("end") or "")
        quiet = {"start": start, "end": end} if _hhmm(start) is not None and _hhmm(end) is not None \
            and start != end else None
    else:
        quiet = None
    sensitivity = value.get("sensitivity")
    return {"warnings": value.get("warnings") is not False,
            "sensitivity": sensitivity if sensitivity in SENSITIVITY else "balanced",
            "kinds": {name: kinds.get(name) is not False for name in GROUP_NAMES},
            "quietHours": quiet}


def _hhmm(text: str) -> int | None:
    try:
        hour, minute = (int(part) for part in text.split(":"))
    except (ValueError, AttributeError):
        return None
    return hour * 60 + minute if 0 <= hour < 24 and 0 <= minute < 60 else None


def in_quiet_hours(settings: dict | None, local_minutes: int) -> bool:
    quiet = (settings or {}).get("quietHours")
    if not quiet:
        return False
    start, end = _hhmm(quiet["start"]), _hhmm(quiet["end"])
    if start is None or end is None:
        return False
    return start <= local_minutes < end if start < end else local_minutes >= start or local_minutes < end


def wanted(settings: dict | None, kind: str) -> bool:
    """Does the owner want this warning group pushed?"""
    group = GROUPS.get(kind)
    return group is None or (clean_settings(settings)["kinds"].get(group, True))


MESSAGES = {
    "power_high": "Công suất sạc {o} W, cao hơn mức thường của xe ({e} W).",
    "power_low": "Công suất sạc {o} W, thấp hơn mức thường của xe ({e} W).",
    "temperature_rise": "Ổ cắm nóng lên {o} °C so với lúc bắt đầu, nhiều hơn mức thường ({e} °C).",
    "temperature_high": "Ổ cắm đang {o} °C.",
    "energy_excess": "Đã nạp {o} Wh, nhiều hơn mức đủ để đầy ({e} Wh) mà bộ sạc vẫn sạc hết công suất.",
    "idle_midway": "Xe ngừng nhận điện khi mới nạp {o} Wh (cần khoảng {e} Wh tới đầy). Kiểm tra dây và bộ sạc.",
    "unstable": "Sạc chập chờn: {o} lần mất điện rồi có lại trong 30 phút. Kiểm tra giắc cắm.",
    "voltage": "Điện áp {o} V, ngoài vùng khuyến nghị 200–250 V.",
    "device_overtemp": "Ổ Shelly báo quá nhiệt.",
    "device_overpower": "Ổ Shelly báo quá tải.",
    "device_voltage": "Ổ Shelly báo điện áp bất thường.",
    "stale": "Số đo từ ổ Shelly chậm {o} phút.",
}


# --------------------------------------------------------------- helpers

def _num(value) -> float | None:
    if isinstance(value, bool) or value is None:
        return None
    try:
        value = float(value)
    except (TypeError, ValueError):
        return None
    return value if math.isfinite(value) else None


def _median(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def _mad_sigma(values):
    values = [v for v in values if v is not None]
    if len(values) < 2:
        return None
    centre = statistics.median(values)
    return 1.4826 * statistics.median(abs(v - centre) for v in values)


def _rank(level: str) -> int:
    return LEVELS.index(level) if level in LEVELS else -1


def message(kind: str, observed=None, expected=None) -> str:
    text = MESSAGES.get(kind, "Có bất thường khi sạc.")
    def fmt(value):
        if value is None:
            return "—"
        return f"{value:.0f}" if abs(value) >= 1 or value == 0 else f"{value:.1f}"
    return text.format(o=fmt(observed), e=fmt(expected))


# ------------------------------------------------------------- reference

def empty_reference(epoch: str = "e0") -> dict:
    return {"version": VERSION, "epoch": epoch, "evaluated": 0, "history": []}


def reference_values(ref: dict | None) -> dict:
    """Medians of the vehicle's normal sessions (current epoch), or {} when
    fewer than REFERENCE_MIN."""
    if isinstance(ref, dict) and isinstance(ref.get("values"), dict):
        return ref["values"]   # precomputed at session start (one read per session)
    history = [h for h in (ref or {}).get("history") or [] if isinstance(h, dict)]
    if len(history) < REFERENCE_MIN:
        return {}
    power = _median(_num(h.get("powerW")) for h in history)
    if not power:
        return {}
    between = _mad_sigma([_num(h.get("powerW")) for h in history]) or 0.0
    out = {
        "powerW": power,
        "powerSigmaW": max(between, POWER_SIGMA_FLOOR * power),
        "windowSigmaW": max(_median(_num(h.get("windowNoiseW")) for h in history) or 0.0,
                            POWER_SIGMA_FLOOR * power),
        "minuteSigmaW": _median(_num(h.get("minuteNoiseW")) for h in history),
        "standbyW": _median(_num(h.get("standbyW")) for h in history),
        "sessions": len(history),
    }
    standby_sigma = _mad_sigma([_num(h.get("standbyW")) for h in history])
    out["standbySigmaW"] = max(standby_sigma or 0.0, 0.5)
    rises = [_num(h.get("riseC")) for h in history if _num(h.get("riseC")) is not None]
    if len(rises) >= REFERENCE_MIN:
        out["riseC"] = statistics.median(rises)
        out["tauMin"] = _median(_num(h.get("tauMin")) for h in history) or 20.0
        out["riseSigmaC"] = max(_mad_sigma(rises) or 0.0, TEMP_SIGMA_FLOOR_C)
    return out


def update_reference(ref: dict | None, features: dict, *, normal: bool, at: str) -> dict:
    """Count the evaluated session; add its features only when it was normal
    (no warning or alarm, clean energy) and long enough to have a steady part."""
    ref = dict(ref or empty_reference())
    ref["evaluated"] = int(ref.get("evaluated") or 0) + 1
    current = reference_values(ref).get("powerW")
    plateau = _num(features.get("plateauW"))
    if current and plateau and abs(plateau / current - 1) > EPOCH_POWER_CHANGE:
        normal = False
    if normal and plateau:
        entry = {"at": at}
        for key in ("plateauW", "windowNoiseW", "minuteNoiseW", "standbyW", "riseC", "tauMin"):
            value = _num(features.get(key))
            if value is not None:
                entry["powerW" if key == "plateauW" else key] = round(value, 2)
        ref["history"] = [*(ref.get("history") or []), entry][-HISTORY_MAX:]
    return ref


def reset_reference(ref: dict | None, *, reason: str, at: str) -> dict:
    """Owner says the charger or battery changed: a new epoch, nothing learned
    yet; the shadow count stays (it is about the method, not the charger)."""
    old = ref or {}
    return {"version": VERSION, "epoch": f"e{at[:10]}", "evaluated": int(old.get("evaluated") or 0),
            "history": [], "resetReason": reason, "resetAt": at}


def warnings_live(ref: dict | None, enabled: bool) -> bool:
    return bool(enabled) and int((ref or {}).get("evaluated") or 0) >= SHADOW_SESSIONS


# ------------------------------------------------------------------ step

def _event(state: dict, kind: str, level: str, now: float, observed, expected, sigma, *, shadow: bool) -> dict | None:
    """Record kind at level; return the event when it is new or got worse."""
    events = state.setdefault("events", {})
    current = events.get(kind)
    if current and _rank(current["level"]) >= _rank(level):
        current["lastAt"] = now
        current["observed"] = observed
        return None
    event = {"kind": kind, "level": level, "startedAt": (current or {}).get("startedAt", now), "lastAt": now,
             "observed": None if observed is None else round(observed, 1),
             "expected": None if expected is None else round(expected, 1),
             "sigma": None if sigma is None else round(sigma, 2),
             "message": message(kind, observed, expected),
             "shadow": bool(shadow and level == "warning"), "action": "none"}
    events[kind] = event
    return event


def _streak(state: dict, key: str, hit: bool) -> int:
    streaks = state.setdefault("streak", {})
    streaks[key] = (streaks.get(key, 0) + 1) if hit else 0
    return streaks[key]


def step(state: dict | None, read: dict, ref: dict | None, ctx: dict, now: float) -> tuple[dict, list[dict]]:
    """One status read. ``read``: relay, powerW, voltageV, tempC, energyWh
    (session), minuteWh, minuteTs, errors. ``ctx``: startedAt (unix s),
    startSoc, trust, whPerPct, ratedW, warningsLive. Returns the new state and
    the events that are new or got worse (the caller notifies or cuts)."""
    state = dict(state or {})
    state.setdefault("v", VERSION)
    if read.get("relay") is False:
        return state, []
    out: list[dict] = []
    shadow = not ctx.get("warningsLive")
    values = reference_values(ref)
    started = _num(ctx.get("startedAt")) or now
    elapsed = max(0.0, now - started)
    power = _num(read.get("powerW")) or 0.0
    energy = _num(read.get("energyWh")) or 0.0
    temp = _num(read.get("tempC"))
    volt = _num(read.get("voltageV"))

    def emit(kind, level, observed=None, expected=None, sigma=None):
        event = _event(state, kind, level, now, observed, expected, sigma, shadow=shadow)
        if event is not None:
            out.append(event)

    # --- per-minute estimate of real power (the energy counter)
    minute_wh, minute_ts = _num(read.get("minuteWh")), _num(read.get("minuteTs"))
    key = int(minute_ts) if minute_ts is not None else int(now // 60) * 60
    new_minute = key != state.get("minute")
    estimate = None
    if new_minute:
        state["minute"] = key
        if minute_wh is not None:
            estimate = minute_wh * 60.0
            state["src"] = "minute"
        else:
            block = state.get("blk")
            if not block:
                state["blk"] = [now, energy]
            elif now - block[0] >= BLOCK_S:
                estimate = (energy - block[1]) * 3600.0 / max(1.0, now - block[0])
                state["blk"] = [now, energy]
            state["src"] = "window"
        if estimate is not None:
            state["pm"] = round(estimate, 1)
        if minute_ts is not None and now - minute_ts > STALE_S:
            emit("stale", "info", (now - minute_ts) / 60.0)
    p_est = _num(state.get("pm"))

    # --- steady power: the vehicle's reference, else this session's baseline
    if estimate is not None and power >= IDLE_W and STARTUP_S <= elapsed <= BASELINE_TO_S + BLOCK_S:
        state["base"] = [*state.get("base", []), round(estimate, 1)][-20:]
    enough = 10 if state.get("src") == "minute" else 2
    steady = values.get("powerW") or (_median(state.get("base", [])) if len(state.get("base", [])) >= enough else None)
    sigma = (values.get("windowSigmaW") if state.get("src") == "window"
             else values.get("minuteSigmaW") or values.get("windowSigmaW"))
    if steady and not sigma:
        sigma = 0.03 * steady   # prior: 3 % until the vehicle has its own noise
    peak = max(_num(state.get("peak")) or 0.0, power)
    state["peak"] = peak

    # --- the plug's own flags
    errors = {str(e) for e in read.get("errors") or ()}
    if "overtemp" in errors:
        emit("device_overtemp", "alarm")
    if "overpower" in errors:
        emit("device_overpower", "alarm")
    if errors & {"overvoltage", "undervoltage"}:
        emit("device_voltage", "alarm")

    # --- power far above normal (fast: apower moves on large changes)
    if elapsed >= STARTUP_S:
        rated = _num(ctx.get("ratedW"))
        limit = steady * POWER_ALARM_RATIO if steady else (rated * RATED_ALARM_RATIO if rated else None)
        if limit and _streak(state, "power_alarm", power >= limit) >= 2:
            emit("power_high", "alarm", power, steady or rated)
    # --- sustained shifts: two-sided CUSUM on the per-minute estimate
    if estimate is not None and steady and sigma and power >= STEADY_RATIO * steady and elapsed >= STARTUP_S:
        k = CUSUM_SHIFT * steady / 2.0
        residual = max(-CLIP_SIGMAS * sigma, min(CLIP_SIGMAS * sigma, p_est - steady))
        state["cu"] = max(0.0, (_num(state.get("cu")) or 0.0) + residual - k)
        state["cl"] = max(0.0, (_num(state.get("cl")) or 0.0) - residual - k)
        h = SENSITIVITY.get(ctx.get("sensitivity"), SENSITIVITY["balanced"])["cusumH"] * sigma
        # Warnings only against the vehicle's own reference: an in-session
        # baseline is good enough for alarms, too rough for 5 % shifts.
        if not values.get("powerW"):
            state["cu"] = state["cl"] = 0.0
        if state["cu"] > h:
            emit("power_high", "warning", p_est, steady, sigma)
            state["cu"] = 0.0
        if state["cl"] > h:
            emit("power_low", "warning", p_est, steady, sigma)
            state["cl"] = 0.0
        if steady and p_est >= POWER_ALARM_RATIO * steady and _streak(state, "power_est", True) >= 2:
            emit("power_high", "alarm", p_est, steady, sigma)
        elif p_est < POWER_ALARM_RATIO * steady:
            _streak(state, "power_est", False)

    # --- plug temperature
    if temp is not None:
        if state.get("t0") is None:
            state["t0"] = temp
        state["tmax"] = max(_num(state.get("tmax")) or temp, temp)
        if _streak(state, "temp_abs", temp >= TEMP_WARN_C) >= 2:
            emit("temperature_high", "warning", temp)
        rise = values.get("riseC")
        if rise is not None:
            expected = rise * (1 - math.exp(-elapsed / 60.0 / max(1.0, values["tauMin"])))
            residual = (temp - state["t0"]) - expected
            z = residual / values["riseSigmaC"]
            if _streak(state, "temp_alarm", z >= TEMP_ALARM_Z and residual >= TEMP_ALARM_FLOOR_C) >= 2:
                emit("temperature_rise", "alarm", temp - state["t0"], expected, values["riseSigmaC"])
            elif _streak(state, "temp_warn", z >= SENSITIVITY.get(
                    ctx.get("sensitivity"), SENSITIVITY["balanced"])["tempWarnZ"]) >= 2:
                emit("temperature_rise", "warning", temp - state["t0"], expected, values["riseSigmaC"])

    # --- voltage outside the recommended band
    if volt:
        if _streak(state, "volt", not VOLT_MIN <= volt <= VOLT_MAX) >= 2:
            emit("voltage", "warning", volt)

    # --- energy: full power when the battery should already be full
    start = _num(ctx.get("startSoc"))
    wh_pct = _num(ctx.get("whPerPct"))
    tapering = power < STEADY_RATIO * (steady or peak or 1) or (p_est is not None and steady and p_est < STEADY_RATIO * steady)
    if start is not None and wh_pct and not tapering and power >= IDLE_W:
        gauge = GAUGE_SIGMA_PTS.get(str(ctx.get("trust") or "low"), GAUGE_SIGMA_PTS["low"])
        def bound(n):
            return (100.0 - start + n * gauge) * wh_pct * (1 + n * CAPACITY_SIGMA)
        if energy >= bound(ENERGY_ALARM_SIGMAS):
            emit("energy_excess", "alarm", energy, (100.0 - start) * wh_pct)
        elif energy >= bound(ENERGY_WARN_SIGMAS):
            emit("energy_excess", "warning", energy, (100.0 - start) * wh_pct)

    # --- taper seen (a real full tail) vs the scooter no longer drawing
    if steady and IDLE_W * 2 <= power <= 0.7 * max(peak, steady):
        state["taper"] = True
    if power < IDLE_W and peak >= 150:
        idle_since = _num(state.get("idle")) or now
        state["idle"] = idle_since
        if now - idle_since >= IDLE_HOLD_S and not state.get("taper") and start is not None and wh_pct:
            needed = (100.0 - start) * wh_pct
            if energy < 0.8 * needed:
                emit("idle_midway", "warning", energy, needed)
        # charging -> off -> charging cycles
        if state.get("was_on"):
            state["drops"] = [t for t in state.get("drops", []) if now - t <= UNSTABLE_WINDOW_S] + [now]
        state["was_on"] = False
    else:
        state["idle"] = None
        if steady and power >= 0.8 * steady:
            if state.get("was_on") is False:
                drops = [t for t in state.get("drops", []) if now - t <= UNSTABLE_WINDOW_S]
                state["drops"] = drops
                if len(drops) >= UNSTABLE_ALARM:
                    emit("unstable", "alarm", len(drops))
                elif len(drops) >= UNSTABLE_WARN:
                    emit("unstable", "warning", len(drops))
            state["was_on"] = True
    return state, out


def live_level(events: list[dict] | dict) -> str:
    """Worst live (non-shadow) level among the events, or 'normal'."""
    items = events.values() if isinstance(events, dict) else events
    worst = "normal"
    for event in items:
        if event.get("shadow") or event.get("level") == "info":
            continue
        if worst == "normal" or _rank(event["level"]) > _rank(worst):
            worst = event["level"]
    return worst


# ---------------------------------------------------- process and features

def _samples(samples) -> list[dict]:
    rows = []
    for item in samples or []:
        t = _num(item.get("t")) if isinstance(item, dict) else None
        if t is None:
            continue
        rows.append({"t": t, "p": _num(item.get("p")) or 0.0, "wh": _num(item.get("wh")),
                     "v": _num(item.get("v")), "temp": _num(item.get("temp_shelly")),
                     "bm": _num(item.get("bm"))})
    rows.sort(key=lambda r: r["t"])
    return rows


def _energy_power(rows, start, end) -> float | None:
    inside = [r for r in rows if start <= r["t"] <= end and r["wh"] is not None]
    if len(inside) < 2 or inside[-1]["t"] - inside[0]["t"] < 0.8 * min(WINDOW_S, end - start):
        return None
    return (inside[-1]["wh"] - inside[0]["wh"]) * 3600.0 / (inside[-1]["t"] - inside[0]["t"])


def session_features(samples) -> dict:
    """Numbers of one session's curve. Steady power comes from the energy
    counter (the Cloud's apower is frozen for hours), from the part where the
    charger draws > 300 W, 10 minutes trimmed at each end."""
    rows = _samples(samples)
    out: dict = {"points": len(rows)}
    if len(rows) < 2:
        return out
    duration = rows[-1]["t"] - rows[0]["t"]
    out["durationMin"] = round(duration / 60.0, 1)
    out["coverage"] = round(min(1.0, len(rows) / max(1, math.ceil(duration / 60.0) + 1)), 3)
    gaps = [b["t"] - a["t"] for a, b in zip(rows, rows[1:])]
    out["maxGapMin"] = round(max(gaps) / 60.0, 1)
    out["gapMinutes"] = round(sum(g for g in gaps if g > STALE_S) / 60.0, 1)
    if rows[-1]["wh"] is not None:
        out["energyWh"] = round(rows[-1]["wh"], 1)
    steady = [r for r in rows if r["p"] > 300]
    if len(steady) >= 5:
        t0, t1 = steady[0]["t"] + WINDOW_S, steady[-1]["t"] - WINDOW_S
        plateau = _energy_power(rows, t0, t1)
        if plateau:
            out["plateauW"] = round(plateau, 1)
            windows, start = [], t0
            while start + BLOCK_S <= t1:
                value = _energy_power(rows, start, start + BLOCK_S)
                if value is not None:
                    windows.append(value)
                start += BLOCK_S
            noise = _mad_sigma(windows)
            if noise is not None:
                out["windowNoiseW"] = round(noise, 1)
            minutes = [r["bm"] * 60 for r in rows if r["bm"] is not None and t0 <= r["t"] <= t1]
            if len(minutes) >= 10:
                out["minuteNoiseW"] = round(_mad_sigma(minutes), 1)
    # standby after a real taper: the tail below 15 W
    peak = max(r["p"] for r in rows)
    tapered = any(IDLE_W * 2 <= r["p"] <= 0.7 * peak for r in rows)
    if tapered and peak >= 150:
        tail = [r["p"] for r in rows if 0 < r["p"] < IDLE_W and r["t"] > steady[-1]["t"]] if steady else []
        if tail:
            out["standbyW"] = round(statistics.median(tail), 2)
    temps = [(r["t"], r["temp"]) for r in rows if r["temp"] is not None]
    if temps:
        out["tempStartC"] = temps[0][1]
        out["tempMaxC"] = max(t for _, t in temps)
        rise = out["tempMaxC"] - out["tempStartC"]
        if duration >= 3600 and rise > 0:
            out["riseC"] = round(rise, 1)
            target = temps[0][1] + 0.632 * rise
            reached = next((t for t, value in temps if value >= target), None)
            if reached is not None:
                out["tauMin"] = round(max(1.0, (reached - temps[0][0]) / 60.0), 1)
    volts = [r["v"] for r in rows if r["v"]]
    if volts:
        out["voltageMeanV"] = round(statistics.fmean(volts), 1)
        out["voltageMinV"] = round(min(volts), 1)
    return out


def phases(samples) -> list[dict]:
    """The charging process: startup, steady, taper, full/standby, idle
    (no taper), gap. Segments of consecutive points with the same phase."""
    rows = _samples(samples)
    if not rows:
        return []
    peak = max(r["p"] for r in rows)
    steady_seen = taper_seen = False
    labels = []
    for index, r in enumerate(rows):
        if index and r["t"] - rows[index - 1]["t"] > STALE_S:
            labels.append(("gap", rows[index - 1]["t"], r["t"], None))
        if r["p"] >= 0.9 * peak and peak >= 150:
            steady_seen = True
            phase = "steady"
        elif r["p"] < IDLE_W:
            phase = "standby" if taper_seen else ("idle" if steady_seen else "startup")
        elif steady_seen:
            taper_seen = taper_seen or r["p"] <= 0.85 * peak
            phase = "taper" if taper_seen else "steady"
        else:
            phase = "startup"
        labels.append((phase, r["t"], r["t"], r))
    out: list[dict] = []
    for phase, start, end, row in labels:
        if out and out[-1]["phase"] == phase and phase != "gap":
            out[-1]["end"] = end
            if row and row["wh"] is not None:
                out[-1]["_wh1"] = row["wh"]
            continue
        segment = {"phase": phase, "start": start, "end": end}
        if row and row["wh"] is not None:
            segment["_wh0"] = segment["_wh1"] = row["wh"]
        if out and "_wh1" in out[-1] and row and row["wh"] is not None:
            segment["_wh0"] = out[-1]["_wh1"]
        out.append(segment)
    for segment in out:
        segment["minutes"] = round((segment["end"] - segment["start"]) / 60.0, 1)
        if "_wh0" in segment:
            segment["energyWh"] = round(segment.pop("_wh1") - segment.pop("_wh0"), 1)
        segment.pop("_wh0", None)
        segment.pop("_wh1", None)
    return out


# ------------------------------------------------------------------ score

def _band_score(z: float | None) -> float | None:
    """100 inside 2 sigma, minus 25 per sigma beyond, never below 0."""
    if z is None:
        return None
    return max(0.0, 100.0 - 25.0 * max(0.0, abs(z) - 2.0))


def components(features: dict, events: list[dict], ref: dict | None, *,
               wh_per_pct_obs: float | None = None, wh_per_pct_ref: float | None = None,
               wh_sigma_pct: float | None = None) -> dict:
    """Normal, efficiency and monitoring parts (habits comes from the API)."""
    values = reference_values(ref)
    duration = max(1.0, float(features.get("durationMin") or 1.0))
    bad = 0.0
    for event in events:
        if event.get("shadow") or event.get("level") not in ("warning", "alarm"):
            continue
        span = max(60.0, (_num(event.get("lastAt")) or 0) - (_num(event.get("startedAt")) or 0))
        bad += span / 60.0
    normal = round(100.0 * max(0.0, 1.0 - min(bad, duration) / duration), 1)
    parts = []
    if wh_per_pct_obs and wh_per_pct_ref and wh_sigma_pct:
        parts.append(_band_score((wh_per_pct_obs / wh_per_pct_ref - 1.0) * 100.0 / wh_sigma_pct))
    if features.get("standbyW") is not None and values.get("standbyW") is not None:
        parts.append(_band_score((features["standbyW"] - values["standbyW"]) / values["standbySigmaW"]))
    parts = [p for p in parts if p is not None]
    efficiency = round(min(parts), 1) if parts else None
    coverage = features.get("coverage")
    monitoring = round(100.0 * float(coverage), 1) if coverage is not None else None
    return {"normal": normal, "efficiency": efficiency, "monitoring": monitoring}


def overall(parts: dict, events: list[dict]) -> dict:
    """Equal-weight mean of the parts that have a number; at most 40 with an
    alarm, 70 with a warning (owner's choice)."""
    numbers = [float(v) for v in parts.values() if v is not None]
    if not numbers:
        return {"score": None, "label": None, "cap": None}
    score = sum(numbers) / len(numbers)
    level = live_level(events)
    cap = 40.0 if level == "alarm" else 70.0 if level == "warning" else None
    if cap is not None:
        score = min(score, cap)
    score = round(score)
    label = "Tốt" if score >= 80 else "Khá" if score >= 60 else "Cần chú ý"
    return {"score": score, "label": label, "cap": cap}


def session_report(samples, events: list[dict], ref: dict | None, **efficiency) -> dict:
    features = session_features(samples)
    parts = components(features, events, ref, **efficiency)
    return {"version": VERSION, "features": features, "phases": phases(samples),
            "components": parts, "level": live_level(events)}
