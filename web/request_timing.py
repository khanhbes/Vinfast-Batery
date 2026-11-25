"""QA 170 R-04: step times for slow requests, added to the request's one
``[access]`` log line (checkout took 15.6 s, onboarding commit 6.5 s, and
the log could not say which step). Outside a request it does nothing."""
from __future__ import annotations

import time


def mark(step: str) -> None:
    """Record that ``step`` finished, in ms since the request started."""
    try:
        from flask import g, has_request_context
        if not has_request_context():
            return
        started = getattr(g, "request_started", None)
        if started is None:
            return
        marks = getattr(g, "timing_marks", None)
        if marks is None:
            marks = g.timing_marks = []
        if len(marks) < 20:
            marks.append([step, int((time.perf_counter() - started) * 1000)])
    except Exception:
        pass


def marks() -> list | None:
    try:
        from flask import g, has_request_context
        return getattr(g, "timing_marks", None) if has_request_context() else None
    except Exception:
        return None
