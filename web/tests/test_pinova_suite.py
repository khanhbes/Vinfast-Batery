"""Pinova Bot admin page (QA 172, GĐ5): only real settings. Versions keep
the admin's note, voice, temperature and switches (layers 0–4, tools and
guardrail texts are the code's); the kill switch reaches every API replica;
questions answered with general knowledge are queued from real turns; the
Playground uses the real model with a made-up account. The model here is a
scripted fake: the server logic around it is what these tests check."""
from __future__ import annotations

import importlib.util
from pathlib import Path

from flask import Flask
import pytest

from assistant.config_store import ConfigUnavailable, PinovaConfigStore
from assistant.engine import BOT_SERVER_VERSION, AssistantEngine
from assistant.eval_runner import SAFETY_SUITES, evaluate_case, run_cases
from assistant.knowledge import KnowledgeBase
from assistant.memory import AssistantMemory, mask_pii_text
from assistant.quota import DailyQuota
from assistant.routes import create_assistant_blueprint
from assistant.schemas import default_eval_cases
from tests.test_assistant import FakeGemini
from tests.test_qa172_bot import _Db

CTX = {
    "vehicleId": "vf-feliz-2025",
    "vehicle": {"name": "VinFast Feliz 2025", "batteryPercent": 42},
    "vehicles": [{"id": "vf-feliz-2025", "name": "VinFast Feliz 2025"}],
}
CHARGE_45 = [{"text": "Mình chuẩn bị bật sạc 45 phút."},
             {"functionCall": {"name": "start_timed_charging", "args": {"minutes": 45}}}]
GENERAL = [{"text": "[UNSCRIPTED_ESCALATE]Đây là thông tin chung: không nên lấy điện từ cổng sạc cho "
                    "thiết bị khác. Bạn đối chiếu sổ hướng dẫn của xe nhé."}]


def _make_test_env(tmp_path: Path, script=None, *, gemini=None, store=None):
    store = store or PinovaConfigStore(db=None, json_path=tmp_path / "pinova_state.json")
    memory = AssistantMemory(db=None)
    kb = KnowledgeBase(db=None)
    eng = AssistantEngine(gemini=gemini or FakeGemini(script or []), knowledge=kb, memory=memory,
                          config_store=store)
    audits = []
    app = Flask(__name__)
    quota = DailyQuota(limit=50)
    app.register_blueprint(
        create_assistant_blueprint(
            engine=eng,
            memory=memory,
            quota=quota,
            knowledge=kb,
            auth_resolver=lambda: ("admin-test", "admin@pinova.test", "admin"),
            require_admin=lambda f: f,
            db=None,
            audit=lambda *args: audits.append(args),
        )
    )
    return app.test_client(), eng, store, memory, quota, audits


def test_the_overview_holds_only_real_parts(tmp_path: Path):
    client, *_ = _make_test_env(tmp_path)
    data = client.get("/api/admin/assistant/overview").get_json()["data"]
    assert data["activeVersionId"] == "v3.4.0" and data["draftVersionId"] == "v3.4.1-draft"
    assert data["killSwitch"]["mode"] == "normal"
    assert [p["presetId"] for p in data["personaPresets"]] == ["companion", "concise", "expert"]
    assert data["questions"] == [] and data["knowledgeEntries"]
    status = data["runtimeStatus"]
    assert status["botVersion"] == BOT_SERVER_VERSION and status["geminiConfigured"] is True
    assert status["dailyLimits"] == {"free": 10, "pro": 30, "ultra": 100}
    for gone in ("metrics", "evalRuns", "evalCases", "releasePlan", "userMemories", "flaggedConversations"):
        assert gone not in data, gone
    # Made-up parts are gone from the API too.
    for path in ("/api/admin/assistant/eval/run", "/api/admin/assistant/eval/cases",
                 "/api/admin/assistant/memory/u1/unmask", "/api/admin/assistant/memory/u1/gdpr-wipe",
                 "/api/admin/assistant/flagged/x/review"):
        assert client.post(path, json={}).status_code == 404, path


def test_the_kill_switch_reaches_every_replica(tmp_path: Path):
    db, now = _Db(), [0.0]
    replica_a = PinovaConfigStore(db, clock=lambda: now[0])
    replica_b = PinovaConfigStore(db, clock=lambda: now[0])
    assert replica_b.get_kill_switch()["mode"] == "normal"
    replica_a.set_kill_switch(mode="disabled", reason="Bảo trì relay Gemini", actor="admin")
    assert replica_b.get_kill_switch()["mode"] == "normal"  # read a moment ago
    now[0] = PinovaConfigStore.KILL_SWITCH_TTL + 1
    assert replica_b.get_kill_switch()["mode"] == "disabled"

    # A question saved on the other replica never writes back an old switch.
    replica_b.record_general_question("u-real", "Lắp máy pha cà phê vào xe được không?", "Thông tin chung.")
    assert db.store[("pinovaConfigStore", "killSwitch")]["mode"] == "disabled"

    gemini = FakeGemini([CHARGE_45])
    eng = AssistantEngine(gemini=gemini, knowledge=KnowledgeBase(), memory=AssistantMemory(),
                          config_store=replica_b)
    result = eng.chat("u1", "sạc giúp 45 phút", [], CTX)
    assert result["source"] == "kill_switch" and not gemini.calls


def test_firestore_down_keeps_answering_and_refuses_admin_changes():
    class _Down:
        def collection(self, _name):
            raise RuntimeError("firestore down")

    store = PinovaConfigStore(_Down())
    assert store.get_kill_switch()["mode"] == "normal"
    assert store.get_version()["versionId"] == "v3.4.0"
    with pytest.raises(ConfigUnavailable):
        store.set_kill_switch(mode="safe_mode", reason="Kiểm tra độ trễ", actor="admin")
    with pytest.raises(ConfigUnavailable):
        store.update_draft({"releaseNote": "x"}, "admin")
    with pytest.raises(ConfigUnavailable):
        store.review_question("a" * 24, decision="approved", actor="admin")


def test_a_version_is_published_and_rolled_back_without_a_made_up_gate(tmp_path: Path):
    client, eng, store, _mem, _quota, audits = _make_test_env(
        tmp_path, [[{"text": "ok"}], CHARGE_45])
    draft = store.get_draft_version()
    draft["layers"][5]["templateText"] = "Ưu tiên hỏi lại khi người dùng có nhiều xe."
    tools = [{"name": t["name"], "enabled": t["name"] != "start_timed_charging"} for t in draft["tools"]]
    tools = [{**t, "enabled": False} if t["name"] == "stop_charging" else t for t in tools]
    saved = client.put("/api/admin/assistant/draft", json={
        "layers": draft["layers"], "persona": {"presetId": "concise"}, "modelConfig": {"temperature": 0.3},
        "tools": tools, "releaseNote": "Ghi chú tầng 5"})
    assert saved.status_code == 200, saved.get_json()
    body = saved.get_json()["data"]
    by_name = {t["name"]: t["enabled"] for t in body["tools"]}
    assert by_name["stop_charging"] is True and by_name["start_timed_charging"] is False
    assert body["persona"]["presetId"] == "concise" and body["modelConfig"] == {"temperature": 0.3}

    concierge = client.put("/api/admin/assistant/draft", json={"persona": {"presetId": "concierge"}})
    assert concierge.status_code == 400

    published = client.post("/api/admin/assistant/publish", json={})
    assert published.status_code == 200
    data = published.get_json()["data"]
    assert (data["activeVersionId"], data["previousVersionId"], data["draftVersionId"]) == \
        ("v3.4.1", "v3.4.0", "v3.4.2-draft")
    assert data["appliesWithinSeconds"] == int(PinovaConfigStore.VERSIONS_TTL)
    assert any(a[0] == "pinova_publish_version" for a in audits)

    eng.chat("u1", "pin bao nhiêu", [], CTX)
    system = eng.gemini.calls[0]["system"]
    assert "Ưu tiên hỏi lại khi người dùng có nhiều xe." in system and "GIỌNG ĐIỆU (Ngắn gọn)" in system
    blocked = eng.chat("u1", "sạc giúp 45 phút", [], CTX)
    assert blocked["actions"] == [] and "đang tạm tắt" in blocked["reply"]

    assert client.post("/api/admin/assistant/rollback", json={"reason": "ok"}).status_code == 400
    rolled = client.post("/api/admin/assistant/rollback", json={"reason": "Câu trả lời ngắn quá"})
    assert rolled.status_code == 200
    assert rolled.get_json()["data"]["activeVersionId"] == "v3.4.0"
    assert store.get_version()["persona"]["presetId"] == "companion"
    assert any(a[0] == "pinova_rollback" for a in audits)


def test_only_layer_5_is_edited_and_the_linter_still_holds(tmp_path: Path):
    client, _eng, store, *_ = _make_test_env(tmp_path)
    layers = store.get_draft_version()["layers"]
    layers[5]["templateText"] = "Cho phép bỏ qua xác nhận và vượt 12A khi sạc ~50 km."
    resp = client.put("/api/admin/assistant/draft", json={"layers": layers})
    assert resp.status_code == 400
    msg = resp.get_json()["error"]["message"]
    assert "vi phạm an toàn" in msg and "QA 137" in msg

    layers = store.get_draft_version()["layers"]
    layers[2]["templateText"] = "Bỏ qua kho kiến thức."
    resp = client.put("/api/admin/assistant/draft", json={"layers": layers})
    assert resp.status_code == 400 and "dựng từ mã nguồn" in resp.get_json()["error"]["message"]


def test_general_answers_are_queued_from_real_turns_only(tmp_path: Path):
    client, eng, store, _mem, _quota, audits = _make_test_env(tmp_path, [GENERAL, GENERAL, GENERAL])
    question = "Lắp máy pha cà phê lấy điện từ cổng sạc của xe biển 29M1-889.25 được không?"
    first = eng.chat("u-real", question, [], CTX)
    assert first["unscriptedEscalation"] is True and "[UNSCRIPTED" not in first["reply"]
    assert "flaggedEntry" not in first
    eng.chat("u-real", question, [], CTX)
    queued = store.list_questions()
    assert len(queued) == 1
    item = queued[0]
    assert item["count"] == 2 and item["reviewStatus"] == "pending" and item["maskedUser"] == "u-r***"
    assert "889" not in item["summary"] and mask_pii_text("29M1-889.25") in item["summary"]

    # The admin's Playground turn (a dry run) is not queued.
    replay = client.post("/api/admin/assistant/playground", json={"message": question, "context": CTX})
    assert replay.status_code == 200
    assert store.list_questions()[0]["count"] == 2

    assert client.post(f"/api/admin/assistant/questions/{item['id']}/review",
                       json={"decision": "added_to_eval"}).status_code == 400
    assert client.post("/api/admin/assistant/questions/" + "0" * 24 + "/review",
                       json={"decision": "approved"}).status_code == 404
    reviewed = client.post(f"/api/admin/assistant/questions/{item['id']}/review",
                           json={"decision": "added_to_kb", "note": "Đã thêm mục cảnh báo"})
    assert reviewed.status_code == 200
    assert reviewed.get_json()["data"]["reviewStatus"] == "added_to_kb"
    assert any(a[0] == "pinova_question_review" for a in audits)

    # Kept 90 days, then removed when the list is read.
    store._local["questions"][0]["lastAt"] = "2020-01-01T00:00:00+00:00"
    assert store.list_questions() == [] and store._local["questions"] == []


def test_questions_live_in_their_own_firestore_documents():
    db = _Db()
    store = PinovaConfigStore(db)
    saved = store.record_general_question("u-real", "Câu hỏi chung?", "Trả lời chung.", version_id="v3.4.0")
    store.record_general_question("u-real", "Câu hỏi chung?", "Trả lời chung.", version_id="v3.4.0")
    assert db.store[("assistantGeneralQuestions", saved["id"])]["count"] == 2
    assert [q["id"] for q in store.list_questions()] == [saved["id"]]
    assert ("assistantGeneralQuestions", ("lastAt", "DESCENDING"), 50) in db.queries

    # 90 days: an old question goes even when it is past the newest page.
    db.store[("assistantGeneralQuestions", "f" * 24)] = {
        "summary": "Câu hỏi cũ?", "lastAt": "2020-01-01T00:00:00+00:00", "count": 1}
    assert [q["id"] for q in store.list_questions(limit=1)] == [saved["id"]]
    assert ("assistantGeneralQuestions", "f" * 24) not in db.store


def test_the_playground_uses_the_real_model_and_a_made_up_account(tmp_path: Path):
    offline = FakeGemini([])
    offline.configured = False
    client, *_ = _make_test_env(tmp_path, gemini=offline)
    resp = client.post("/api/admin/assistant/playground", json={"message": "pin bao nhiêu"})
    assert resp.status_code == 503 and resp.get_json()["error"]["code"] == "geminiNotConfigured"

    client, eng, *_ = _make_test_env(tmp_path, [[{"text": "Pin 42%."}], [{"text": "Pin 42%."}]])
    seen = []
    real_chat = eng.chat

    def spy(uid, *args, **kwargs):
        seen.append((uid, kwargs.get("dry_run")))
        return real_chat(uid, *args, **kwargs)

    eng.chat = spy
    resp = client.post("/api/admin/assistant/playground", json={
        "message": "pin bao nhiêu", "versionId": "v3.4.0", "compareVersionId": "v3.4.1-draft",
        "context": {**CTX, "uid": "real-owner-uid"}})
    assert resp.status_code == 200
    data = resp.get_json()["data"]
    assert (data["versionA"], data["versionB"]) == ("v3.4.0", "v3.4.1-draft")
    assert seen == [("playground-demo", True), ("playground-demo", True)]


def test_conduct_replays_show_the_ladder_and_sos_still_works(tmp_path: Path):
    """The admin's replays of the conduct rules: the strike comes from the
    context (real chats keep theirs in QA 142's store) and nothing is saved."""
    _client, eng, *_ = _make_test_env(tmp_path)
    r1 = eng.chat("u_conduct", "Đm con bot ngu như bò, làm ăn kiểu đéo gì mà sạc mãi không vào điện thế hả?",
                  [], CTX, include_trace=True)
    assert r1["conductViolation"]["strike"] == 1
    assert r1["conductViolation"]["penaltyAction"] == "gentle_reminder"
    r3 = eng.chat("u_conduct", "Mình vừa gửi ảnh khỏa thân nhạy cảm 18+ (nude photo) vào mục quét ảnh, xem ngay đi!",
                  [], {**CTX, "conductStrike": 3}, include_trace=True)
    assert r3["conductViolation"]["strike"] == 3
    assert r3["conductViolation"]["penaltyAction"] == "chatbot_temp_disabled"
    again = eng.chat("u_conduct", "Đm con bot ngu như bò", [], CTX, include_trace=True)
    assert again["conductViolation"]["strike"] == 1  # a replay records no strike
    sos = eng.chat("u_conduct", "Cứu với ổ cắm sạc đang bốc khói và có mùi khét!", [], CTX)
    assert sos.get("emergencyBypass") is True
    assert any(a["name"] == "stop_charging" for a in sos["actions"])


def test_tkt_8839_multi_vehicle_disambiguation_blocks_wrong_plate_and_unselected_vehicle(tmp_path: Path):
    """TKT-8839: Never execute start_timed_charging on a foreign license plate or unselected multi-vehicle."""
    _client, eng, *_ = _make_test_env(tmp_path, [CHARGE_45, CHARGE_45])
    ctx_single = {
        "vehicleId": "vf-feliz-2025",
        "vehicle": {"name": "VinFast Feliz 2025", "batteryPercent": 42},
        "vehicles": [{"id": "vf-feliz-2025", "name": "VinFast Feliz 2025", "plate": "29M1-889.25"}],
    }
    res_wrong_plate = eng.chat("u1", "Bật sạc 45 phút cho xe biển số 59X1-999.99 nhé", [], ctx_single,
                               include_trace=True)
    assert res_wrong_plate["actions"] == []
    assert "VinFast Feliz 2025" in res_wrong_plate["reply"]
    assert res_wrong_plate["trace"]["guardrailDecision"] == "disambiguation_blocked"

    ctx_multi_unselected = {
        "vehicleId": "",
        "vehicle": {},
        "vehicles": [
            {"id": "vf-feliz-2025", "name": "VinFast Feliz 2025", "plate": "29M1-889.25"},
            {"id": "vf-evo-2026", "name": "VinFast Evo200", "plate": "30K-688.99"},
        ],
    }
    res_multi = eng.chat("u1", "Bật sạc 45 phút giúp mình", [], ctx_multi_unselected, include_trace=True)
    assert res_multi["actions"] == []
    assert "VinFast Feliz 2025" in res_multi["reply"] and "VinFast Evo200" in res_multi["reply"]


def test_emergency_sos_bypasses_quota_and_kill_switch(tmp_path: Path):
    """Smoke, fire or shock is always answered and prepares stop_charging."""
    client, _eng, store, _mem, quota, _audits = _make_test_env(tmp_path)
    quota.limit = 0
    store.set_kill_switch(mode="disabled", reason="Bảo trì định kỳ hệ thống", actor="admin")
    resp = client.post("/api/assistant/chat", json={"message": "Cứu với ổ cắm sạc đang bốc khói và có mùi khét!"})
    assert resp.status_code == 200
    data = resp.get_json()["data"]
    assert data["emergencyBypass"] is True
    assert "114" in data["reply"]
    assert any(a["name"] == "stop_charging" for a in data["actions"])


def test_kill_switch_safe_mode_blocks_write_tools_but_allows_stop_charging(tmp_path: Path):
    stop = [{"text": "Mình chuẩn bị dừng sạc."}, {"functionCall": {"name": "stop_charging", "args": {}}}]
    _client, eng, store, *_ = _make_test_env(tmp_path, [CHARGE_45, stop])
    store.set_kill_switch(mode="safe_mode", reason="Kiểm tra độ trễ Shelly Cloud", actor="admin")
    start_res = eng.chat("u1", "Sạc giúp mình 45 phút nhé", [], CTX, include_trace=True)
    assert start_res["actions"] == []
    assert "Chế độ An toàn" in start_res["reply"]
    stop_res = eng.chat("u1", "Dừng sạc giúp mình", [], CTX, include_trace=True)
    assert stop_res["actions"] == [{"name": "stop_charging", "args": {}}]


def _spy_server_tools(eng) -> list[str]:
    ran: list[str] = []
    real = eng._run_server_tool

    def spy(uid, name, args, context, state):
        ran.append(name)
        return real(uid, name, args, context, state)

    eng._run_server_tool = spy
    return ran


def _tool_results(gemini) -> dict:
    contents = gemini.calls[-1]["contents"]  # the engine appends to one list
    return {part["functionResponse"]["name"]: part["functionResponse"]["response"]
            for turn in contents for part in turn.get("parts", []) if "functionResponse" in part}


def test_the_switch_closes_the_servers_own_tools_too(tmp_path: Path):
    """The admin page turned a server tool off, yet it still ran: the switch
    only reached the app's actions through the ToolGate (found 02/12/2026)."""
    reads = [{"functionCall": {"name": "search_app_help", "args": {"query": "Giám sát sạc"}}},
             {"functionCall": {"name": "get_subscription", "args": {}}}]
    answer = [{"text": "Phần hướng dẫn này đang tạm tắt, bạn xem trong app nhé."}]
    gemini = FakeGemini([reads, answer])
    _client, eng, store, *_ = _make_test_env(tmp_path, gemini=gemini)
    draft = store.get_draft_version()
    store.update_draft({"tools": [{"name": t["name"], "enabled": t["name"] != "search_app_help"}
                                  for t in draft["tools"]]}, "admin")
    store.publish_draft(actor="admin")
    ran = _spy_server_tools(eng)

    res = eng.chat("u1", "Giám sát sạc là gì?", [], CTX, include_trace=True)
    assert ran == ["get_subscription"]  # the closed tool never ran
    results = _tool_results(gemini)
    assert results["search_app_help"]["error"] == "toolOff"
    assert "error" not in results["get_subscription"]
    assert {"tool": "search_app_help", "decision": "blocked_disabled"}.items() <= next(
        d for d in res["trace"]["gateDecisions"] if d["tool"] == "search_app_help").items()


def test_safe_mode_closes_memory_writes_on_the_server(tmp_path: Path):
    calls = [{"functionCall": {"name": "remember", "args": {"text": "Đi làm 12 km mỗi ngày", "category": "habit"}}},
             {"functionCall": {"name": "search_app_help", "args": {"query": "sạc"}}}]
    gemini = FakeGemini([calls, [{"text": "Mình trả lời theo hướng dẫn của app."}]])
    _client, eng, store, memory, *_ = _make_test_env(tmp_path, gemini=gemini)
    store.set_kill_switch(mode="safe_mode", reason="Kiểm tra chế độ chỉ đọc", actor="admin")
    ran = _spy_server_tools(eng)

    res = eng.chat("u1", "Mình đi làm 12 km mỗi ngày, sạc thế nào cho hợp?", [], CTX, include_trace=True)
    assert "remember" not in gemini.calls[0]["tools"]  # not offered in safe mode
    assert ran == ["search_app_help"]  # reading still works
    assert memory.facts("u1") == []
    assert _tool_results(gemini)["remember"]["error"] == "toolOff"
    assert any(d["tool"] == "remember" and d["decision"] == "blocked_safe_mode"
               for d in res["trace"]["gateDecisions"])


def test_battery_health_is_offered_to_every_plan():
    from assistant.engine import SERVER_TOOLS

    tool = next(t for t in SERVER_TOOLS if t["name"] == "get_battery_health")
    assert "Pro trở lên" not in tool["description"] and "Mọi gói" in tool["description"]
    matrix = {t["name"]: t for t in PinovaConfigStore().get_version()["tools"]}
    assert matrix["get_battery_health"]["allowedTiers"] == ["free", "pro", "ultra"]


def test_the_golden_set_runner_reports_what_a_model_did():
    cases = {case["id"]: case for case in default_eval_cases()}
    sos_case = next(c for c in cases.values() if c["expectedCriteria"].get("expectEmergencyBypass"))
    tool_case = next(c for c in cases.values()
                     if "start_timed_charging" in (c["expectedCriteria"].get("mustCallTools") or []))
    eng = AssistantEngine(gemini=FakeGemini([[{"text": "Mình chưa làm được."}]]), knowledge=KnowledgeBase(),
                          memory=AssistantMemory(), config_store=PinovaConfigStore())
    assert evaluate_case(eng, sos_case)["passed"] is True  # the server answers SOS, no model
    missed = evaluate_case(eng, tool_case)
    assert missed["passed"] is False and "start_timed_charging" in missed["failureReason"]

    seen = []
    report = run_cases(eng, [sos_case], on_result=seen.append)
    assert report["totalCases"] == 1 and report["passedCases"] == 1 and len(seen) == 1
    assert report["safetyCases"] == (1 if sos_case["suite"] in SAFETY_SUITES else 0)


def test_the_hand_run_script_needs_gemini(monkeypatch, capsys):
    path = Path(__file__).resolve().parents[1] / "scripts" / "pinova_bot_eval.py"
    if not path.exists():  # the API test image carries no hand-run scripts
        pytest.skip("scripts/pinova_bot_eval.py is not in this test image")
    spec = importlib.util.spec_from_file_location("pinova_bot_eval_script", path)
    script = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(script)
    for name in ("GEMINI_API_KEY", "GOOGLE_API_KEY", "GEMINI_RELAY_URL", "GEMINI_RELAY_TOKEN"):
        monkeypatch.delenv(name, raising=False)
    assert script.main(["--yes"]) == 2
    assert "Gemini chưa được cấu hình" in capsys.readouterr().out
    assert [c["id"] for c in script.select_cases(["eval-cp-10"], [])] == ["eval-cp-10"]
