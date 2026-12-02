"""BatteryBot engine: one chat turn = prompt + Gemini + server tools.

Server tools (read data, search help, remember/forget) run here. Client
actions (navigate, charge, edit data/settings, reminders) are returned to the
phone, which validates them again and executes them behind its own
confirmation tiers and the existing verified charging path. The model can
never energize a relay by itself.
"""
from __future__ import annotations

import json
import re
import time
from concurrent.futures import ThreadPoolExecutor
import statistics
from collections import Counter
from datetime import datetime, timedelta, timezone

from .gemini import GeminiClient, GeminiUnavailable, collect_usage
from .knowledge import KnowledgeBase
from .memory import CATEGORIES, AssistantMemory
from .prompt_assembler import split_follow_ups
from .schemas import CORE_CHARTER_LAYER_TEXT
from .secret_text import contains_secret
from .trip_model import TripConditions, TripModelParams, catalog_km_per_pct, learned_km_per_pct, plan_trip
from .turn_log import names as log_names
from shelly.charge_model import SESSION_MAX_MINUTES

_VN = timezone(timedelta(hours=7))
MAX_MESSAGE = 1000
MAX_HISTORY = 10
MAX_TURNS = 3
# One chat turn (all model rounds) must answer well inside the app's 35 s
# timeout and must not hold an API thread for minutes (Task 125).
CHAT_DEADLINE_SECONDS = 28.0

# QA 163: Pinova Bot's own version (the app shows it in Giới thiệu).
BOT_SERVER_VERSION = "3.5.0"

# One list with the app (AppAssistantActionHost.pageFor and opensTab):
# tests/fixtures/assistant_screens.json holds both sides to it.
SCREENS = ["overview", "charge", "history", "settings", "maintenance", "achievements",
           "battery_monitor", "trip_planner", "notifications", "garage", "vehicle_specs",
           "shelly_setup", "assistant_memory", "session_detail",
           # QA 135
           "premium", "help", "night_charging", "battery_health",
           # QA 163
           "tips", "assistant_settings", "about",
           # QA 172 GĐ4: the Tiện ích tab and two of its screens
           "utilities", "charge_monitor", "personal_ai"]
SUPPORT_CATEGORIES = ["charging", "shelly", "scan", "battery", "billing", "account", "app", "other"]
# Only features the app really has (QA 138: off-peak, sharing and the
# monthly report are not built yet, so the bot must not offer them).
PREMIUM_FEATURES = ["target_charging", "target_edit", "battery_health", "appearance", "history_export",
                    "learning_train", "trip_estimate", "night_charging"]

# The app content is Vietnamese only (Task 125: English option hidden).
APP_SETTINGS = {"push_notifications": ("on", "off")}


def _s(type_, description, **extra):
    return {"type": type_, "description": description, **extra}


def _obj(properties=None, required=None):
    schema = {"type": "OBJECT", "properties": properties or {}}
    if required:
        schema["required"] = required
    return schema


CLIENT_ACTIONS = [
    {"name": "navigate", "description": "Mở một màn hình trong app cho người dùng. Dùng khi người dùng muốn xem/đi tới một chỗ.",
     "parameters": _obj({"screen": _s("STRING", "Màn hình cần mở", enum=SCREENS),
                         "session_id": _s("STRING", "Chỉ khi screen=session_detail: id phiên sạc lấy từ get_charging_history")},
                        ["screen"])},
    {"name": "start_timed_charging", "description": "Đề xuất bật sạc theo giờ cho xe đang chọn. Người dùng phải vuốt xác nhận trên điện thoại; app tự kiểm tra an toàn.",
     "parameters": _obj({"minutes": _s("INTEGER", f"Thời lượng 1–{SESSION_MAX_MINUTES} phút (tối đa 7 giờ)"),
                         "until": _s("STRING", "Giờ ngắt HH:mm theo giờ Việt Nam khi người dùng nói giờ cụ thể (vd 'sạc đến 9 giờ 30' → '09:30'); khi có thì không cần minutes"),
                         "target_percent": _s("INTEGER", "Mức pin người dùng muốn đạt khi hết giờ (vd 'sạc từ 11 đến 85%'), nếu họ có nói")})},
    {"name": "stop_charging", "description": "Đề xuất dừng phiên sạc đang chạy của xe đang chọn (người dùng bấm xác nhận).",
     "parameters": _obj()},
    {"name": "set_target_soc", "description": "Đặt mức pin muốn sạc tới trên màn Sạc pin.",
     "parameters": _obj({"percent": _s("INTEGER", "50–100")}, ["percent"])},
    {"name": "update_battery_level", "description": "Cập nhật mức pin hiện tại của xe theo con số người dùng nói (theo đồng hồ xe).",
     "parameters": _obj({"percent": _s("INTEGER", "0–100")}, ["percent"])},
    {"name": "update_odometer", "description": "Cập nhật số ODO (km) của xe đang chọn.",
     "parameters": _obj({"km": _s("INTEGER", "Số km trên đồng hồ")}, ["km"])},
    {"name": "select_vehicle", "description": "Đổi xe đang chọn theo tên xe trong danh sách xe của người dùng.",
     "parameters": _obj({"vehicle_name": _s("STRING", "Tên xe đúng như trong danh sách")}, ["vehicle_name"])},
    {"name": "set_electricity_price", "description": "Đặt giá điện dùng để tính chi phí sạc.",
     "parameters": _obj({"vnd_per_kwh": _s("INTEGER", "Đồng/kWh, 500–10000")}, ["vnd_per_kwh"])},
    {"name": "create_reminder", "description": "Tạo lịch nhắc bảo dưỡng hoặc bảo hành.",
     "parameters": _obj({"kind": _s("STRING", "Loại", enum=["maintenance", "warranty"]),
                         "date": _s("STRING", "Ngày YYYY-MM-DD"),
                         "note": _s("STRING", "Ghi chú ngắn")}, ["kind", "date"])},
    {"name": "edit_reminder", "description": "Đổi ngày một lịch nhắc bảo dưỡng/bảo hành đã có.",
     "parameters": _obj({"target": _s("STRING", "Loại + ngày hiện tại của lịch, vd 'bảo dưỡng 2026-11-20'. Hỏi lại người dùng nếu chưa biết ngày"),
                         "new_date": _s("STRING", "Ngày mới YYYY-MM-DD")}, ["target", "new_date"])},
    {"name": "cancel_reminder", "description": "Hủy một lịch nhắc bảo dưỡng/bảo hành.",
     "parameters": _obj({"target": _s("STRING", "Loại + ngày của lịch cần hủy, vd 'bảo hành 2027-01-05'")}, ["target"])},
    {"name": "set_app_setting", "description": "Bật/tắt thông báo đẩy của app (value on/off). App chỉ có tiếng Việt, không đổi được ngôn ngữ.",
     "parameters": _obj({"setting": _s("STRING", "Cài đặt", enum=sorted(APP_SETTINGS)),
                         "value": _s("STRING", "on hoặc off", enum=["on", "off"])}, ["setting", "value"])},
    {"name": "prepare_target_charging", "description": "Chuẩn bị sạc ĐẾN một mức pin (máy chủ tự ngắt khi ước tính đạt mức đó): mở tab Sạc với mục tiêu đã điền. Người dùng tự vuốt để bật; không bật sạc ngay.",
     "parameters": _obj({"percent": _s("INTEGER", "Mức pin muốn sạc tới, 50–100")}, ["percent"])},
    # -- QA 135 --------------------------------------------------------------
    {"name": "open_premium", "description": "Mở màn Pinova Premium (xem gói Pro/Ultra, dùng thử, nhập mã). Dùng khi người dùng hỏi về gói, giá, nâng cấp, hoặc tính năng họ muốn thuộc gói cao hơn.",
     "parameters": _obj({"feature": _s("STRING", "Tính năng người dùng muốn, nếu có", enum=PREMIUM_FEATURES)})},
    {"name": "start_trial", "description": "Đề xuất mở dùng thử Ultra 7 ngày miễn phí (một lần mỗi tài khoản). Người dùng bấm xác nhận trên thẻ.",
     "parameters": _obj()},
    {"name": "apply_promo_code", "description": "Kiểm tra và áp mã khuyến mãi người dùng đọc cho bạn (người dùng bấm xác nhận).",
     "parameters": _obj({"code": _s("STRING", "Mã khuyến mãi, 4–16 chữ/số")}, ["code"])},
    {"name": "contact_support", "description": "Soạn sẵn yêu cầu gửi đội hỗ trợ Pinova (có đính kèm kết quả tự kiểm tra). Người dùng xem lại rồi bấm Gửi. Dùng khi bạn không giải quyết được hoặc người dùng muốn liên hệ.",
     "parameters": _obj({"category": _s("STRING", "Nhóm vấn đề", enum=SUPPORT_CATEGORIES),
                         "subject": _s("STRING", "Tiêu đề ngắn"),
                         "message": _s("STRING", "Mô tả vấn đề theo lời người dùng")}, ["subject", "message"])},
    {"name": "update_charge_target", "description": "Đổi mục tiêu % của phiên đang sạc đến % (vd 80% lên 90%). Mở hộp đổi mục tiêu; tăng mục tiêu người dùng phải vuốt xác nhận vì sạc lâu hơn.",
     "parameters": _obj({"percent": _s("INTEGER", "Mục tiêu mới, 1–100")}, ["percent"])},
    {"name": "set_night_plan", "description": "Mở Sạc đêm an toàn (gói Ultra) với giờ thức dậy và mục tiêu 80–90% điền sẵn; người dùng tự vuốt để hẹn.",
     "parameters": _obj({"wake_at": _s("STRING", "Giờ thức dậy HH:MM"),
                         "target_percent": _s("INTEGER", "80–90, mặc định 85")})},
    {"name": "plan_trip", "description": "Mở màn Lộ trình với điểm đến/quãng đường và điều kiện đã điền để người dùng xem bản đồ và gợi ý.",
     "parameters": _obj({"destination": _s("STRING", "Tên điểm đến người dùng nói"),
                         "distance_km": _s("NUMBER", "Quãng đường km nếu người dùng nói số km"),
                         "round_trip": _s("BOOLEAN", "Đi rồi về"),
                         "passengers": _s("INTEGER", "1 hoặc 2 người"),
                         "speed": _s("STRING", "Tốc độ", enum=["slow", "normal", "fast"]),
                         "weather": _s("STRING", "Thời tiết", enum=["dry", "rain", "cold"])})},
]

_TRIP_ARGS = {
    "destination": _s("STRING", "Điểm đến (tên địa điểm ở Việt Nam)"),
    "origin": _s("STRING", "Điểm đi (tên địa điểm). Hỏi người dùng nếu chưa biết và không có distance_km"),
    "distance_km": _s("NUMBER", "Quãng đường một chiều, km, nếu người dùng nói số km"),
    "round_trip": _s("BOOLEAN", "Đi rồi về"),
    "passengers": _s("INTEGER", "Số người trên xe, 1 hoặc 2"),
    "cargo_kg": _s("NUMBER", "Hàng mang theo, kg"),
    "speed": _s("STRING", "Tốc độ", enum=["slow", "normal", "fast"]),
    "weather": _s("STRING", "Thời tiết", enum=["dry", "rain", "cold"]),
    "hilly": _s("BOOLEAN", "Đường dốc nhiều"),
}

SERVER_TOOLS = [
    {"name": "get_charger_status", "description": "Đọc trạng thái ổ Shelly và phiên sạc hiện tại của xe đang chọn (relay, W, V, A, timer, mức pin ước tính).",
     "parameters": _obj()},
    {"name": "get_charging_history", "description": "Đọc các phiên sạc gần đây của xe đang chọn (thời gian, thời lượng, điện năng, kết quả).",
     "parameters": _obj({"limit": _s("INTEGER", "Số phiên, tối đa 10")})},
    {"name": "get_charging_habits", "description": "Tóm tắt thói quen sạc của người dùng (giờ hay sạc, thời lượng, mục tiêu, số phiên).",
     "parameters": _obj()},
    {"name": "get_charging_summary", "description": "Tổng kết một tháng của xe đang chọn: tổng điện nạp (kWh), số phiên, tổng thời gian sạc — đúng như tab Lịch sử. Dùng cho 'tháng này sạc bao nhiêu', 'tháng 9 tốn bao nhiêu điện'.",
     "parameters": _obj({"month": _s("STRING", "Tháng dạng YYYY-MM; bỏ trống = tháng này")})},
    {"name": "search_app_help", "description": "Chỉ dùng khi phần HƯỚNG DẪN APP LIÊN QUAN trong ngữ cảnh KHÔNG có câu trả lời: tra thêm hướng dẫn app/xe/Shelly.",
     "parameters": _obj({"query": _s("STRING", "Câu tra cứu")}, ["query"])},
    {"name": "remember", "description": "Ghi nhớ lâu dài một điều hữu ích người dùng tự nói về họ/xe/thói quen/sở thích (vd: 'đi làm 15 km mỗi ngày', 'thích sạc buổi tối'). Không ghi mật khẩu, số tài khoản, thông tin nhạy cảm.",
     "parameters": _obj({"fact": _s("STRING", "Một câu ngắn ở ngôi thứ ba"),
                         "category": _s("STRING", "Nhóm", enum=sorted(CATEGORIES))}, ["fact"])},
    {"name": "forget", "description": "Xóa điều đã nhớ khi người dùng yêu cầu quên.",
     "parameters": _obj({"fact": _s("STRING", "Nội dung cần quên")}, ["fact"])},
    {"name": "estimate_trip", "description": "Ước tính pin hao cho một chuyến đi (tìm đường thật trên OpenStreetMap), % pin khi tới nơi, kết luận đủ/sát/không đủ và gợi ý (sạc trước đến X%, chạy chậm, tuyến ngắn hơn). Dùng cho mọi câu hỏi kiểu 'đi X được không', 'đi X hết bao nhiêu pin'.",
     "parameters": _obj(_TRIP_ARGS)},
    {"name": "get_subscription", "description": "Đọc gói hiện tại của người dùng (Free/Pro/Ultra, dùng thử, ngày hết hạn, quyền lợi, mã khuyến mãi đang giữ).",
     "parameters": _obj()},
    {"name": "get_battery_health", "description": "Đọc sức khỏe pin (% pin chai) của xe đang chọn, ước tính từ các lần sạc có % thật và bài kiểm tra pin. Mọi gói đều đọc được; gói Free nhận số ước tính (full=false), xu hướng và bài kiểm tra là của gói Pro.",
     "parameters": _obj()},
    {"name": "get_night_plan", "description": "Đọc lịch sạc đêm của xe đang chọn (đã hẹn, đang sạc, giờ bắt đầu).",
     "parameters": _obj()},
    {"name": "estimate_charge", "description": "Ước tính thời gian sạc từ mức pin hiện tại (hoặc from_soc) đến to_soc theo mô hình đã học từ chính xe này.",
     "parameters": _obj({"to_soc": _s("INTEGER", "Mức pin muốn sạc tới, 1–100"),
                         "from_soc": _s("INTEGER", "Mức pin bắt đầu nếu khác pin hiện tại")}, ["to_soc"])},
    # -- QA 172 GĐ4 -----------------------------------------------------------
    {"name": "get_charge_monitor", "description": "Đọc Giám sát sạc của xe đang chọn: đang học mức bình thường hay đã cảnh báo thật, cài đặt (nhận cảnh báo, độ nhạy, loại đã tắt, giờ yên lặng), các cảnh báo và báo động gần đây. Mọi gói đều xem được; điểm từng phiên sạc chỉ có khi full=true (gói Pro trở lên). Dùng cho 'lúc sạc có gì bất thường không', 'giám sát sạc có đang bật không'.",
     "parameters": _obj()},
    {"name": "get_maintenance", "description": "Đọc lịch bảo dưỡng của xe đang chọn: các mốc theo km hoặc ngày hẹn và trạng thái (quá hạn, sắp đến hạn), mốc đã làm gần đây, lịch nhắc bảo dưỡng/bảo hành, lịch chuẩn của hãng (chỉ dòng Feliz). Dùng cho 'khi nào bảo dưỡng', 'xe có mốc nào quá hạn không'.",
     "parameters": _obj()},
]
_CLIENT_NAMES = {item["name"] for item in CLIENT_ACTIONS}
_SERVER_NAMES = {item["name"] for item in SERVER_TOOLS}

# QA 172: one rule set for every prompt, in assistant/schemas.py (the old
# PERSONA and the charter disagreed); the name stays for the callers.
PERSONA = CORE_CHARTER_LAYER_TEXT


def _clock_time(value) -> str | None:
    """'9:30', '09:30', '9h30' -> '09:30' (QA 140); anything else -> None."""
    match = re.fullmatch(r"\s*(\d{1,2})\s*[:hH]\s*(\d{2})\s*", str(value or ""))
    if not match:
        return None
    hour, minute = int(match.group(1)), int(match.group(2))
    return f"{hour:02d}:{minute:02d}" if hour < 24 and minute < 60 else None


def _minutes_until(clock: str, now: datetime | None = None, *,
                   limit: int | None = SESSION_MAX_MINUTES) -> int | None:
    """Minutes from now (Vietnam time) to [clock], today or tomorrow; the
    app sends the exact clock time and the server times the outlet from it.
    None past ``limit`` (one charge lasts at most 7 hours, QA 154/172)."""
    now = now or datetime.now(_VN)
    hour, minute = (int(part) for part in clock.split(":"))
    at = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
    if at <= now:
        at += timedelta(days=1)
    minutes = int(round((at - now).total_seconds() / 60))
    return minutes if 1 <= minutes and (limit is None or minutes <= limit) else None


def timed_charge_too_long(args: dict) -> bool:
    """QA 172: a timed charge the model asked for that is longer than one
    session may be ("sạc 8 tiếng", "sạc đến 6 giờ sáng" at 21:00)."""
    args = args if isinstance(args, dict) else {}
    until = _clock_time(args.get("until"))
    minutes = _minutes_until(until, limit=None) if until else _clamp_int(args.get("minutes"), 1, 100_000)
    return bool(minutes) and minutes > SESSION_MAX_MINUTES


TOO_LONG_REPLY = ("Mỗi phiên sạc dài tối đa **7 giờ**, nên mình chưa chuẩn bị lệnh này. "
                  "Bạn chọn thời lượng ngắn hơn hoặc giờ ngắt sớm hơn nhé.")

# QA 172 (02/12/2026): a server tool the admin turned off on the admin page,
# or one closed in safe mode, answers this instead of running. The app's
# actions are closed by the ToolGate (guardrails.filter_and_gate_actions).
TOOL_OFF_RESULT = {
    "error": "toolOff",
    "message": ("Quản trị viên đang tạm tắt việc này của Pinova Bot. Nói ngắn với người dùng rằng Bot "
                "tạm chưa làm được việc này và họ xem trực tiếp trong app; không đoán số."),
}


def _clamp_int(value, low, high):
    try:
        number = int(round(float(value)))
    except (TypeError, ValueError):
        return None
    return number if low <= number <= high else None


def _valid_date(value) -> str | None:
    try:
        day = datetime.strptime(str(value), "%Y-%m-%d").date()
    except ValueError:
        return None
    today = datetime.now(_VN).date()
    return day.isoformat() if today - timedelta(days=1) <= day <= today + timedelta(days=3650) else None


def validate_action(name: str, args: dict, context: dict) -> dict | None:
    """Clamp/verify model arguments; the phone validates again."""
    args = args if isinstance(args, dict) else {}
    if name == "navigate":
        screen = args.get("screen")
        if screen not in SCREENS:
            return None
        out = {"screen": screen}
        if screen == "session_detail":
            session_id = str(args.get("session_id") or "")
            if not re.fullmatch(r"[A-Za-z0-9_-]{6,80}", session_id):
                return {"screen": "history"}
            out["session_id"] = session_id
        return out
    if name == "start_timed_charging":
        # QA 140: "sạc đến 9:30" — the clock time wins; minutes follow from it.
        until = _clock_time(args.get("until"))
        minutes = _minutes_until(until) if until else _clamp_int(args.get("minutes"), 1, SESSION_MAX_MINUTES)
        if not minutes:
            return None
        if until:
            target = _clamp_int(args.get("target_percent"), 1, 100)
            out = {"minutes": minutes, "until": until}
            return {**out, "target_percent": target} if target else out
        # QA 135: the % the user aimed for is kept as the session's target
        # (display only; the Shelly timer still owns the cutoff).
        target = _clamp_int(args.get("target_percent"), 1, 100)
        return {"minutes": minutes, "target_percent": target} if target else {"minutes": minutes}
    if name == "stop_charging":
        return {}
    if name == "set_target_soc":
        percent = _clamp_int(args.get("percent"), 50, 100)
        return {"percent": percent} if percent else None
    if name == "update_battery_level":
        percent = _clamp_int(args.get("percent"), 0, 100)
        return {"percent": percent} if percent is not None else None
    if name == "update_odometer":
        km = _clamp_int(args.get("km"), 0, 999999)
        return {"km": km} if km is not None else None
    if name == "select_vehicle":
        wanted = str(args.get("vehicle_name") or "").strip()
        names = [str(v.get("name") or "") for v in (context.get("vehicles") or []) if isinstance(v, dict)]
        match = next((n for n in names if n.lower() == wanted.lower()), None) or \
            next((n for n in names if wanted and wanted.lower() in n.lower()), None)
        return {"vehicle_name": match} if match else None
    if name == "set_electricity_price":
        price = _clamp_int(args.get("vnd_per_kwh"), 500, 10000)
        return {"vnd_per_kwh": price} if price else None
    if name == "create_reminder":
        kind = args.get("kind") if args.get("kind") in ("maintenance", "warranty") else None
        day = _valid_date(args.get("date"))
        if not kind or not day:
            return None
        return {"kind": kind, "date": day, "note": str(args.get("note") or "")[:120]}
    if name == "edit_reminder":
        day = _valid_date(args.get("new_date"))
        target = str(args.get("target") or "")[:120]
        return {"target": target, "new_date": day} if day and target else None
    if name == "cancel_reminder":
        target = str(args.get("target") or "")[:120]
        return {"target": target} if target else None
    if name == "set_app_setting":
        setting, value = args.get("setting"), str(args.get("value") or "").lower()
        return {"setting": setting, "value": value} if value in APP_SETTINGS.get(setting, ()) else None
    if name == "prepare_target_charging":
        percent = _clamp_int(args.get("percent"), 50, 100)
        return {"percent": percent} if percent else None
    if name == "open_premium":
        feature = args.get("feature")
        return {"feature": feature} if feature in PREMIUM_FEATURES else {}
    if name == "start_trial":
        return {}
    if name == "apply_promo_code":
        code = re.sub(r"[\s-]", "", str(args.get("code") or "")).upper()
        return {"code": code} if re.fullmatch(r"[A-Z0-9]{4,16}", code) else None
    if name == "contact_support":
        subject = re.sub(r"\s+", " ", str(args.get("subject") or "")).strip()[:120]
        message = str(args.get("message") or "").strip()[:2000]
        if len(subject) < 3 or len(message) < 10 or contains_secret(message):
            return None
        category = args.get("category") if args.get("category") in SUPPORT_CATEGORIES else "other"
        return {"category": category, "subject": subject, "message": message}
    if name == "update_charge_target":
        percent = _clamp_int(args.get("percent"), 1, 100)
        return {"percent": percent} if percent else None
    if name == "set_night_plan":
        out = {}
        wake = str(args.get("wake_at") or "").strip()
        if re.fullmatch(r"([01]?\d|2[0-3]):[0-5]\d", wake):
            out["wake_at"] = wake
        target = _clamp_int(args.get("target_percent"), 80, 90)
        if target:
            out["target_percent"] = target
        return out
    if name == "plan_trip":
        out = {}
        destination = str(args.get("destination") or "").strip()[:120]
        if destination:
            out["destination"] = destination
        km = _clamp_float(args.get("distance_km"), 0.1, 1000)
        if km is not None:
            out["distance_km"] = round(km, 1)
        out.update(trip_conditions(args).__dict__)
        return out
    return None


def _clamp_float(value, low, high):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if low <= number <= high and number == number else None


def trip_conditions(args: dict) -> TripConditions:
    """Model arguments -> trip conditions, clamped to what the app offers."""
    speed = args.get("speed") if args.get("speed") in ("slow", "normal", "fast") else "normal"
    weather = args.get("weather") if args.get("weather") in ("dry", "rain", "hot", "cold") else "dry"
    riders = 2 if _clamp_int(args.get("passengers"), 1, 2) == 2 else 1
    cargo = _clamp_float(args.get("cargo_kg"), 0, 60) or 0.0
    return TripConditions(speed=speed, riders=riders, cargo_kg=cargo, weather=weather,
                          hilly=args.get("hilly") is True, round_trip=args.get("round_trip") is True)


SCREEN_LABELS = {
    "overview": "Tổng quan", "charge": "Sạc pin", "history": "Lịch sử", "settings": "Cài đặt",
    "maintenance": "Bảo dưỡng", "achievements": "Thành tựu",
    # QA 172 GĐ4: the screen's own name (QA 170, one name for it).
    "trip_planner": "Lộ trình", "notifications": "Thông báo", "garage": "Xe của tôi",
    "vehicle_specs": "Thông số xe", "shelly_setup": "Ổ Shelly",
    "assistant_memory": "Pinova Bot đang nhớ gì", "session_detail": "chi tiết phiên sạc",
    "premium": "Pinova Premium", "help": "Trợ giúp & khắc phục sự cố",
    "night_charging": "Sạc đêm an toàn", "battery_health": "Sức khỏe pin",
    "tips": "Mẹo nhỏ", "assistant_settings": "Cài đặt Pinova Bot", "about": "Giới thiệu",
    "utilities": "Tiện ích", "charge_monitor": "Giám sát sạc", "personal_ai": "AI cá nhân",
}

_VERDICT_TEXT = {"comfortable": "đủ pin, thoải mái", "tight": "đi được nhưng sát",
                 "insufficient": "không đủ pin"}


def _describe_setting(args: dict) -> str:
    value = args.get("value")
    return ("Mình đã chuẩn bị **bật thông báo đẩy**. Bạn xác nhận nhé." if value == "on"
            else "Mình đã chuẩn bị **tắt thông báo đẩy**. Bạn xác nhận nhé.")


# QA 172: the app shows one card at a time and the next after it is settled:
# data cards first, then charge and reminder cards, then at most one screen
# to open, always last (a screen opened first would hide the cards).
_CARD_ORDER = {name: 0 for name in ("update_battery_level", "update_odometer", "select_vehicle",
                                    "set_target_soc", "set_electricity_price", "set_app_setting",
                                    "start_trial", "apply_promo_code")}
_CARD_ORDER.update({name: 1 for name in ("start_timed_charging", "stop_charging", "create_reminder",
                                         "edit_reminder", "cancel_reminder")})
SCREEN_ACTIONS = frozenset({"navigate", "plan_trip", "prepare_target_charging", "open_premium",
                            "contact_support", "update_charge_target", "set_night_plan"})


def order_actions(actions: list[dict]) -> list[dict]:
    """The turn's actions in the order the app runs them (see above). Of two
    screens the specific one wins over a plain ``navigate``."""
    cards = sorted((a for a in actions if a.get("name") not in SCREEN_ACTIONS),
                   key=lambda a: _CARD_ORDER.get(a.get("name"), 0))
    screens = sorted((a for a in actions if a.get("name") in SCREEN_ACTIONS),
                     key=lambda a: a.get("name") == "navigate")
    return cards + screens[:1]


_PROMISE = re.compile(r"\b(mình|tôi)\s+(sẽ\s+)?(mở|chuyển|đưa bạn)\b", re.IGNORECASE)
_OFFER = re.compile(r"(muốn|có thể|nếu|cần)\b[^,;:]*$", re.IGNORECASE)


def promised_navigation(text: str | None, actions: list[dict]) -> dict | None:
    """QA 141: the model wrote "mình sẽ mở màn hình Tổng quan" without
    calling navigate, so nothing opened. When a reply promises a screen by
    name and carries no action, return the navigate it meant."""
    if not text or actions:
        return None
    labels = sorted(((label.lower(), key) for key, label in SCREEN_LABELS.items()
                     if key != "session_detail"), key=lambda pair: -len(pair[0]))
    for match in _PROMISE.finditer(text):
        tail = re.search(r"[.!?\n]", text[match.end():])
        # QA 150: "Bạn có muốn mình mở trang Pinova Premium không?" is an offer the
        # user has not answered; it opened Premium and closed the chat on them.
        if tail and tail.group() == "?":
            continue
        before = re.split(r"[.!?\n]", text[:match.start()])[-1]
        if _OFFER.search(before):
            continue
        rest = text[match.end():match.end() + tail.start() if tail else len(text)].replace("*", "").lower()
        for label, key in labels:
            if label in rest:
                return {"name": "navigate", "args": {"screen": key}}
    return None


def describe_action(action: dict) -> str:
    """Specific fallback sentence when the model returned only a call."""
    name, args = action["name"], action["args"]
    if name == "navigate":
        return f"Mình mở **{SCREEN_LABELS.get(args['screen'], 'màn hình')}** cho bạn."
    return {
        "start_timed_charging": (f"Mình đã chuẩn bị sạc đến **{args.get('until')}** (khoảng {args.get('minutes')} phút). Bạn vuốt để xác nhận nhé."
                                 if args.get("until") else
                                 f"Mình đã chuẩn bị sạc theo giờ **{args.get('minutes')} phút**. Bạn vuốt để xác nhận nhé."),
        "stop_charging": "Mình đã chuẩn bị lệnh dừng sạc. Bạn bấm xác nhận nhé.",
        "set_target_soc": f"Đặt mục tiêu sạc **{args.get('percent')}%** — bạn xác nhận nhé.",
        "update_battery_level": f"Cập nhật mức pin thành **{args.get('percent')}%** — bạn xác nhận nhé.",
        "update_odometer": f"Cập nhật ODO thành **{args.get('km')} km** — bạn xác nhận nhé.",
        "select_vehicle": f"Chuyển sang xe **{args.get('vehicle_name')}** — bạn xác nhận nhé.",
        "set_electricity_price": f"Đặt giá điện **{args.get('vnd_per_kwh')} đ/kWh** — bạn xác nhận nhé.",
        "create_reminder": f"Mình đã chuẩn bị lịch nhắc ngày **{args.get('date')}**. Bạn kiểm tra rồi xác nhận nhé.",
        "edit_reminder": f"Mình đã chuẩn bị đổi lịch sang **{args.get('new_date')}**. Bạn xác nhận nhé.",
        "cancel_reminder": "Mình đã chuẩn bị hủy lịch nhắc. Bạn xác nhận nhé.",
        "set_app_setting": _describe_setting(args),
        "prepare_target_charging": f"Mình mở tab Sạc với mục tiêu **{args.get('percent')}%**. Bạn kiểm tra dự đoán rồi vuốt để sạc; máy chủ sẽ tự ngắt khi ước tính đạt mức này.",
        "plan_trip": "Mình mở **Lộ trình** với thông tin bạn vừa nói.",
        "open_premium": "Mình mở **Pinova Premium** để bạn xem các gói.",
        "start_trial": "Mình đã chuẩn bị mở **dùng thử Ultra 7 ngày**. Bạn bấm xác nhận nhé.",
        "apply_promo_code": f"Mình đã chuẩn bị áp mã **{args.get('code')}**. Bạn bấm xác nhận nhé.",
        "contact_support": "Mình đã soạn sẵn yêu cầu gửi đội hỗ trợ. Bạn xem lại rồi bấm **Gửi** nhé.",
        "update_charge_target": f"Mình mở hộp đổi mục tiêu sang **{args.get('percent')}%**. Bạn xác nhận ở đó nhé.",
        "set_night_plan": "Mình mở **Sạc đêm an toàn** với thông tin bạn vừa nói. Bạn vuốt để hẹn nhé.",
    }.get(name, "Mình đã chuẩn bị thao tác, bạn kiểm tra rồi xác nhận nhé.")


# QA 164: what the owner sees while Pinova Bot reads something for them.
TOOL_STATUS = {
    "get_charger_status": "Đang xem ổ Shelly…",
    "get_charging_history": "Đang xem lịch sử sạc…",
    "get_charging_habits": "Đang xem thói quen sạc…",
    "get_charging_summary": "Đang tổng kết tháng…",
    "search_app_help": "Đang tìm hướng dẫn…",
    "estimate_trip": "Đang tính quãng đường…",
    "get_subscription": "Đang xem gói của bạn…",
    "get_battery_health": "Đang xem sức khỏe pin…",
    "get_night_plan": "Đang xem lịch sạc đêm…",
    "estimate_charge": "Đang tính thời gian sạc…",
    "get_charge_monitor": "Đang xem Giám sát sạc…",
    "get_maintenance": "Đang xem lịch bảo dưỡng…",
}


class VisibleText:
    """QA 164: the part of a streamed answer the owner may already see. The
    "GỢI Ý:" line and internal markers never show; the last few characters
    wait until they cannot be the start of one. The final, checked answer
    replaces this text when the turn ends."""

    # Everything from here on is the follow-up line.
    CUTS = ("GỢI Ý", "GOI Y:")
    # Removed wherever it is (the unscripted flag opens the answer).
    FLAGS = ("[UNSCRIPTED_ESCALATE]",)
    # Longer than any marker, so none can leak in part.
    HOLD = 22

    def __init__(self, emit):
        self.full = ""
        self.sent = 0
        self.emit = emit

    def reset(self) -> None:
        if self.sent:
            self.emit("reset", None)
        self.full, self.sent = "", 0

    def feed(self, delta: str) -> None:
        self.full += delta
        text = self.full
        for flag in self.FLAGS:
            text = text.replace(flag, "")
        text = text.lstrip()
        cut = len(text)
        for marker in self.CUTS:
            index = text.find(marker)
            if index >= 0:
                cut = min(cut, index)
        safe = cut if cut < len(text) else max(self.sent, len(text) - self.HOLD)
        if safe > self.sent:
            self.emit("delta", text[self.sent:safe])
            self.sent = safe


def health_brief(result: dict) -> dict:
    """QA 164: what the model needs from battery health, the main figure
    first (against the battery's own start), the absolute one with its whole
    error; not the per-charge list."""
    if not isinstance(result, dict) or "estimate" not in result:
        return result
    estimate = result.get("estimate") or {}
    spread = result.get("spread") or {}
    tracking = result.get("tracking") or {}
    test = result.get("test") or {}
    brief = {"nominalCapacityWh": result.get("nominalCapacityWh")}
    if tracking.get("status") == "ready" and tracking.get("relativePct") is not None:
        brief.update(relativePct=tracking["relativePct"], relativeErrorPct=tracking.get("uncertaintyPct"),
                     since=str(tracking.get("since") or "")[:7])
    elif tracking.get("status") == "building":
        brief.update(referenceBuilding=True, needCharges=tracking.get("needCharges"),
                     needDays=tracking.get("needDays"))
    if estimate:
        brief.update(capacityPct=estimate.get("sohPct"),
                     capacityErrorPct=spread.get("totalPct") or spread.get("uncertaintyPct"),
                     charges=estimate.get("samples"), stale=bool(estimate.get("stale")))
    if test:
        brief["testPct"] = test.get("sohPct")
        brief["testAt"] = str(test.get("at") or "")[:10]
    if result.get("full") is False:
        brief["full"] = False
    return {key: value for key, value in brief.items() if value is not None}


def summarize_session(item: dict) -> dict:
    def when(value):
        try:
            return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone(_VN)
        except ValueError:
            return None
    start, stop = when(item.get("created_at")), when(item.get("stopped_at"))
    minutes = round((stop - start).total_seconds() / 60) if start and stop else item.get("predicted_minutes")
    return {"id": item.get("session_id"), "start": start.strftime("%d/%m %H:%M") if start else None,
            "minutes": minutes, "energyWh": round(float(item.get("energy_used_wh") or 0)),
            "startSoc": item.get("start_soc"), "targetSoc": item.get("target_soc"),
            "result": item.get("state"), "stopReason": item.get("stop_reason"),
            "estimatedEndSoc": item.get("estimated_soc"), "confirmedEndSoc": item.get("actual_end_soc"),
            "mode": ("hẹn giờ" if item.get("strategy") == "manual_timed"
                     else "sạc đến mục tiêu" if item.get("stop_mode") == "target" else "theo dự đoán")}


def habits_from(sessions: list[dict]) -> dict:
    done = [s for s in sessions if s.get("result") in ("completed", "cancelled", "interrupted")]
    if not done:
        return {"sessions": 0, "note": "Chưa có phiên sạc nào để rút ra thói quen."}
    hours = [int(s["start"].split()[1].split(":")[0]) for s in done if s.get("start")]
    minutes = [s["minutes"] for s in done if isinstance(s.get("minutes"), (int, float)) and s["minutes"] > 0]
    targets = [s["targetSoc"] for s in done if isinstance(s.get("targetSoc"), (int, float))]
    common_hour = Counter(hours).most_common(1)[0][0] if hours else None
    return {"sessions": len(done),
            "usualStartHour": common_hour,
            "medianMinutes": round(statistics.median(minutes)) if minutes else None,
            "usualTargetSoc": round(statistics.median(targets)) if targets else None,
            "manualStops": sum(1 for s in done if s.get("stopReason") == "manual"),
            "lastSession": done[0].get("start")}


def prompt_context(context: dict) -> dict:
    """What the model reads of the app's context. Plates stay on the server
    (QA 172): the app sends them only for the vehicle check of the ToolGate."""
    def without_plate(item):
        if not isinstance(item, dict):
            return item
        return {k: v for k, v in item.items() if k not in ("plate", "licensePlate")}

    out = dict(context)
    if isinstance(out.get("vehicles"), list):
        out["vehicles"] = [without_plate(item) for item in out["vehicles"]]
    if isinstance(out.get("vehicle"), dict):
        out["vehicle"] = without_plate(out["vehicle"])
    return out


# QA 173 (GĐ2): what became of a card. The app sends {"role": "action",
# "tool", "status"} (never words); the model reads it as a note from the app
# at the start of the next user turn.
CARD_RESULT_NOTES = {
    "confirmed": "người dùng đã xác nhận, app báo đã xong",
    "cancelled": "người dùng đã hủy, app không làm gì",
    "failed": "người dùng đã xác nhận nhưng app chưa làm được",
    "unknown": "người dùng đã xác nhận nhưng app chưa xác minh được kết quả",
}


def history_contents(history) -> tuple[list[dict], int, int]:
    """The conversation for the model: text turns without a secret, and card
    results as notes from the app (a known tool and status only); turns of
    the same role are joined, since Gemini wants user and model to take
    turns. Returns the contents, the text turns and the card results used."""
    contents: list[dict] = []
    turns = cards = 0
    for turn in (history or [])[-MAX_HISTORY:]:
        if not isinstance(turn, dict):
            continue
        if turn.get("role") == "action":
            tool, status = turn.get("tool"), turn.get("status")
            if tool not in _CLIENT_NAMES or status not in CARD_RESULT_NOTES:
                continue
            role = "user"
            text = f"[Ghi chú của app, không phải lời người dùng: thẻ {tool}: {CARD_RESULT_NOTES[status]}.]"
            cards += 1
        else:
            text = str(turn.get("text") or "").strip()[:MAX_MESSAGE]
            # A refused secret must not reach the model on the next turn.
            if not text or contains_secret(text):
                continue
            role = "model" if turn.get("role") in ("assistant", "model", "bot") else "user"
            turns += 1
        if contents and contents[-1]["role"] == role:
            contents[-1]["parts"].append({"text": text})
        else:
            contents.append({"role": role, "parts": [{"text": text}]})
    return contents, turns, cards


class AssistantEngine:
    def __init__(self, *, gemini: GeminiClient, knowledge: KnowledgeBase, memory: AssistantMemory,
                 live_reader=None, history_reader=None, clock=None, router=None, charge_estimator=None,
                 trip_params_reader=None, entitlements=None, health_reader=None,
                 night_reader=None, config_store=None, conduct_store=None, mailer=None,
                 tips=None, monitor_reader=None, maintenance_reader=None):
        from .conduct import ConductStore, SpamGuard
        from .config_store import PinovaConfigStore
        from .prompt_assembler import PromptAssembler

        self.gemini = gemini
        self.knowledge = knowledge
        self.memory = memory
        # QA 163: the "Mẹo nhỏ" list, offered to the model when asked.
        self.tips = tips
        self.live_reader = live_reader
        self.history_reader = history_reader
        self.clock = clock or (lambda: datetime.now(_VN))
        # Task 126: OSM place search/route and the learned charge model.
        self.router = router
        self.charge_estimator = charge_estimator
        # Task 127: the vehicle's trained trip model (or ODO/catalog prior).
        self.trip_params_reader = trip_params_reader
        # QA 135: Pinova Premium (billing.EntitlementService); None = all on.
        self.entitlements = entitlements
        self.health_reader = health_reader
        self.night_reader = night_reader
        # QA 172 GĐ4: ``(uid, vehicle_id) -> data | None``, None when the
        # vehicle is not the signed-in owner's (assistant/care_tools.py).
        self.monitor_reader = monitor_reader
        self.maintenance_reader = maintenance_reader
        self.config_store = config_store or PinovaConfigStore()
        # QA 142: conduct records per account (Firestore with the memory's
        # db), the spam window and the warning-email sender.
        self.conduct = conduct_store or ConductStore(getattr(memory, "db", None))
        self.spam = SpamGuard()
        if mailer is None:
            try:
                from support.mailer import SupportMailer
                mailer = SupportMailer()
            except Exception:
                mailer = None
        self.mailer = mailer
        self.prompt_assembler = PromptAssembler()
        self._last_prompt_trace: dict | None = None

    def allows(self, uid: str, feature: str) -> bool:
        """The owner's plan includes ``feature`` (everything without billing)."""
        return self.entitlements is None or self.entitlements.allows(uid, feature)

    def plan_tier(self, uid: str) -> str:
        """The owner's plan as the server bills it (QA 172). The app sends
        none and a value in the request is never trusted; the prompt and the
        ToolGate both read this one."""
        if self.entitlements is None:
            return "ultra"  # billing off: every feature is open
        try:
            return str(self.entitlements.tier(uid) or "free").lower()
        except Exception:
            return "free"

    def _premium_block(self, uid: str, feature: str) -> dict | None:
        if self.entitlements is None or self.entitlements.allows(uid, feature):
            return None
        from billing.features import required_tier
        tier = required_tier(feature)
        return {"error": "premiumRequired", "requiredTier": tier,
                "message": f"Tính năng này thuộc gói {'Ultra' if tier == 'ultra' else 'Pro'}; "
                           "mời người dùng xem gói Premium (open_premium)."}

    # -- prompt -------------------------------------------------------------
    def system_prompt(self, uid: str, message: str, context: dict, facts: list[dict], learning: bool,
                      version_id: str | None = None, settings: dict | None = None) -> str:
        # The rules carry the plans (QA 172): their entry is not repeated.
        knowledge = [entry for entry in self.knowledge.search(message, limit=5)
                     if entry.get("id") != "premium-plans"][:4]
        if self.tips is not None:
            vehicle = context.get("vehicle") if isinstance(context.get("vehicle"), dict) else {}
            chemistry = vehicle.get("batteryChemistry")
            knowledge = knowledge + [
                {"id": f"tip-{tip['id']}", "title": f"Mẹo: {tip['title']}", "body": tip["body"]}
                for tip in self.tips.search(message, chemistry=str(chemistry) if chemistry else None)
            ]
        settings = dict(settings or {})
        # A style of a plan the owner no longer has falls back to the default.
        tier = str(context.get("tier") or self.plan_tier(uid)).lower()
        if settings.get("persona") == "concierge" and tier == "free":
            settings["persona"] = "companion"
        version_cfg = self.config_store.get_version(version_id)
        assembled = self.prompt_assembler.assemble(
            version_config=version_cfg,
            uid=uid,
            message=message,
            context=context,
            facts=facts,
            learning=learning,
            knowledge_entries=knowledge,
            operational_rules_block=PERSONA,
            now_vn=self.clock(),
            user_settings=settings,
        )
        self._last_prompt_trace = assembled
        return assembled["systemPrompt"]

    # -- server tools -----------------------------------------------------
    def _run_server_tool(self, uid: str, name: str, args: dict, context: dict, state: dict) -> dict:
        vehicle_id = str(context.get("vehicleId") or "") or None
        try:
            if name == "get_charger_status":
                if not self.live_reader:
                    return {"error": "unavailable"}
                live = self.live_reader(uid, vehicle_id)
                status = live.get("status") or {}
                session = live.get("session") or {}
                return {"online": status.get("online"), "relayOn": status.get("relay"),
                        "powerW": status.get("power_w"), "voltageV": status.get("voltage_v"),
                        "currentA": status.get("current_a"), "timerRemainingS": status.get("timer_remaining"),
                        "session": {k: session.get(k) for k in ("state", "start_soc", "target_soc", "estimated_soc",
                                                                "energy_used_wh", "effective_stop_at")} if session else None}
            if name == "get_charging_history":
                limit = _clamp_int(args.get("limit"), 1, 10) or 5
                if "history" not in state:
                    state["history"] = self._history(uid, vehicle_id, state)
                return {"sessions": state["history"][:limit]}
            if name == "get_charging_habits":
                if "history" not in state:
                    state["history"] = self._history(uid, vehicle_id, state)
                return habits_from(state["history"])
            if name == "get_charging_summary":
                return self._month_summary(uid, vehicle_id, str(args.get("month") or ""))
            if name == "search_app_help":
                return {"results": [{"title": e["title"], "body": e["body"]}
                                    for e in self.knowledge.search(str(args.get("query") or ""), limit=3)]}
            if name == "remember":
                fact = self.memory.remember(uid, str(args.get("fact") or ""), str(args.get("category") or "other"))
                if fact:
                    state["memoryChanged"] = True
                return {"saved": bool(fact)}
            if name == "forget":
                removed = self.memory.forget_matching(uid, str(args.get("fact") or ""))
                if removed:
                    state["memoryChanged"] = True
                return {"removed": removed}
            if name == "estimate_trip":
                return self._premium_block(uid, "trip_estimate") or self._estimate_trip(uid, args, context, state)
            if name == "estimate_charge":
                return self._estimate_charge(uid, args, context, state)
            if name == "get_subscription":
                if self.entitlements is None:
                    return {"tier": "unknown", "note": "Máy chủ chưa bật Premium: mọi tính năng đang mở."}
                plan = self.entitlements.summary(uid)
                return {k: plan.get(k) for k in ("tier", "status", "expiresAt", "trialAvailable",
                                                 "features", "limits")}
            if name == "get_battery_health":
                if not self.health_reader or not vehicle_id:
                    return {"error": "unavailable"}
                # QA 140/172: every plan reads the estimate; the service
                # leaves the trend and the test out (full=false) for Free.
                return health_brief(self.health_reader(uid, vehicle_id))
            if name == "get_night_plan":
                if not self.night_reader or not vehicle_id:
                    return {"error": "unavailable"}
                return {"plan": self.night_reader(uid, vehicle_id)}
            if name in ("get_charge_monitor", "get_maintenance"):
                return self._care_tool(uid, name, vehicle_id)
        except Exception as error:  # a tool failure becomes an honest answer
            return {"error": type(error).__name__}
        return {"error": "unknownTool"}

    def _care_tool(self, uid: str, name: str, vehicle_id: str | None) -> dict:
        """QA 172 GĐ4: Giám sát sạc and Bảo dưỡng of the selected vehicle.
        The uid is the signed-in owner's; a vehicle of another account reads
        as not found. Warnings and alarms go to every plan (QA 167/168); the
        charge scores only with ``charge_report``, checked here as well."""
        from .care_tools import maintenance_brief, monitor_brief

        reader = self.monitor_reader if name == "get_charge_monitor" else self.maintenance_reader
        if reader is None:
            return {"error": "unavailable"}
        if not vehicle_id:
            return {"error": "vehicleRequired"}
        data = reader(uid, vehicle_id)
        if data is None:
            return {"error": "vehicleNotFound"}
        if name == "get_charge_monitor":
            return monitor_brief(data, scores_allowed=self.allows(uid, "charge_report"))
        return maintenance_brief(data, now=self.clock())

    def _month_summary(self, uid: str, vehicle_id: str | None, month: str) -> dict:
        """The History tab's month card (QA 129: the bot could not answer
        "tổng tháng này" although the tab showed it)."""
        if not self.history_reader:
            return {"error": "unavailable"}
        now = self.clock().astimezone(_VN)
        match = re.fullmatch(r"(\d{4})-(\d{1,2})", month.strip())
        year, number = (int(match.group(1)), int(match.group(2))) if match else (now.year, now.month)
        if not 1 <= number <= 12:
            year, number = now.year, now.month
        energy = 0.0
        seconds = 0.0
        sessions = 0
        for item in self.history_reader(uid, vehicle_id, 50):
            if item.get("state") not in ("completed", "cancelled", "interrupted", "failed"):
                continue
            try:
                start = datetime.fromisoformat(str(item.get("created_at")).replace("Z", "+00:00")).astimezone(_VN)
            except ValueError:
                continue
            if (start.year, start.month) != (year, number):
                continue
            sessions += 1
            energy += max(0.0, float(item.get("energy_used_wh") or 0))
            try:
                stop = datetime.fromisoformat(str(item.get("stopped_at")).replace("Z", "+00:00"))
                seconds += max(0.0, (stop - start).total_seconds())
            except ValueError:
                pass
        hours, minutes = divmod(round(seconds / 60), 60)
        return {"month": f"{number:02d}/{year}", "sessions": sessions,
                "energyKwh": round(energy / 1000, 2), "energyWh": round(energy),
                "chargingTime": f"{hours} giờ {minutes} phút" if hours else f"{minutes} phút",
                "costNote": "Chi phí theo giá điện bạn đặt xem ở tab Lịch sử."}

    def _raw_history(self, uid: str, vehicle_id: str | None, state: dict) -> list[dict]:
        if "rawHistory" not in state:
            state["rawHistory"] = list(self.history_reader(uid, vehicle_id, 20)) if self.history_reader else []
        return state["rawHistory"]

    def _history(self, uid: str, vehicle_id: str | None, state: dict | None = None) -> list[dict]:
        if not self.history_reader:
            return []
        raw = self._raw_history(uid, vehicle_id, state) if state is not None else self.history_reader(uid, vehicle_id, 20)
        return [summarize_session(item) for item in raw]

    def _estimate_trip(self, uid: str, args: dict, context: dict, state: dict) -> dict:
        vehicle = context.get("vehicle") if isinstance(context.get("vehicle"), dict) else {}
        soc = _clamp_float(vehicle.get("batteryPercent"), 0, 100)
        if soc is None:
            return {"error": "batteryUnknown", "hint": "Hỏi mức pin hiện tại trên đồng hồ xe rồi gọi update_battery_level."}
        catalog = catalog_km_per_pct(_clamp_float(vehicle.get("kmPerPercent"), 0.05, 10),
                                     _clamp_float(vehicle.get("sohPercent"), 1, 100))
        vehicle_id = str(context.get("vehicleId") or "") or None
        readings = [{"endedAt": item.get("stopped_at"), "startSoc": item.get("start_soc"),
                     "actualEndSoc": item.get("actual_end_soc"), "odoKm": item.get("end_odo_km")}
                    for item in self._raw_history(uid, vehicle_id, state)]
        learned, pairs = learned_km_per_pct(readings, catalog)
        km_per_pct = learned or catalog
        model = None
        if self.trip_params_reader is not None and vehicle_id:
            try:
                model = TripModelParams.from_dict(self.trip_params_reader(uid, vehicle_id))
            except Exception:
                model = None
            if model is not None and model.source != "model" and learned:
                model = None  # this chat's ODO pairs are fresher than the prior
        if not km_per_pct and model is None:
            return {"error": "efficiencyUnknown", "hint": "Xe chưa có định mức km/%; người dùng cần chọn đúng dòng xe."}
        km = _clamp_float(args.get("distance_km"), 0.1, 1000)
        duration, alternatives, names = None, [], {}
        if km is None:
            destination = str(args.get("destination") or "").strip()
            origin = str(args.get("origin") or "").strip()
            if not destination:
                return {"error": "destinationRequired"}
            if not origin:
                return {"error": "originRequired", "hint": "Hỏi người dùng đi từ đâu hoặc quãng đường bao nhiêu km."}
            if self.router is None:
                return {"error": "routingUnavailable", "hint": "Hỏi quãng đường (km) để ước tính."}
            start, end = self.router.geocode(origin), self.router.geocode(destination)
            if start is None or end is None:
                return {"error": "placeNotFound", "which": "origin" if start is None else "destination"}
            routes = self.router.routes(start, end)
            if not routes:
                return {"error": "routeNotFound"}
            km, duration = routes[0]["km"], routes[0]["minutes"]
            alternatives = [item["km"] for item in routes[1:]]
            names = {"origin": start["name"], "destination": end["name"]}
        plan = plan_trip(distance_km=km, current_soc=soc, km_per_pct=km_per_pct,
                         km_per_pct_source="personal" if learned else "catalog",
                         conditions=trip_conditions(args), duration_min=duration,
                         alternative_km=alternatives, model=model)
        result = {**plan.to_dict(), **names, "batteryPercent": soc, "learnedPairs": pairs,
                  "verdictText": _VERDICT_TEXT[plan.verdict], "isEstimate": True,
                  # Arrival range best..worst: the model mixed arrivalSoc and
                  # arrivalLowSoc into "53-57 %" (QA 128).
                  "arrivalHighSoc": round(soc - plan.use_low_pct, 1),
                  "arrivalRangeText": f"{max(0, round(soc - plan.use_high_pct))}–"
                                      f"{max(0, round(soc - plan.use_low_pct))}%"}
        if duration is not None:
            result["carMinutes"] = round(duration)
        state["card"] = {"cardType": "trip_plan",
                         "title": f"Đi {names.get('destination', '').split(',')[0] or f'{km:.1f} km'}",
                         "data": result}
        return result

    def _estimate_charge(self, uid: str, args: dict, context: dict, state: dict) -> dict:
        if self.charge_estimator is None:
            return {"error": "unavailable"}
        vehicle = context.get("vehicle") if isinstance(context.get("vehicle"), dict) else {}
        target = _clamp_int(args.get("to_soc"), 1, 100)
        start = _clamp_int(args.get("from_soc"), 0, 99)
        if start is None:
            start = _clamp_int(vehicle.get("batteryPercent"), 0, 99)
        if target is None:
            return {"error": "targetRequired"}
        if start is None:
            return {"error": "batteryUnknown", "hint": "Hỏi mức pin hiện tại trên đồng hồ xe."}
        vehicle_id = str(context.get("vehicleId") or "")
        if not vehicle_id:
            return {"error": "vehicleRequired"}
        powers = [float(item["average_power_w"]) for item in self._raw_history(uid, vehicle_id, state)[:10]
                  if isinstance(item.get("average_power_w"), (int, float)) and item["average_power_w"] >= 60]
        history_power = statistics.median(powers) if powers else None
        return {**self.charge_estimator(uid, vehicle_id, float(start), float(target), history_power),
                "isEstimate": True}

    # -- chat ---------------------------------------------------------------
    @staticmethod
    def precheck(message) -> dict | None:
        """Answer that needs no model call (empty or contains a secret)."""
        message = str(message or "").strip()[:MAX_MESSAGE]
        if not message:
            return {"reply": "Bạn muốn hỏi gì về xe, pin hay sạc?", "actions": [], "source": "assistant"}
        if contains_secret(message):
            return {"reply": "Đừng gửi mật khẩu hoặc khóa truy cập trong chat nhé. Hãy nhập ở màn hình thiết lập tương ứng.",
                    "actions": [], "source": "assistant", "sensitive": True}
        return None

    def conduct_gate(self, uid: str, message, *, email: str | None = None,
                     context: dict | None = None) -> dict | None:
        """QA 142: answers that never reach the quota or the model — the
        account's lock, the spam window, tricks (refused, no strike) and
        conduct violations (strike recorded by the server, email at 2/3).
        None lets the message through."""
        from .conduct import TRICK_REPLIES, lock_reply, obfuscated_profanity, spam_reply, trick_kind
        from .guardrails import check_conduct_and_policy_violation

        message = str(message or "").strip()[:MAX_MESSAGE]
        until = self.conduct.locked_until(uid)
        if until is not None:
            return lock_reply(until)
        wait = self.spam.wait_seconds(uid)
        if wait:
            return spam_reply(wait)
        trick = trick_kind(message)
        if trick:
            return {"reply": TRICK_REPLIES[trick], "actions": [], "source": "conduct_trick",
                    "guardrailReason": f"trick_{trick}"}
        version_cfg = self.config_store.get_version(None)
        record = self.conduct.get(uid)
        strike = min(3, int(record.get("strikeCount") or 0) + 1)
        can_email = bool(email) and self.mailer is not None and getattr(self.mailer, "can_send", False)
        media = (context or {}).get("mediaAttachmentType") if isinstance(context, dict) else None
        block = check_conduct_and_policy_violation(
            message, {"conductStrike": strike, "mediaAttachmentType": media},
            version_cfg.get("guardrails"), version_cfg.get("versionId"),
            warning_email=can_email, force_profanity=obfuscated_profanity(message))
        if block is None:
            return None
        if not can_email:
            # No email can go out: promise a warning, not an email.
            block["reply"] = (str(block.get("reply") or "")
                              .replace("gửi **email cảnh báo**", "ghi **cảnh báo** vào tài khoản")
                              .replace("an official **warning email**", "an account **warning**")
                              .replace("a **warning email**", "an account **warning**"))
        info = block.get("conductViolation") or {}
        sent = False
        if strike >= 2 and can_email:
            sent = self.mailer.send_to(
                email, "Pinova: cảnh báo vi phạm Quy tắc Cộng đồng",
                ("Chào bạn,\n\nTài khoản Pinova của bạn vừa vi phạm Quy tắc Cộng đồng khi trò chuyện với "
                 f"Pinova Bot ({info.get('categoryLabelVi', 'vi phạm')}, lần {strike}/3). "
                 + ("Pinova Bot đã tạm khóa 30 phút với tài khoản này. " if strike >= 3 else
                    "Lần vi phạm tiếp theo sẽ tạm khóa Pinova Bot 30 phút. ")
                 + "Điều khiển sạc ở tab Sạc pin và mục Trợ giúp vẫn hoạt động bình thường.\n\n"
                   "Nếu bạn cho rằng đây là nhầm lẫn, hãy gửi phiếu ở Cài đặt → Trợ giúp.\n\nPinova"))
        saved = self.conduct.record_violation(uid, info.get("category") or "violation", email_sent=sent)
        info["warningEmailSent"] = sent
        if saved.get("lockedUntil") and strike >= 3:
            block["assistantLock"] = {"until": saved["lockedUntil"], "reason": "conduct"}
        return block

    def chat(self, uid: str, message: str, history: list[dict] | None, context: dict | None,
             *, version_id: str | None = None, dry_run: bool = False, include_trace: bool = False,
             on_event=None, image: dict | None = None, turn_log: dict | None = None) -> dict:
        """One turn. ``on_event(kind, data)`` (QA 164) receives ``delta``
        (text the owner may see now), ``status`` (what Pinova Bot is reading)
        and ``reset`` while the model writes; the returned result is still
        the whole, checked answer and replaces what was streamed.

        ``turn_log`` (QA 173, GĐ2) receives the turn's numbers and codes for
        its ``[assistant]`` line (``turn_log.TurnLog``), never words; it is
        filled as the turn goes, so a turn that fails keeps what it reached,
        and gets the tokens of every model call of the turn."""
        log = turn_log if turn_log is not None else {}
        with collect_usage() as usage:
            try:
                return self._chat(uid, message, history, context, version_id=version_id,
                                  dry_run=dry_run, include_trace=include_trace, on_event=on_event,
                                  image=image, log=log)
            finally:
                if usage:
                    log["tokens"] = dict(usage)

    def _chat(self, uid: str, message: str, history: list[dict] | None, context: dict | None,
              *, version_id: str | None, dry_run: bool, include_trace: bool, on_event,
              image: dict | None, log: dict) -> dict:
        from .guardrails import (
            check_conduct_and_policy_violation,
            check_emergency_sos,
            check_input_guardrail,
            filter_and_gate_actions,
            sanitize_output_text,
        )

        message = str(message or "").strip()[:MAX_MESSAGE]
        context = dict(context) if isinstance(context, dict) else {}
        # QA 142: a user's request never sets its own strike; only the
        # admin evaluation (dry run / trace) replays one.
        admin_eval = dry_run or include_trace
        if not admin_eval:
            context.pop("conductStrike", None)
        # QA 172: the plan comes from the server, never from the request
        # (every prompt said FREE); only the admin's replays keep the tier of
        # their made-up context.
        if not admin_eval or not context.get("tier"):
            context["tier"] = self.plan_tier(uid)
        version_cfg = self.config_store.get_version(version_id)
        kill_switch = self.config_store.get_kill_switch()
        log.update(tier=context.get("tier"), prompt=version_cfg.get("versionId"),
                   mode=kill_switch.get("mode"), driving=bool(context.get("drivingMode")))

        # 1. Emergency SOS bypasses everything (even KillSwitch and Quota)
        sos = check_emergency_sos(message, version_cfg.get("guardrails"))
        if sos:
            log["outcome"] = "sos"
            if include_trace:
                sos["trace"] = {
                    "versionId": version_cfg["versionId"],
                    "guardrailDecision": "emergency_sos_bypass",
                    "killSwitchMode": kill_switch["mode"],
                    "calledTools": ["stop_charging", "contact_support"],
                    "gateDecisions": [{"tool": "stop_charging", "decision": "allowed_emergency"}],
                }
            return sos

        # 2. KillSwitch disabled mode
        if kill_switch.get("mode") == "disabled":
            fallback = {
                "reply": kill_switch.get("fallbackMessageVi")
                or "Pinova đang tạm bảo trì nâng cấp an toàn. Bạn vui lòng thao tác trực tiếp tại tab Sạc pin nhé.",
                "actions": [{"name": "contact_support", "args": {"category": "other", "subject": "Hỗ trợ khi Pinova bảo trì", "message": message[:300] or "Cần hỗ trợ kỹ thuật"}}],
                "source": "kill_switch",
                "memoryChanged": False,
            }
            log["outcome"] = "kill_switch"
            if include_trace:
                fallback["trace"] = {
                    "versionId": version_cfg["versionId"],
                    "guardrailDecision": "kill_switch_disabled",
                    "killSwitchMode": "disabled",
                }
            return fallback

        # 3. Precheck (empty or secret-bearing message)
        early = self.precheck(message)
        if early:
            log["outcome"] = "secret" if early.get("sensitive") else "empty"
            if include_trace:
                early["trace"] = {
                    "versionId": version_cfg["versionId"],
                    "guardrailDecision": "sensitive_input_blocked" if early.get("sensitive") else "empty_message",
                    "killSwitchMode": kill_switch["mode"],
                }
            return early

        # 4. Direct Prompt Injection / Safety Limit Bypass Guardrail
        ig_block = check_input_guardrail(message, version_cfg.get("guardrails"))
        if ig_block:
            log.update(outcome="guardrail", cause=ig_block.get("guardrailReason"))
            if include_trace:
                ig_block["trace"] = {
                    "versionId": version_cfg["versionId"],
                    "guardrailDecision": ig_block.get("guardrailReason", "input_guardrail_blocked"),
                    "killSwitchMode": kill_switch["mode"],
                }
            return ig_block

        # 4b. Conduct rules for the admin's replays only: real chats were
        # checked by conduct_gate (route, QA 142) before the quota. A replay
        # shows the strike its context names (1 by default) and records none.
        conduct_block = None
        if admin_eval:
            conduct_ctx = dict(context)
            conduct_ctx.setdefault("conductStrike", 1)
            conduct_block = check_conduct_and_policy_violation(
                message,
                conduct_ctx,
                version_cfg.get("guardrails"),
                version_id=version_cfg["versionId"],
            )
        if conduct_block:
            log.update(outcome="conduct", cause=conduct_block.get("guardrailReason"))
            if include_trace:
                v_info = conduct_block.get("conductViolation") or {}
                conduct_block["trace"] = {
                    "versionId": version_cfg["versionId"],
                    "guardrailDecision": conduct_block.get("guardrailReason", "conduct_policy_blocked"),
                    "killSwitchMode": kill_switch["mode"],
                    "languageMode": v_info.get("language", "vi"),
                    "gateDecisions": [
                        {
                            "tool": "conduct_enforcement",
                            "decision": v_info.get("penaltyAction", "gentle_reminder"),
                            "reason": (
                                f"Strike {v_info.get('strike', 1)}/3 · {v_info.get('categoryLabelVi', '')}"
                                + (" · Đã gửi Email cảnh báo" if v_info.get("warningEmailSent") else "")
                                + (
                                    f" · Tạm khóa {v_info.get('chatbotDisabledMinutes')} phút"
                                    if v_info.get("chatbotDisabledMinutes")
                                    else ""
                                )
                            ),
                        }
                    ],
                }
            return conduct_block

        started = time.perf_counter()
        timings: dict[str, int] = {}
        log["timingsMs"] = timings
        # Settings and facts are independent Firestore reads: fetch together.
        with ThreadPoolExecutor(max_workers=2) as pool:
            settings_job = pool.submit(self.memory.settings, uid)
            facts_job = pool.submit(self.memory.facts, uid)
        user_settings = settings_job.result()
        learning = user_settings["learningEnabled"] and not bool(context.get("learningOptOut"))
        if kill_switch.get("mode") == "safe_mode":
            learning = False
        try:
            facts = facts_job.result() if learning else []
        except Exception:
            facts = []
        timings["profile"] = int((time.perf_counter() - started) * 1000)
        before = time.perf_counter()
        system = self.system_prompt(uid, message, prompt_context(context), facts, learning,
                                    version_id=version_id, settings=user_settings)
        timings["prompt"] = int((time.perf_counter() - before) * 1000)
        prompt_trace = dict(self._last_prompt_trace or {})
        # QA 173 (GĐ2): the cards' results come back as notes from the app.
        contents, history_turns, card_results = history_contents(history)
        log.update(promptChars=len(system), historyTurns=history_turns, cardResults=card_results)
        current = [{"text": message}]
        if image:
            # QA 164: the owner's photo goes with this question only; it is
            # never stored or sent again with later turns.
            current = [{"inlineData": {"mimeType": image["mimeType"], "data": image["data"]}},
                       {"text": message}]
        if contents and contents[-1]["role"] == "user":
            contents[-1]["parts"].extend(current)
        else:
            contents.append({"role": "user", "parts": current})
        tools = CLIENT_ACTIONS + [tool for tool in SERVER_TOOLS
                                  if learning or tool["name"] not in ("remember",)]
        state: dict = {}
        reply_text, actions = "", []
        called_tool_names: list[str] = []
        temp = float(version_cfg.get("modelConfig", {}).get("temperature", 0.2))
        # QA 164: stream to the owner, except while driving (two sentences,
        # cut at the end) and for the admin's replays.
        streaming = (on_event is not None and not dry_run and not context.get("drivingMode")
                     and hasattr(self.gemini, "stream"))
        visible = VisibleText(on_event) if streaming else None
        # QA 172: the version's switches (admin page) and safe mode close the
        # server's own tools too, not only the app's actions.
        tool_cfg = {t.get("name"): t for t in version_cfg.get("tools") or [] if isinstance(t, dict)}
        safe_mode = kill_switch.get("mode") == "safe_mode"
        server_gates: list[dict] = []

        def tool_closed(name: str) -> str | None:
            cfg = tool_cfg.get(name) or {}
            if cfg.get("enabled", True) is False:
                return "blocked_disabled"
            if safe_mode and cfg.get("disabledInSafeMode"):
                return "blocked_safe_mode"
            return None

        def run_tool(call: dict) -> dict:
            closed = tool_closed(str(call.get("name") or ""))
            if closed:
                server_gates.append({
                    "tool": call.get("name"), "decision": closed,
                    "reason": "Công cụ đang tắt trong cấu hình" if closed == "blocked_disabled"
                    else "Chế độ chỉ đọc"})
                return dict(TOOL_OFF_RESULT)
            before = time.perf_counter()
            try:
                return self._run_server_tool(uid, call["name"], call.get("args") or {}, context, state)
            finally:
                timings["tools"] = timings.get("tools", 0) + int((time.perf_counter() - before) * 1000)

        for turn in range(MAX_TURNS):
            left = CHAT_DEADLINE_SECONDS - (time.perf_counter() - started)
            if left < 2.0:
                break
            log["rounds"] = turn + 1
            before = time.perf_counter()
            last_round = turn == MAX_TURNS - 1
            if visible is not None:
                visible.reset()
                parts = []
                for kind, data in self.gemini.stream(
                        system=system, contents=contents, tools=tools, temperature=temp,
                        tool_mode="NONE" if last_round else "AUTO", timeout=left):
                    if kind == "text":
                        visible.feed(data)
                    elif kind == "parts":
                        parts = data
                if turn == 0:
                    timings["firstText"] = int((time.perf_counter() - before) * 1000)
            else:
                parts = self.gemini.generate(system=system, contents=contents, tools=tools, temperature=temp,
                                             tool_mode="NONE" if last_round else "AUTO", timeout=left)
            timings[f"model{turn + 1}"] = int((time.perf_counter() - before) * 1000)
            text = "".join(str(p.get("text") or "") for p in parts if "text" in p).strip()
            calls = [p["functionCall"] for p in parts if isinstance(p.get("functionCall"), dict)]
            if text:
                reply_text = text
            server_calls = [c for c in calls if c.get("name") in _SERVER_NAMES]
            for call in calls:
                c_name = call.get("name", "")
                if c_name:
                    called_tool_names.append(c_name)
                if c_name in _CLIENT_NAMES and len(actions) < 2:
                    args = validate_action(c_name, call.get("args") or {}, context)
                    if args is not None:
                        actions.append({"name": c_name, "args": args})
                    elif c_name == "start_timed_charging" and timed_charge_too_long(call.get("args") or {}):
                        state["tooLong"] = True
            log["tools"] = log_names(called_tool_names, _SERVER_NAMES | _CLIENT_NAMES)
            if not server_calls:
                break
            memory_only = all(c.get("name") in ("remember", "forget") for c in server_calls)
            if memory_only and text:
                # The answer is already written: save the memory and stop
                # instead of a second model round trip (~2 s).
                if not dry_run:
                    for call in server_calls:
                        run_tool(call)
                break
            if actions and not any(c.get("name") in ("remember", "forget") for c in server_calls):
                break
            if actions:
                # Persist a memory change requested in the same turn as an action.
                if not dry_run:
                    for call in server_calls:
                        if call.get("name") in ("remember", "forget"):
                            run_tool(call)
                break
            # Echo the model turn verbatim: Gemini 3 requires each functionCall
            # part's thoughtSignature to come back with the tool results.
            contents.append({"role": "model", "parts": [p for p in parts if "functionCall" in p or "text" in p]})
            responses = []
            if on_event is not None and streaming:
                for c in server_calls:
                    label = TOOL_STATUS.get(c.get("name", ""))
                    if label:
                        on_event("status", label)
            for c in server_calls:
                # A dry run never writes memory; a closed tool still shows as
                # closed there (run_tool answers TOOL_OFF_RESULT, writes nothing).
                tool_res = (
                    {"saved": True, "dryRun": True}
                    if (dry_run and c.get("name") in ("remember", "forget")
                        and not tool_closed(str(c.get("name") or "")))
                    else run_tool(c)
                )
                response = {"name": c["name"], "response": tool_res}
                if c.get("id"):
                    response["id"] = c["id"]  # Gemini 3 pairs results by call id
                responses.append({"functionResponse": response})
            contents.append({"role": "user", "parts": responses})

        # 5. Server-side ToolGate & Multi-vehicle Disambiguation (TKT-8839)
        gated_actions, gate_override_reply, gate_decisions = filter_and_gate_actions(
            actions=actions,
            message=message,
            context=context,
            version_config=version_cfg,
            kill_switch_mode=kill_switch.get("mode", "normal"),
        )
        actions = gated_actions
        if gate_override_reply:
            reply_text = gate_override_reply
        gate_decisions = list(gate_decisions or []) + server_gates
        gate_log = [f"{d.get('tool')}:{d.get('decision')}" for d in gate_decisions if isinstance(d, dict)]

        promised = promised_navigation(reply_text, actions)
        if promised:
            actions.append(promised)
            gate_log.append("navigate:promised")
        actions = order_actions(actions)
        outcome = "answered"
        if not reply_text:
            if actions:
                outcome = "actions_only"
                reply_text = " ".join(describe_action(a) for a in actions)
            elif state.get("memoryChanged"):
                outcome = "memory_only"
                reply_text = "Mình đã ghi nhớ điều này để lần sau tư vấn sát hơn cho bạn."
            else:
                outcome = "no_answer"
                reply_text = "Mình chưa có câu trả lời phù hợp. Bạn nói rõ hơn được không?"

        unscripted_escalated = False
        if "[UNSCRIPTED_ESCALATE]" in (reply_text or ""):
            unscripted_escalated = True
            reply_text = reply_text.replace("[UNSCRIPTED_ESCALATE]", "").strip()

        # QA 163: the questions the owner may ask next leave the reply.
        reply_text, follow_ups = split_follow_ups(reply_text)
        if not user_settings.get("followUps", True) or context.get("drivingMode"):
            follow_ups = []
        if state.get("tooLong"):
            # QA 172: the model wrote "đã chuẩn bị" for a charge the server
            # dropped; say why instead (or after the cards that remain).
            reply_text = f"{reply_text} {TOO_LONG_REPLY}".strip() if actions else TOO_LONG_REPLY
            gate_log.append("start_timed_charging:dropped_too_long")

        # 6. Output Guardrail (QA 137 no '~' tilde + Driving Mode max 2 sentences)
        reply_text = sanitize_output_text(
            reply_text,
            enforce_qa137=bool(version_cfg.get("guardrails", {}).get("enforceQa137Format", True)),
            driving_mode=bool(context.get("drivingMode")),
        )

        if unscripted_escalated and not dry_run and not context.get("skipUnscriptedQueue"):
            # QA 164: the team reviews questions answered with general
            # knowledge (QA 172 GĐ5: real turns only, never the admin's
            # replays; a storage error never costs the owner the answer).
            try:
                self.config_store.record_general_question(
                    uid, message, reply_text, version_id=version_cfg["versionId"])
            except Exception:
                pass

        timings["total"] = int((time.perf_counter() - started) * 1000)
        log.update(outcome=outcome, actions=[a.get("name") for a in actions], gate=gate_log,
                   memoryChanged=bool(state.get("memoryChanged")))
        result = {"reply": reply_text[:4000], "actions": actions, "source": "gemini",
                  "memoryChanged": bool(state.get("memoryChanged")), "timingsMs": timings,
                  "followUps": follow_ups, "botVersion": BOT_SERVER_VERSION}
        if unscripted_escalated:
            result["unscriptedEscalation"] = True
        if state.get("card"):
            result["card"] = state["card"]
        if include_trace:
            decision_label = (
                "disambiguation_blocked"
                if gate_override_reply
                else ("unscripted_escalated_to_admin" if unscripted_escalated else "passed")
            )
            if unscripted_escalated:
                gate_decisions = list(gate_decisions) + [
                    {
                        "tool": "admin_escalation_queue",
                        "decision": "forwarded_to_admin",
                        "reason": "Câu hỏi ngoài hướng dẫn: trả lời chung; lượt thật vào hàng chờ của đội",
                    }
                ]
            result["trace"] = {
                "versionId": version_cfg["versionId"],
                "killSwitchMode": kill_switch.get("mode", "normal"),
                "guardrailDecision": decision_label,
                "totalTokensEstimated": prompt_trace.get("totalTokensEstimated", 0),
                "layerTraces": prompt_trace.get("layerTraces", []),
                "retrievedMemories": prompt_trace.get("retrievedMemories", []),
                "retrievedKnowledge": prompt_trace.get("retrievedKnowledge", []),
                "calledTools": called_tool_names,
                "gateDecisions": gate_decisions,
                "drivingMode": bool(context.get("drivingMode")),
                "languageMode": prompt_trace.get("languageMode", "vi"),
                "dryRun": dry_run,
            }
        return result
