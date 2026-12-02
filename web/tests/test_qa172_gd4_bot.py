"""QA 172 GĐ4: Pinova Bot reads Giám sát sạc and Bảo dưỡng, opens Tiện ích,
Giám sát sạc and AI cá nhân, and the basic mode on the phone answers from the
same guide (docs/specs/BATTERYBOT_ASSISTANT.md, section 8)."""
from __future__ import annotations

import json
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

from assistant import care_tools
from assistant import engine as bot
from assistant import knowledge
from assistant.knowledge import KnowledgeBase
from assistant.schemas import CORE_CHARTER_LAYER_TEXT, default_tool_definitions
from assistant.tips import TipStore
from billing.entitlements import EntitlementService
from shelly import push_notifications
from tests.test_assistant import CONTEXT, engine
from tests.test_qa129_fixes import _Db
from tests.test_qa167_service import _curve, _running

ROOT = Path(__file__).resolve().parents[2]
# The API test image (web/Dockerfile.api-tests) has no app folder: the checks
# against the app's files run in the repository only, like QA 163's tips.
HAS_APP = (ROOT / "app").is_dir()
FIXTURES = Path(__file__).resolve().parent / "fixtures"
_VN = timezone(timedelta(hours=7))
NOW = datetime(2026, 12, 1, 10, 0, tzinfo=_VN)


def _vectors(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


def _tool_response(eng, name: str) -> dict:
    """What the server answered the model for ``name`` in the last round."""
    for turn in eng.gemini.calls[-1]["contents"]:
        for part in turn["parts"]:
            response = part.get("functionResponse")
            if response and response["name"] == name:
                return response["response"]
    raise AssertionError(f"{name} was not answered")


def _ask(tool: str, uid: str = "owner", *, context=None, **kwargs):
    eng, _ = engine([[{"functionCall": {"name": tool, "args": {}}}], [{"text": "ok"}]],
                    clock=lambda: NOW, **kwargs)
    eng.chat(uid, "hỏi", [], context or {**CONTEXT, "vehicleId": "car"})
    return _tool_response(eng, tool)


# -- the two tools in the matrix and the charter -------------------------------

@pytest.mark.parametrize("name", ["get_charge_monitor", "get_maintenance"])
def test_both_tools_read_on_every_plan(name):
    tool = next(item for item in default_tool_definitions() if item["name"] == name)
    assert tool["executionSide"] == "server" and tool["riskLevel"] == 1
    assert tool["allowedTiers"] == ["free", "pro", "ultra"]
    assert name in {item["name"] for item in bot.SERVER_TOOLS} and name in bot.TOOL_STATUS
    assert f"→ {name}" in CORE_CHARTER_LAYER_TEXT


def test_the_charter_keeps_warnings_free_and_scores_pro():
    rule = next(line for line in CORE_CHARTER_LAYER_TEXT.splitlines() if "get_charge_monitor" in line)
    assert "mọi gói" in rule and "Pro" in rule and "odoKm" in rule and "Feliz" in rule
    assert "chưa biết loại pin thì nói cả hai trường hợp" in CORE_CHARTER_LAYER_TEXT


# -- Giám sát sạc -----------------------------------------------------------------

def _monitor_with_a_warning(monkeypatch):
    service, repo, _provider, _clock, session_id, _sent = _running(monkeypatch)
    session = repo.get_session("owner", session_id)
    session.telemetry_samples = _curve()
    session.energy_used_wh = 880.0
    session.anomaly_events = [{"kind": "voltage", "level": "warning", "message": "Điện áp 196 V.",
                               "shadow": False, "action": "none"}]
    repo.save_session("owner", session)
    return service


def test_free_hears_the_warnings_and_pro_also_the_scores(monkeypatch):
    service = _monitor_with_a_warning(monkeypatch)
    reader = care_tools.monitor_reader(service)
    billing = EntitlementService(enforced=True)

    free = _ask("get_charge_monitor", monitor_reader=reader, entitlements=billing)
    assert [{k: v for k, v in event.items() if k != "at"} for event in free["events"]] == [
        {"level": "cảnh báo", "message": "Điện áp 196 V."}]
    assert re.fullmatch(r"\d\d/\d\d \d\d:\d\d", free["events"][0]["at"])
    assert free["full"] is False and "scores" not in free
    assert free["alarmsAlwaysOn"] is True and free["sensitivity"] == "Cân bằng"
    assert free["learning"] is False and free["warningsOn"] is True and free["mutedKinds"] == []

    billing.grant("owner", "pro", period="month")
    pro = _ask("get_charge_monitor", monitor_reader=reader, entitlements=billing)
    assert pro["full"] is True and pro["scores"]["recent"]
    assert all(set(item) == {"at", "score"} for item in pro["scores"]["recent"])
    assert pro["events"] == free["events"]


def test_a_free_service_view_never_carries_scores(monkeypatch):
    service = _monitor_with_a_warning(monkeypatch)
    service.entitlements = type("E", (), {"allows": staticmethod(lambda uid, feature: feature != "charge_report")})()
    brief = _ask("get_charge_monitor", monitor_reader=care_tools.monitor_reader(service))
    assert brief["full"] is False and "scores" not in brief and brief["events"]


def test_the_monitor_of_another_account_is_not_read(monkeypatch):
    service = _monitor_with_a_warning(monkeypatch)
    reader = care_tools.monitor_reader(service)
    assert reader("intruder", "car") is None
    brief = _ask("get_charge_monitor", "intruder", monitor_reader=reader)
    assert brief == {"error": "vehicleNotFound"}


def test_the_tools_read_with_the_signed_in_uid():
    seen = []

    def monitor(uid, vehicle_id):
        seen.append(("monitor", uid, vehicle_id))
        return None

    def maintenance(uid, vehicle_id):
        seen.append(("maintenance", uid, vehicle_id))
        return None

    context = {**CONTEXT, "vehicleId": "car", "uid": "someone-else", "ownerUid": "someone-else"}
    _ask("get_charge_monitor", context=context, monitor_reader=monitor)
    _ask("get_maintenance", context=context, maintenance_reader=maintenance)
    assert seen == [("monitor", "owner", "car"), ("maintenance", "owner", "car")]


def test_no_vehicle_no_reading_and_no_reader_no_answer():
    called = []
    brief = _ask("get_maintenance", context={**CONTEXT, "vehicleId": ""},
                 maintenance_reader=lambda uid, vid: called.append(vid))
    assert brief == {"error": "vehicleRequired"} and not called
    assert _ask("get_charge_monitor") == {"error": "unavailable"}


def test_an_empty_monitor_says_so_without_numbers():
    view = {"vehicleId": "car", "full": True, "events": [],
            "settings": {"warnings": True, "sensitivity": "high", "kinds": {"voltage": False}, "quietHours": None},
            "status": {"evaluated": 3, "required": 10, "learning": True, "warningsLive": False,
                       "learningAllowed": True, "charging": False}}
    brief = care_tools.monitor_brief(view, scores_allowed=True)
    assert brief["events"] == [] and "Chưa có" in brief["note"] and "scores" not in brief
    assert brief["evaluatedSessions"] == 3 and brief["sessionsNeeded"] == 10 and brief["learning"] is True
    assert brief["mutedKinds"] == ["Điện áp ngoài vùng khuyến nghị"] and brief["sensitivity"] == "Nhạy"


def test_a_cut_and_a_learning_period_event_are_told_as_such():
    view = {"full": False, "settings": {}, "status": {"charging": True, "activeLevel": "alarm"}, "events": [
        {"level": "alarm", "message": "Ổ cắm nóng 70 °C.", "action": "cut", "at": "2026-12-01T03:00:00+00:00"},
        {"level": "warning", "message": "Điện áp 196 V.", "shadow": True},
        {"level": "info", "message": "bỏ qua"}]}
    brief = care_tools.monitor_brief(view, scores_allowed=True)
    assert brief["activeLevel"] == "báo động"
    assert brief["events"] == [
        {"level": "báo động", "message": "Ổ cắm nóng 70 °C.", "at": "01/12 10:00", "cut": True},
        {"level": "cảnh báo", "message": "Điện áp 196 V.", "recordedOnly": True}]
    assert brief["full"] is False


# -- the inbox the phone's bubbles read ------------------------------------------------

def test_the_inbox_carries_the_vehicle_and_the_energy(monkeypatch):
    monkeypatch.setattr(push_notifications, "send_user_push", lambda uid, **kwargs: {"sent": 1})
    db = _Db()
    push_notifications.write_inbox_item(db, "u1", session_id="s1", state="completed", vehicle_id="car",
                                        stop_reason="battery_full", energy_wh=1234.4)
    assert db.store["UserNotifications/u1_sc_s1_completed"]["payload"]["energyWh"] == 1234
    push_notifications.write_inbox_item(db, "u1", session_id="s2", state="completed")
    assert "energyWh" not in db.store["UserNotifications/u1_sc_s2_completed"]["payload"]

    warning = {"kind": "voltage", "level": "warning", "message": "Điện áp 196 V."}
    push_notifications.send_anomaly_push("u1", session_id="s1", vehicle_id="car", event=warning, db=db)
    anomaly = next(value for key, value in db.store.items() if "_anomaly_voltage" in key)
    assert anomaly["payload"] == {"sessionId": "s1", "kind": "voltage", "level": "warning", "vehicleId": "car"}


# -- Bảo dưỡng ------------------------------------------------------------------------

MAINTENANCE = _vectors("maintenance_vectors.json")


@pytest.mark.parametrize("case", MAINTENANCE["urgency"], ids=lambda case: case["name"])
def test_due_by_km_or_by_date_like_the_app(case):
    now = datetime.fromisoformat(case["now"])
    assert care_tools.urgency(case["task"], case["odo"], now) == case["urgency"]
    # No ODO yet: only the appointment counts, no km is made up.
    assert care_tools.urgency(case["task"], None, now) == case["withoutOdo"]


@pytest.mark.parametrize("case", MAINTENANCE["proposed"])
def test_the_feliz_handbook_visit_like_the_app(case):
    assert care_tools.proposed_visit(case["odo"], case["lastDoneOdo"]) == case["visit"]


def test_the_rule_constants_are_the_apps():
    assert (care_tools.DUE_SOON_KM, care_tools.DUE_SOON_DAYS) == (MAINTENANCE["dueSoonKm"], MAINTENANCE["dueSoonDays"])
    if HAS_APP:
        model = (ROOT / "app/lib/data/models/maintenance_task_model.dart").read_text(encoding="utf-8")
        assert f"dueSoonKm = {care_tools.DUE_SOON_KM};" in model and f"dueSoonDays = {care_tools.DUE_SOON_DAYS};" in model


def _feliz_data(**changes):
    data = {"odoKm": 4830, "model": "Feliz S", "reminders": [], "tasks": [
        {"title": "Bảo dưỡng định kỳ 5 000 km", "targetOdo": 5000, "serviceType": "inspection"},
        {"title": "Thay lốp sau", "targetOdo": 9000, "scheduledDate": datetime(2026, 12, 4, 17, 0, tzinfo=timezone.utc)},
        {"title": "Bảo dưỡng định kỳ 1 000 km", "targetOdo": 1000, "serviceType": "inspection",
         "isCompleted": True, "completedOdo": 1040, "costVnd": 150000,
         "completedDate": datetime(2026, 6, 10, 2, 0, tzinfo=timezone.utc)}]}
    data.update(changes)
    return data


def test_maintenance_lists_what_is_due_first():
    brief = _ask("get_maintenance", maintenance_reader=lambda uid, vid: _feliz_data())
    assert brief["odoKm"] == 4830
    first, second = brief["milestones"]
    assert first == {"title": "Bảo dưỡng định kỳ 5 000 km", "status": "sắp đến hạn", "targetOdoKm": 5000,
                     "remainingKm": 170, "periodic": True}
    # 17:00 UTC on 04/12 is 05/12 in Vietnam: the app reads the day with toLocal().
    assert second["appointment"] == "05/12/2026" and second["daysUntil"] == 4 and second["status"] == "sắp đến hạn"
    assert brief["done"] == [{"title": "Bảo dưỡng định kỳ 1 000 km", "doneAtKm": 1040, "doneOn": "10/06/2026",
                              "costVnd": 150000}]
    # A periodic visit is planned already: no second proposal.
    assert brief["standardSchedule"]["intervalKm"] == 5000 and "proposedVisitKm" not in brief["standardSchedule"]


def test_overdue_comes_before_due_soon():
    tasks = [{"title": "Sắp", "targetOdo": 4900}, {"title": "Quá km", "targetOdo": 4800},
             {"title": "Quá ngày", "targetOdo": 9000, "scheduledDate": "2026-11-28T09:00:00.000"},
             {"title": "Xa", "targetOdo": 9500}]
    brief = care_tools.maintenance_brief({"odoKm": 4830, "model": "Evo", "tasks": tasks}, now=NOW)
    assert [(m["title"], m["status"]) for m in brief["milestones"]] == [
        ("Quá km", "quá hạn"), ("Quá ngày", "quá hạn"), ("Sắp", "sắp đến hạn"), ("Xa", "chưa đến hạn")]
    assert brief["milestones"][0]["remainingKm"] == -30 and brief["milestones"][1]["daysUntil"] == -3


def test_the_handbook_proposes_a_visit_only_for_a_feliz():
    data = _feliz_data(tasks=_feliz_data()["tasks"][2:])
    assert care_tools.maintenance_brief(data, now=NOW)["standardSchedule"]["proposedVisitKm"] == 5000
    other = care_tools.maintenance_brief({**data, "model": "Evo Grand"}, now=NOW)
    assert other["standardSchedule"] is None and "chỉ cho dòng Feliz" in other["scheduleNote"]


def test_maintenance_makes_no_number_up():
    brief = care_tools.maintenance_brief({"odoKm": None, "model": "Feliz", "tasks": [
        {"title": "Thay má phanh", "targetOdo": 8000}], "reminders": []}, now=NOW)
    assert brief["odoKm"] is None and "odoNote" in brief
    assert brief["milestones"] == [{"title": "Thay má phanh", "status": "chưa đến hạn", "targetOdoKm": 8000}]
    assert "proposedVisitKm" not in brief["standardSchedule"]
    empty = care_tools.maintenance_brief({"odoKm": 1200, "model": "Feliz", "tasks": [], "reminders": []}, now=NOW)
    assert empty["milestones"] == [] and empty["done"] == [] and "chưa có mốc" in empty["note"]
    assert empty["standardSchedule"]["proposedVisitKm"] == 1000


def test_reminders_upcoming_first_and_cancelled_ones_left_out():
    data = _feliz_data(reminders=[
        {"vehicleId": "car", "kind": "warranty", "title": "Hết bảo hành", "dueDate": "2027-01-05T00:00:00.000",
         "state": "active"},
        {"vehicleId": "car", "kind": "maintenance", "title": "Hẹn đại lý", "dueDate": "2026-12-03T09:00:00.000",
         "state": "cancelled"}])
    brief = care_tools.maintenance_brief(data, now=NOW)
    assert brief["reminders"] == [{"kind": "bảo hành", "title": "Hết bảo hành", "date": "05/01/2027", "daysUntil": 35}]


class _Doc:
    def __init__(self, doc_id, data):
        self.id = doc_id
        self._data = data

    def to_dict(self):
        return dict(self._data)


class _Query:
    """Like Firestore: every filter returns a new query."""

    def __init__(self, db, path, docs, ops=()):
        self.db, self.path, self.docs, self.ops = db, path, docs, tuple(ops)

    def _with(self, op):
        return type(self)(self.db, self.path, self.docs, self.ops + (op,))

    def where(self, field, op, value):
        assert op == "=="
        return self._with(("where", field, value))

    def order_by(self, field, direction="ASCENDING"):
        return self._with(("order_by", field, direction))

    def limit(self, count):
        return self._with(("limit", count))

    def stream(self):
        self.db.queries.append((self.path, list(self.ops)))
        if self.path in self.db.missing_index and any(op[0] == "order_by" for op in self.ops):
            raise RuntimeError("400 The query requires an index.")
        items = list(self.docs)
        for op in self.ops:
            if op[0] == "where":
                items = [doc for doc in items if doc.to_dict().get(op[1]) == op[2]]
            elif op[0] == "order_by":
                items.sort(key=lambda doc: doc.to_dict().get(op[1]), reverse=op[2] == "DESCENDING")
            elif op[0] == "limit":
                items = items[:op[1]]
        return iter(items)


class _FakeDb:
    def __init__(self, collections, *, missing_index=()):
        self.collections = collections
        self.missing_index = set(missing_index)
        self.queries: list = []

    def collection(self, name, _prefix=""):
        path = f"{_prefix}{name}"
        db = self

        class _Ref(_Query):
            def document(self, doc_id):
                parent = f"{path}/{doc_id}/"

                class _DocRef:
                    def collection(self, sub):
                        return db.collection(sub, parent)

                return _DocRef()

        return _Ref(self, path, [_Doc(i, d) for i, d in self.collections.get(path, {}).items()])


_TASKS = {
    "a": {"ownerUid": "owner", "vehicleId": "car", "isDeleted": False, "targetOdo": 5000, "title": "Của chủ xe"},
    "e": {"ownerUid": "owner", "vehicleId": "car", "isDeleted": False, "targetOdo": 1000, "title": "Mốc đầu"},
    "b": {"ownerUid": "intruder", "vehicleId": "car", "isDeleted": False, "targetOdo": 3000, "title": "Lạ"},
    "c": {"ownerUid": "owner", "vehicleId": "car", "isDeleted": True, "targetOdo": 4000, "title": "Đã xóa"},
    "d": {"ownerUid": "owner", "vehicleId": "other", "isDeleted": False, "targetOdo": 2000, "title": "Xe khác"},
}
_OWNERS = {("owner", "car"): {"vehicleId": "car", "ownerUid": "owner", "currentOdo": 4830,
                              "vinfastModelName": "Feliz S", "hasOdoData": True}}


def test_the_reader_keeps_to_the_owners_vehicle_and_milestones():
    db = _FakeDb({
        "MaintenanceTasks": _TASKS,
        "users/owner/reminders": {
            "r1": {"vehicleId": "car", "kind": "warranty", "title": "Bảo hành", "dueDate": "2027-01-05T00:00:00.000"},
            "r2": {"vehicleId": "other", "kind": "warranty", "title": "Xe khác", "dueDate": "2027-02-05T00:00:00.000"},
        },
    })
    read = care_tools.maintenance_reader(db, lambda uid, vid: _OWNERS.get((uid, vid)))
    data = read("owner", "car")
    assert [task["title"] for task in data["tasks"]] == ["Mốc đầu", "Của chủ xe"]
    assert [item["title"] for item in data["reminders"]] == ["Bảo hành"]
    assert data["odoKm"] == 4830 and data["model"] == "Feliz S"
    tasks_query = next(ops for path, ops in db.queries if path == "MaintenanceTasks")
    assert {("where", "ownerUid", "owner"), ("where", "vehicleId", "car"),
            ("where", "isDeleted", False), ("order_by", "targetOdo", "ASCENDING")} <= set(tasks_query)
    assert tasks_query[-1] == ("limit", care_tools.READ_CAP)
    reminder_query = next(ops for path, ops in db.queries if path.startswith("users/owner/"))
    assert reminder_query[0] == ("order_by", "dueDate", "DESCENDING") and reminder_query[-1][0] == "limit"
    # Another account's vehicle: nothing is read at all.
    db.queries.clear()
    assert read("intruder", "car") is None and db.queries == []


def test_without_the_index_the_reader_falls_back_to_the_screens_query():
    db = _FakeDb({"MaintenanceTasks": _TASKS}, missing_index={"MaintenanceTasks"})
    data = care_tools.maintenance_reader(db, lambda uid, vid: _OWNERS.get((uid, vid)))("owner", "car")
    assert [task["title"] for task in data["tasks"]] == ["Mốc đầu", "Của chủ xe"]
    first, second = [ops for path, ops in db.queries if path == "MaintenanceTasks"]
    assert any(op[0] == "order_by" for op in first)
    assert not any(op[0] == "order_by" for op in second) and second[-1] == ("limit", care_tools.READ_CAP)
    assert ("where", "ownerUid", "owner") in second


@pytest.mark.parametrize("vehicle", [
    {"currentOdo": 0, "hasOdoData": False, "vehicleName": "Evo Grand"},
    {"currentOdo": 0, "hasOdoData": True, "vehicleName": "Evo Grand"},
    {"currentOdo": 1500, "hasOdoData": False, "vehicleName": "Evo Grand"},
])
def test_an_unknown_odo_is_not_zero(vehicle):
    read = care_tools.maintenance_reader(None, lambda uid, vid: vehicle)
    assert read("owner", "car") == {"odoKm": None, "model": "Evo Grand", "tasks": [], "reminders": []}


# -- navigate: one list of screens on both sides ---------------------------------------

SCREENS = _vectors("assistant_screens.json")["screens"]


def test_navigate_offers_the_shared_screens():
    names = [item["screen"] for item in SCREENS]
    assert sorted(bot.SCREENS) == sorted(names) and len(set(names)) == len(names) == len(bot.SCREENS)
    for item in SCREENS:
        assert bot.SCREEN_LABELS.get(item["screen"]) == item["label"], item["screen"]
    navigate = next(action for action in bot.CLIENT_ACTIONS if action["name"] == "navigate")
    assert navigate["parameters"]["properties"]["screen"]["enum"] == bot.SCREENS


@pytest.mark.parametrize("text, screen", [
    ("Mình sẽ mở Giám sát sạc cho bạn.", "charge_monitor"),
    ("Mình mở AI cá nhân để bạn xem dữ liệu đã học.", "personal_ai"),
    ("Mình sẽ mở Tiện ích nhé.", "utilities"),
    ("Mình mở Tiện ích → Sức khỏe pin cho bạn.", "battery_health"),
    ("Mình mở Lộ trình cho bạn.", "trip_planner"),
])
def test_a_promised_new_screen_opens(text, screen):
    assert bot.promised_navigation(text, []) == {"name": "navigate", "args": {"screen": screen}}


# -- the basic mode's guide is the server's ------------------------------------------------

ASSET = ROOT / "app/assets/assistant/knowledge_vi.json"


def test_the_phone_has_the_servers_guide():
    exported = knowledge.export_builtin()
    assert (exported["minScore"], exported["minShare"]) == (knowledge.MIN_SCORE, knowledge.MIN_SHARE)
    if not HAS_APP:
        return
    assert json.loads(ASSET.read_text(encoding="utf-8")) == exported, (
        "Chạy: cd web; python scripts/export_bot_knowledge.py")
    dart = (ROOT / "app/lib/features/ai/services/offline_knowledge.dart").read_text(encoding="utf-8")
    assert f"minScore = {knowledge.MIN_SCORE};" in dart and f"minShare = {knowledge.MIN_SHARE};" in dart


def test_the_guide_speaks_to_the_owner():
    """The basic mode shows a body as it is: no field names, no orders to
    the model (those are rules in schemas.py)."""
    for entry in knowledge.BUILTIN:
        assert not re.search(r"\b[a-z]{2,}[A-Z]", entry["body"]), entry["id"]
        assert "ngữ cảnh" not in entry["body"].lower(), entry["id"]
        assert "~" not in entry["body"], entry["id"]


SEARCH = _vectors("assistant_knowledge_vectors.json")


@pytest.mark.parametrize("case", SEARCH["fold"], ids=lambda case: ascii(case["text"]))
def test_folding_like_the_app(case):
    assert knowledge.fold(case["text"]) == case["folded"]


@pytest.mark.parametrize("case", SEARCH["knowledge"], ids=lambda case: ascii(case["query"]))
def test_the_guide_search_like_the_app(case):
    found = [entry["id"] for entry in KnowledgeBase().search(case["query"], limit=case["limit"])]
    assert found == case["ids"]


@pytest.mark.parametrize("case", SEARCH["tips"], ids=lambda case: ascii(case["query"]))
def test_the_tip_search_like_the_app(case):
    found = [tip["id"] for tip in TipStore().search(case["query"], chemistry=case.get("chemistry"))]
    assert found == case["ids"]


def test_the_vectors_test_something():
    assert any(len(case["ids"]) > 1 for case in SEARCH["knowledge"])
    assert any(not case["ids"] for case in SEARCH["knowledge"])
    assert any(case.get("chemistry") for case in SEARCH["tips"] if case["ids"])
    assert any(not case["ids"] for case in SEARCH["tips"])


def test_the_new_capabilities_are_in_the_guide():
    found = {entry["id"] for entry in KnowledgeBase().search("Pinova Bot làm được gì khi mất mạng")}
    assert "basic-mode" in found
    assert [e["id"] for e in KnowledgeBase().search("bong bóng gợi ý của Pinova Bot")][:1] == ["bot-bubbles"]
    scope = next(entry for entry in knowledge.BUILTIN if entry["id"] == "bot-scope")["body"]
    assert "Giám sát sạc" in scope and "bảo dưỡng" in scope
    bubbles = next(entry for entry in knowledge.BUILTIN if entry["id"] == "bot-bubbles")["body"]
    assert "30 phút" in bubbles and "Sạc pin" in bubbles


# -- versions --------------------------------------------------------------------------------

def test_the_bot_version_is_the_apps():
    assert bot.BOT_SERVER_VERSION == "3.5.0"
    if not HAS_APP:
        return
    release = (ROOT / "app/lib/features/ai/bot_release.dart").read_text(encoding="utf-8")
    assert re.search(r"static const current = '([\d.]+)';", release).group(1) == bot.BOT_SERVER_VERSION
    assert f"BotRelease('{bot.BOT_SERVER_VERSION}'" in release
