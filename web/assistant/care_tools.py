"""Pinova Bot reads the vehicle's care (QA 172 GĐ4): Giám sát sạc and Bảo dưỡng.

The readers take the uid of the signed-in owner (the request's token) and
the vehicle id the app sends; a vehicle of another account reads as None and
the tool says it cannot see it. The briefs keep what the model needs and
never make a number up: no ODO means no km left, no milestone means none.
"""
from __future__ import annotations

from datetime import date, datetime, timedelta, timezone

_VN = timezone(timedelta(hours=7))


def _vn_time(value) -> str | None:
    """"01/12 21:05" in Vietnam time, like the history the model reads."""
    if isinstance(value, (int, float)):
        moment = datetime.fromtimestamp(value, _VN)
    elif isinstance(value, datetime):
        moment = value if value.tzinfo else value.replace(tzinfo=timezone.utc)
    else:
        try:
            moment = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        except ValueError:
            return None
        if moment.tzinfo is None:
            moment = moment.replace(tzinfo=timezone.utc)
    return moment.astimezone(_VN).strftime("%d/%m %H:%M")


# -- Giám sát sạc (QA 167/168) ------------------------------------------------

LEVEL_TEXT = {"warning": "cảnh báo", "alarm": "báo động"}
# The screen's words (charge_monitor_screen.dart).
SENSITIVITY_TEXT = {"low": "Ít báo nhầm", "balanced": "Cân bằng", "high": "Nhạy"}
KIND_TEXT = {
    "power": "Công suất lệch mức thường",
    "temperature": "Ổ cắm nóng bất thường",
    "voltage": "Điện áp ngoài vùng khuyến nghị",
    "unstable": "Sạc chập chờn",
    "idle": "Xe ngừng nhận điện giữa chừng",
    "energy": "Sạc nhiều điện hơn dự kiến",
}
MONITOR_EVENTS = 5
MONITOR_SCORES = 5


def monitor_brief(result: dict | None, *, scores_allowed: bool) -> dict:
    """What the model needs from Giám sát sạc. Status, settings, warnings and
    alarms go to every plan (QA 167/168: never locked behind a plan); the
    score of each charge only when the plan has ``charge_report`` and the
    service sent it (``full``)."""
    if not isinstance(result, dict):
        return {"error": "unavailable"}
    status = result.get("status") or {}
    settings = result.get("settings") or {}
    kinds = settings.get("kinds") or {}
    brief: dict = {
        "evaluatedSessions": status.get("evaluated"),
        "sessionsNeeded": status.get("required"),
        "learning": bool(status.get("learning")),
        "learningAllowed": status.get("learningAllowed") is not False,
        "warningsOn": settings.get("warnings") is not False,
        "warningsLive": bool(status.get("warningsLive")),
        "charging": bool(status.get("charging")),
        "sensitivity": SENSITIVITY_TEXT.get(settings.get("sensitivity"), SENSITIVITY_TEXT["balanced"]),
        "mutedKinds": [KIND_TEXT[name] for name in KIND_TEXT if kinds.get(name) is False],
        "quietHours": settings.get("quietHours"),
        "alarmsAlwaysOn": True,
    }
    if status.get("charging") and status.get("activeLevel") in LEVEL_TEXT:
        brief["activeLevel"] = LEVEL_TEXT[status["activeLevel"]]
    events = []
    for event in (result.get("events") or [])[:MONITOR_EVENTS]:
        if not isinstance(event, dict) or event.get("level") not in LEVEL_TEXT:
            continue
        item = {"level": LEVEL_TEXT[event["level"]], "message": str(event.get("message") or "")[:200],
                "at": _vn_time(event.get("at")) if event.get("at") else None}
        if event.get("action") == "cut":
            item["cut"] = True
        if event.get("shadow"):
            item["recordedOnly"] = True  # learning period: kept, not sent
        events.append({key: value for key, value in item.items() if value is not None})
    brief["events"] = events
    if not events:
        brief["note"] = "Chưa có cảnh báo hay báo động nào ở các phiên gần đây."
    full = bool(result.get("full")) and scores_allowed
    brief["full"] = full
    scores = result.get("scores") if full else None
    if isinstance(scores, dict):
        recent = [{"at": _vn_time(item.get("at")) if item.get("at") else None, "score": item.get("score")}
                  for item in (scores.get("items") or [])[:MONITOR_SCORES]
                  if isinstance(item, dict) and item.get("score") is not None]
        brief["scores"] = {"average": scores.get("average"), "recent": recent}
    return brief


def monitor_reader(service):
    """``(uid, vehicle_id) -> view | None`` over the Shelly service's
    Giám sát sạc (it checks the vehicle belongs to ``uid``)."""
    from shelly.service import SmartChargeError

    def read(uid: str, vehicle_id: str) -> dict | None:
        try:
            return service.charge_monitor(uid, vehicle_id)
        except SmartChargeError as error:
            if error.code == "vehicleForbidden":
                return None
            raise

    return read


# -- Bảo dưỡng (QA 154/155, 170) -----------------------------------------------

# MaintenanceTaskModel (app): due by km or by the appointment, whichever
# comes first. tests/fixtures/maintenance_vectors.json keeps the two equal.
DUE_SOON_KM = 200
DUE_SOON_DAYS = 7
# The Bảo dưỡng screen reads at most this many milestones of a vehicle
# (MaintenanceRepository.watchMaintenanceTasks).
READ_CAP = 300
PENDING_MAX = 8
DONE_MAX = 3
REMINDERS_MAX = 5

# VinFastSchedule (vinfast_service_catalog.dart): the Feliz S handbook.
FIRST_VISIT_KM = 1000
INTERVAL_KM = 5000
INTERVAL_MONTHS = 6
SCHEDULE_SOURCE = "sổ hướng dẫn sử dụng VinFast Feliz S, mục 6.1.2"
STATUS_TEXT = {"overdue": "quá hạn", "dueSoon": "sắp đến hạn", "upcoming": "chưa đến hạn"}
REMINDER_KINDS = {"maintenance": "bảo dưỡng", "warranty": "bảo hành", "appointment": "lịch hẹn"}


def schedule_applies(model_name) -> bool:
    """QA 170 R-57: only Feliz models get the handbook's schedule."""
    return "feliz" in str(model_name or "").lower()


def nearest_visit(odo: int) -> int:
    if odo <= (FIRST_VISIT_KM + INTERVAL_KM) // 2:
        return FIRST_VISIT_KM
    milestone = ((odo + INTERVAL_KM // 2) // INTERVAL_KM) * INTERVAL_KM
    return INTERVAL_KM if milestone < INTERVAL_KM else milestone


def visit_after(milestone: int) -> int:
    return INTERVAL_KM if milestone < INTERVAL_KM else (milestone // INTERVAL_KM + 1) * INTERVAL_KM


def proposed_visit(current_odo: int, last_done_odo: int | None = None) -> int:
    """The periodic visit to plan now (VinFastSchedule.proposed)."""
    here = nearest_visit(current_odo)
    if last_done_odo is None:
        return here
    following = visit_after(nearest_visit(last_done_odo))
    return here if here > following else following


def _int(value) -> int:
    """MaintenanceTaskModel._safeParseInt: int, float or text, else 0."""
    if isinstance(value, bool):
        return 0
    if isinstance(value, (int, float)):
        return int(value)
    try:
        return int(str(value))
    except (TypeError, ValueError):
        return 0


def _optional_int(value) -> int | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value < 0:
        return None
    return round(value)


def local_day(value) -> date | None:
    """The day of a date in Vietnam (the app reads it with toLocal())."""
    if value is None or value == "":
        return None
    if isinstance(value, datetime):
        moment = value
    elif isinstance(value, date):
        return value
    else:
        try:
            moment = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        except ValueError:
            return None
    if moment.tzinfo is None:
        return moment.date()  # a local time already
    return moment.astimezone(_VN).date()


def _today(now: datetime) -> date:
    return now.astimezone(_VN).date() if now.tzinfo else now.date()


def days_until(scheduled, now: datetime) -> int | None:
    """Whole days from now to the appointment, negative once it passed."""
    day = local_day(scheduled)
    return None if day is None else (day - _today(now)).days


def urgency(task: dict, odo: int | None, now: datetime) -> str:
    """completed, overdue, dueSoon or upcoming (MaintenanceTaskModel.urgency
    with ``now``, QA 154). An unknown ODO judges the appointment only."""
    if task.get("isCompleted") is True:
        return "completed"
    target = _int(task.get("targetOdo"))
    days = days_until(task.get("scheduledDate"), now)
    if (odo is not None and odo >= target) or (days is not None and days < 0):
        return "overdue"
    if (odo is not None and odo >= target - DUE_SOON_KM) or (days is not None and days <= DUE_SOON_DAYS):
        return "dueSoon"
    return "upcoming"


def _milestone(task: dict, odo: int | None, now: datetime, state: str) -> dict:
    target = _int(task.get("targetOdo"))
    item = {"title": str(task.get("title") or "")[:80] or "Mốc bảo dưỡng", "status": STATUS_TEXT[state]}
    if target > 0:
        item["targetOdoKm"] = target
        if odo is not None:
            item["remainingKm"] = target - odo
    day = local_day(task.get("scheduledDate"))
    if day is not None:
        item["appointment"] = day.strftime("%d/%m/%Y")
        item["daysUntil"] = (day - _today(now)).days
    if task.get("serviceType") == "inspection":
        item["periodic"] = True
    return item


def maintenance_brief(data: dict | None, *, now: datetime) -> dict:
    """Milestones of the vehicle with their state, the latest done ones, the
    reminders and, for a Feliz, the handbook's schedule. Nothing else."""
    if not isinstance(data, dict):
        return {"error": "unavailable"}
    odo = data.get("odoKm")
    odo = odo if isinstance(odo, int) and odo >= 0 else None
    tasks = [task for task in data.get("tasks") or [] if isinstance(task, dict)]
    rank = {"overdue": 0, "dueSoon": 1, "upcoming": 2}
    pending, done = [], []
    for task in tasks:
        state = urgency(task, odo, now)
        if state == "completed":
            done.append(task)
        else:
            pending.append((rank[state], _int(task.get("targetOdo")), _milestone(task, odo, now, state)))
    pending.sort(key=lambda item: (item[0], item[1]))
    brief: dict = {
        "odoKm": odo,
        "rule": f"Đến hạn theo km hoặc theo ngày hẹn, cái nào tới trước; sắp đến hạn khi còn {DUE_SOON_KM} km "
                f"hoặc {DUE_SOON_DAYS} ngày.",
        "milestones": [item for _, _, item in pending[:PENDING_MAX]],
    }
    if odo is None:
        brief["odoNote"] = "Xe chưa có ODO: không tính được số km còn lại, chỉ xét ngày hẹn."
    if not tasks:
        brief["note"] = "Xe này chưa có mốc bảo dưỡng nào trong app."

    def done_key(task):
        day = local_day(task.get("completedDate"))
        return (day or date.min, _int(task.get("completedOdo") or task.get("targetOdo")))

    done.sort(key=done_key, reverse=True)
    brief["done"] = []
    for task in done[:DONE_MAX]:
        item = {"title": str(task.get("title") or "")[:80] or "Mốc bảo dưỡng"}
        at_km = _optional_int(task.get("completedOdo"))
        if at_km is not None:
            item["doneAtKm"] = at_km
        day = local_day(task.get("completedDate"))
        if day is not None:
            item["doneOn"] = day.strftime("%d/%m/%Y")
        cost = _optional_int(task.get("costVnd"))
        if cost is not None:
            item["costVnd"] = cost
        brief["done"].append(item)

    reminders = []
    for reminder in data.get("reminders") or []:
        if not isinstance(reminder, dict) or reminder.get("state") == "cancelled":
            continue
        day = local_day(reminder.get("dueDate"))
        if day is None:
            continue
        reminders.append((day, {"kind": REMINDER_KINDS.get(reminder.get("kind"), "lịch hẹn"),
                                "title": str(reminder.get("title") or "")[:80],
                                "date": day.strftime("%d/%m/%Y"), "daysUntil": (day - _today(now)).days}))
    reminders.sort(key=lambda item: item[0])
    upcoming = [item for day, item in reminders if item["daysUntil"] >= 0]
    brief["reminders"] = (upcoming or [item for _, item in reminders][-1:])[:REMINDERS_MAX]

    if schedule_applies(data.get("model")):
        schedule = {"firstVisitKm": FIRST_VISIT_KM, "intervalKm": INTERVAL_KM,
                    "intervalMonths": INTERVAL_MONTHS, "source": SCHEDULE_SOURCE}
        periodic_pending = any(task.get("serviceType") == "inspection" and task.get("isCompleted") is not True
                               for task in tasks)
        if odo is not None and not periodic_pending:
            visits = [task for task in done if task.get("serviceType") == "inspection"]
            last = visits[0] if visits else None
            last_odo = None
            if last is not None:
                last_odo = _optional_int(last.get("completedOdo"))
                if last_odo is None:
                    last_odo = _int(last.get("targetOdo")) or None
            schedule["proposedVisitKm"] = proposed_visit(odo, last_odo)
        brief["standardSchedule"] = schedule
    else:
        brief["standardSchedule"] = None
        brief["scheduleNote"] = "Lịch chuẩn trong app chỉ cho dòng Feliz; xe này theo mốc người dùng tự thêm."
    return brief


def maintenance_reader(db, vehicle_for_owner):
    """``(uid, vehicle_id) -> {odoKm, model, tasks, reminders} | None``.

    ``vehicle_for_owner`` is the Shelly repository's check (the vehicle's
    ``ownerUid`` is the uid, not deleted or archived). Milestones are read as
    the Bảo dưỡng screen reads them (owner, vehicle, not deleted), ordered
    by the target ODO; reminders are the account's own sub-collection."""

    def read(uid: str, vehicle_id: str) -> dict | None:
        vehicle = vehicle_for_owner(uid, vehicle_id)
        if not vehicle:
            return None
        odo = vehicle.get("currentOdo")
        # The Bảo dưỡng screen's rule: 0 km is an ODO nobody entered yet.
        known = (vehicle.get("hasOdoData") is not False and not isinstance(odo, bool)
                 and isinstance(odo, (int, float)) and odo > 0)
        # VehicleModel.modelName: the VinFast model, else the vehicle's name.
        model = str(vehicle.get("vinfastModelName") or "").strip() or str(vehicle.get("vehicleName") or "").strip()
        out = {"odoKm": int(odo) if known else None, "model": model, "tasks": [], "reminders": []}
        if db is None:
            return out
        owned = (db.collection("MaintenanceTasks")
                 .where("ownerUid", "==", uid).where("vehicleId", "==", vehicle_id)
                 .where("isDeleted", "==", False))
        try:  # firestore.indexes.json: ownerUid, vehicleId, isDeleted, targetOdo
            docs = list(owned.order_by("targetOdo").limit(READ_CAP).stream())
        except Exception:
            # Without that index: the screen's own query (QA 171 E1, equality
            # filters, at most 300 per vehicle), sorted here like the screen.
            docs = list(owned.limit(READ_CAP).stream())
        tasks = [{"id": doc.id, **(doc.to_dict() or {})} for doc in docs]
        out["tasks"] = sorted(tasks, key=lambda task: _int(task.get("targetOdo")))
        reminders = (db.collection("users").document(uid).collection("reminders")
                     .order_by("dueDate", direction="DESCENDING").limit(60))
        out["reminders"] = [item for item in (doc.to_dict() or {} for doc in reminders.stream())
                            if item.get("vehicleId") == vehicle_id]
        return out

    return read
