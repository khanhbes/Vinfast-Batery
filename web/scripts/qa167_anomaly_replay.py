"""QA 167: replay the owner's exported sessions through the anomaly detector.

    python web/scripts/qa167_anomaly_replay.py charge-sessions.local.json [--ledger charge-ledger.local.json]

Runs the same ``charge_anomaly.step`` the server runs, read by read (each
stored ~1-minute point), oldest session first, learning the vehicle's
reference as it goes. Prints per session: events, the process, features and
the score parts; then the noise measured, to calibrate the priors. Old exports
have only [t, p, wh] points: temperature and voltage rules then stay silent.
"""
from __future__ import annotations

import argparse
import json
import os
import statistics
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from shelly import charge_anomaly as ca  # noqa: E402


def _points(session) -> list[dict]:
    out = []
    for item in session.get("curve") or []:
        if isinstance(item, dict):
            out.append(item)
        elif isinstance(item, list) and len(item) >= 3:
            out.append({"t": item[0], "p": item[1], "wh": item[2]})
    return out


def replay(sessions, wh_per_pct=None, warnings_enabled=True):
    ref = ca.empty_reference()
    rows = []
    for session in sorted(sessions, key=lambda s: str(s.get("created_at"))):
        points = _points(session)
        if len(points) < 5:
            continue
        ctx = {"startedAt": points[0]["t"], "startSoc": session.get("start_soc"),
               "trust": session.get("gauge_trust_level") or "low", "whPerPct": wh_per_pct,
               "warningsLive": ca.warnings_live(ref, warnings_enabled)}
        state, raised = {}, []
        for point in points:
            read = {"relay": True, "powerW": point.get("p"), "energyWh": point.get("wh"),
                    "voltageV": point.get("v"), "tempC": point.get("temp_shelly"),
                    "minuteWh": point.get("bm"), "minuteTs": point.get("mts"), "errors": point.get("err")}
            state, new = ca.step(state, read, ref, ctx, float(point["t"]))
            raised.extend(new)
        events = list(state.get("events", {}).values())
        report = ca.session_report(points, events, ref)
        normal = all(e["level"] != "alarm" for e in events)
        ref = ca.update_reference(ref, report["features"], normal=normal, at=str(session.get("created_at")))
        rows.append((session, report, events))
    return rows, ref


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("sessions")
    parser.add_argument("--ledger")
    args = parser.parse_args(argv)
    sys.stdout.reconfigure(encoding="utf-8")
    data = json.load(open(args.sessions, encoding="utf-8"))
    wh = None
    if args.ledger:
        wh = (json.load(open(args.ledger, encoding="utf-8")).get("learned") or {}).get("whPerPct")
    rows, ref = replay(data.get("sessions") or [], wh_per_pct=wh)
    alarms = warnings = 0
    for session, report, events in rows:
        f, parts = report["features"], report["components"]
        overall = ca.overall(dict(parts, habits=None), events)
        print(f"\n{str(session.get('created_at'))[:16]}  {session.get('stop_reason')}  "
              f"{session.get('start_soc')}→{session.get('actual_end_soc')}%  "
              f"điểm {overall['score']} ({overall['label']})  {parts}")
        print("  " + " | ".join(f"{p['phase']} {p['minutes']}m" for p in report["phases"]))
        print("  " + ", ".join(f"{k}={f[k]}" for k in ("plateauW", "windowNoiseW", "standbyW",
                                                    "coverage", "maxGapMin", "energyWh") if k in f))
        for event in events:
            tag = " (ngầm)" if event.get("shadow") else ""
            print(f"  [{event['level']}{tag}] {event['kind']}: {event['message']}")
            alarms += event["level"] == "alarm"
            warnings += event["level"] == "warning"
    values = ca.reference_values(ref)
    print(f"\nPhiên: {len(rows)} · cảnh báo {warnings} · báo động {alarms}")
    print("Mức tham chiếu cuối:", {k: round(v, 2) if isinstance(v, float) else v for k, v in values.items()})
    noises = [r[1]["features"].get("windowNoiseW") for r in rows if r[1]["features"].get("windowNoiseW")]
    if noises:
        print(f"Nhiễu cửa sổ 10 phút: trung vị {statistics.median(noises):.1f} W, lớn nhất {max(noises):.1f} W")


if __name__ == "__main__":
    main()
