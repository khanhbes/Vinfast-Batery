"""QA 170 group 2: Thói quen sạc showed 8 figures of one weight. Each comment
about a figure names it ("stat"), so the app lifts the one a warning is about
instead of guessing which number is worrying."""
from __future__ import annotations

from shelly.habits import charge_habits

from tests.test_qa140_habits import NOW, _session


def test_a_warning_names_the_figure_it_is_about():
    sessions = [_session(d, 7, 8, 100, reason="battery_full") for d in range(1, 12)]
    out = charge_habits(sessions, now=NOW)
    warned = {c.get("stat") for c in out["comments"] if c["level"] == "warn"}
    # Deep discharges: 11 of 11 charges began under 15%.
    assert "lowStartShare" in warned
    # Every key named is a figure the app shows.
    assert {c.get("stat") for c in out["comments"]} - {None} <= set(out["stats"])


def test_good_habits_name_their_figures_without_warnings():
    sessions = [_session(d, 21, 30, 85) for d in range(1, 15, 2)]
    out = charge_habits(sessions, now=NOW, wh_per_pct=26, power_w=440)
    assert all(c["level"] != "warn" for c in out["comments"])
    stats = {c.get("stat") for c in out["comments"]}
    assert {"fullShare", "lowStartShare"} <= stats
