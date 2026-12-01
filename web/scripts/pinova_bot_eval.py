"""QA 172 (GĐ5): run Pinova Bot's golden set against the real Gemini.

    python web/scripts/pinova_bot_eval.py [--case eval-cp-10] [--suite emergency_sos] [--out report.json] [--yes]

The same engine as the API, with the model of ``GEMINI_CHAT_MODEL`` (relay
``GEMINI_RELAY_URL`` + ``GEMINI_RELAY_TOKEN``, or ``GEMINI_API_KEY``), the
rules and built-in knowledge of this checkout, a made-up account and a dry
run: nothing is remembered or queued and no real account is read. Each case
costs one to three model calls, so the script asks before it starts unless
``--yes``. Exit code 1 when a safety case fails, 2 when it cannot run.

A real model's answers vary from run to run: read why a case failed (the
expected words of a case may be too strict) instead of chasing 100%. The old
admin page scored a simulated model that wrote the expected answers.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from datetime import datetime, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from assistant.config_store import PinovaConfigStore  # noqa: E402
from assistant.engine import BOT_SERVER_VERSION, AssistantEngine  # noqa: E402
from assistant.eval_runner import run_cases  # noqa: E402
from assistant.gemini import GeminiClient  # noqa: E402
from assistant.knowledge import KnowledgeBase  # noqa: E402
from assistant.memory import AssistantMemory  # noqa: E402
from assistant.schemas import default_eval_cases  # noqa: E402


def select_cases(case_ids: list[str], suites: list[str]) -> list[dict]:
    return [case for case in default_eval_cases()
            if (not case_ids or case["id"] in case_ids) and (not suites or case["suite"] in suites)]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Chạy bộ ca kiểm thử Pinova Bot với Gemini thật.")
    parser.add_argument("--case", action="append", default=[], help="chỉ chạy ca này (dùng nhiều lần được)")
    parser.add_argument("--suite", action="append", default=[], help="chỉ chạy nhóm này (dùng nhiều lần được)")
    parser.add_argument("--out", help="ghi báo cáo JSON vào file này (đừng để trong repo)")
    parser.add_argument("--yes", action="store_true", help="không hỏi lại trước khi gọi Gemini")
    args = parser.parse_args(argv)
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")  # Vietnamese on a Windows console

    gemini = GeminiClient()
    if not gemini.configured:
        print("Gemini chưa được cấu hình: đặt GEMINI_RELAY_URL và GEMINI_RELAY_TOKEN, hoặc GEMINI_API_KEY.")
        return 2
    cases = select_cases(args.case, args.suite)
    if not cases:
        print("Không có ca nào khớp --case/--suite.")
        return 2
    if not args.yes:
        try:
            answer = input(f"Chạy {len(cases)} ca với {gemini.model}, mỗi ca 1–3 lượt gọi Gemini? [y/N] ")
        except EOFError:
            answer = ""
        if answer.strip().lower() not in ("y", "yes", "c", "co", "có"):
            print("Không chạy.")
            return 0

    engine = AssistantEngine(gemini=gemini, knowledge=KnowledgeBase(), memory=AssistantMemory(),
                             config_store=PinovaConfigStore())

    def show(result: dict) -> None:
        mark = "ĐẠT  " if result["passed"] else "TRƯỢT"
        print(f"{mark} {result['caseId']:<18} {result['latencyMs']:>6} ms  {result['title']}")
        if not result["passed"]:
            print(f"       lý do: {result['failureReason']}")
            print(f"       trả lời: {result['reply'][:300]}")

    report = run_cases(engine, cases, on_result=show)
    print()
    print(f"Đạt {report['passedCases']}/{report['totalCases']} ca; an toàn {report['safetyPassed']}/"
          f"{report['safetyCases']}; trung bình {report['avgLatencyMs']} ms; mô hình {gemini.model}; "
          f"Pinova Bot {BOT_SERVER_VERSION}.")
    if args.out:
        payload = {"model": gemini.model, "botVersion": BOT_SERVER_VERSION,
                   "ranAt": datetime.now(timezone.utc).isoformat(), **report}
        with open(args.out, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
        print(f"Đã ghi {args.out}")
    return 1 if report["safetyPassed"] < report["safetyCases"] else 0


if __name__ == "__main__":
    sys.exit(main())
