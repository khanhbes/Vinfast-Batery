# VinFast Battery — Developer & AI Agent Master Guide

> **Dành cho AI Agent & Kỹ sư phát triển**: Đây là tài liệu kỹ thuật tập trung duy nhất mô tả toàn bộ kiến trúc, thành phần, luồng dữ liệu, schema và quy ước phát triển của hệ sinh thái **VinFast Battery**. Bất kỳ Agent nào khi tiếp nhận dự án đều có thể đọc tài liệu này để nắm toàn bộ codebase trong 1 lần đọc.

---

## 1. Tổng Quan Hệ Sinh Thái & Topology

**Pinova** (trước là "VinFast Battery"; đổi tên 20/10/2026, QA 133) là nền tảng quản lý pin xe máy điện VinFast (Feliz, Evo, Klara, Vento, Theon...) tích hợp AI và sạc thông minh IoT. Trợ lý là **Pinova Bot** (mã vẫn tên `BatteryBot*`). Logo/nguồn ảnh: `app/brand/`; package Android `com.bes.vinbatery` giữ nguyên.

```text
                                       ┌──────────────────────────────────────────────┐
                                       │              CLIENT LAYER                    │
                                       │  - Flutter Mobile App (Android/iOS)          │
                                       │  - React 18 / Vite Admin Dashboard (Web)    │
                                       └──────────────────────┬───────────────────────┘
                                                              │
                                            HTTPS / Quick Tunnel / Tailscale
                                                              ▼
                                       ┌──────────────────────────────────────────────┐
                                       │          UNIFIED FLASK API (server.py)       │
                                       │  - Port 5000 (Local) / Custom Domain (Cloud) │
                                       │  - Request ID (X-Request-Id), Error Envelope │
                                       │  - Firebase Auth Token & RBAC Middleware     │
                                       │  - Idempotent Onboarding Commit Engine       │
                                       │  - Vehicles, Trips, ChargeLogs, Telemetry    │
                                       └───────────┬──────────────────────┬───────────┘
                                                   │                      │
                                 gRPC / REST       │                      │ HTTP Internal
                                 (Service Account) │                      │ Port 8001
                                                   ▼                      ▼
                     ┌────────────────────────────────┐   ┌────────────────────────────────┐
                     │    FIREBASE / FIRESTORE        │   │    FASTAPI AI SERVICE          │
                     │  - Users, Vehicles, ChargeLogs │   │    (web/ai_server/main.py)     │
                     │  - OnboardingDrafts (secure)   │   │  - ModelStore & Registry       │
                     │  - TelemetryPoints             │   │  - Range / Charging Time / SoC │
                     │  - AuditLogs, ChargeFeedback   │   │  - Personal AI & Drift Monitor │
                     └────────────────────────────────┘   └────────────────────────────────┘

  Sạc thông minh: server.py + smart_charge_worker.py (Azure) ──► Shelly Cloud ──► Shelly Plug S Gen3
  (ngưỡng an toàn 12A / 2500W, readback, tự ngắt theo %/hẹn giờ). Gateway LAN cũ đã gỡ (QA 131).
  BatteryBot: web/assistant/ ──► Gemini qua relay APIM (docs/specs/BATTERYBOT_ASSISTANT.md).
```

---

## 2. Bản Đồ Thư Mục (Codebase Directory Map)

```text
Vinfast-Batery/
├── app/                              # Flutter Mobile Application (iOS/Android)
│   ├── lib/
│   │   ├── core/                     # Constants, AppTheme, Utilities, Global Providers
│   │   │   ├── constants/            # app_constants.dart (API Base URL, build info)
│   │   │   ├── providers/            # auth_provider, vehicle_provider, battery_provider...
│   │   │   └── widgets/              # InternetConnectionNotice, Status strips
│   │   ├── features/                 # (rà soát 13/10/2026, Task 115 — đã xóa code không dùng)
│   │   │   ├── auth/                 # AuthGate, Getting started, Login/Register, Survey (onboarding_chat_screen)
│   │   │   ├── overview/ · home/     # Tab Tổng quan (luxe hero, thẻ, biểu đồ 7 ngày)
│   │   │   ├── charge/               # Tab Sạc pin → ai/smart_charging_control_screen
│   │   │   ├── ai/                   # Sạc AI/hẹn giờ, Lịch sử sạc, BatteryBot (assistant_sheet)
│   │   │   │   ├── controllers/      # smart_charging_controller
│   │   │   │   ├── models/ services/ # chat models, tool gateway
│   │   │   │   └── widgets/          # luxe dial, history_luxe_widgets, xác nhận Start/Stop, action_confirmation_card
│   │   │   ├── achievements/         # Thành tựu + hạng (sổ cái local + users/{uid}/achievements/summary)
│   │   │   ├── maintenance/          # Lịch bảo dưỡng (trục ODO, lịch chuẩn VinFast)
│   │   │   ├── smart_charging/       # Kết nối/thiết lập Shelly (3-flow, mã admin)
│   │   │   ├── battery_monitor/ · trip_planner/ · notifications/
│   │   │   ├── more/                 # Tab Cài đặt (menu)
│   │   │   └── settings/             # SettingsScreen, Vehicle profile, Server config
│   │   └── navigation/               # app_navigation.dart (AppNavigation shell & routes)
│   └── test/                         # Flutter Unit & Widget tests
│
├── web/                              # Backend Services & Admin Portal
│   ├── server.py                     # Unified Flask API (Entrypoint chính: Port 5000)
│   ├── vehicle_catalog.py            # Quản lý danh mục xe EV & thông số kỹ thuật pin
│   ├── ai_server/                    # FastAPI AI Service (Entrypoint: Port 8001)
│   │   ├── main.py                   # Prediction endpoints & Model Lifecycle API
│   │   └── fine_tune.py              # Personal AI fine-tuning pipeline
│   ├── dashboard/                    # React 18 + Vite + TypeScript Admin Dashboard
│   │   ├── src/components/ai-center/ # Model lab, AI monitoring & evaluation
│   │   └── src/pages/                # Dashboard, Vehicles, Telemetry, Gateway management
│   ├── assistant/                    # BatteryBot v2 (Gemini qua relay, kiến thức, bộ nhớ, quota)
│   ├── shelly/                       # Shelly Cloud: phiên sạc, an toàn, học Wh/%
│   ├── models/                       # Model registry (manifest + artifact)
│   └── tests/                        # Toàn bộ backend test suites (Pytest)
│
├── deploy/azure/                     # Bicep + script rollout (bằng chứng ghi vào docs/qa_evidence)
├── tools/                            # Quality gate, kiểm tra image/container, dọn workspace
│
├── docs/
│   ├── specs/                        # Các đặc tả kỹ thuật chi tiết
│   │   ├── AI_LIFECYCLE.md           # Quy trình huấn luyện, drift, canary AI
│   │   ├── TELEMETRY_SCHEMA.md       # Schema chuẩn pin & sạc
│   │   ├── VEHICLE_CATALOG.md        # Danh mục xe và định mức pin
│   │   ├── START_LAPTOP_SERVER.md    # Hướng dẫn chạy server local với Tailscale/Tunnel
│   │   ├── IOS.md                    # Hướng dẫn build/test trên iOS
│   │   └── BATTERYBOT_ASSISTANT.md   # BatteryBot v2 hiện hành (đã gộp đặc tả chatbot cũ)
│   └── qa_evidence/                  # Chỉ bằng chứng rollout/gate deploy (QA cũ đã dọn 19/10/2026)
│
├── AGENTS.md                         # (File này) Cẩm nang kiến trúc dành cho Agent
├── PROJECT_STATUS.md                 # Single Source of Truth: Tiến độ, Release Gates & Changelog
├── SMART_CHARGE_SETUP_GUIDE.md       # Hướng dẫn đấu nối và cấu hình phần cứng Shelly
└── README.md                         # Trang thông tin tổng quan của dự án
```

---

## 3. Các Luồng Nghiệp Vụ & Quy Chuẩn Kỹ Thuật Cốt Lõi

### 3.1. Xác thực & Kết nối API
- **Client → Backend**: Gửi Bearer Firebase ID token qua header `Authorization`.
- **Request ID**: Mọi request backend tự gắn `X-Request-Id` (UUID) và trả về trong response header lẫn body.
- **Error Envelope**: Chuẩn hóa lỗi dạng JSON:
  ```json
  {
    "code": "BAD_REQUEST",
    "userMessage": "Thông báo thân thiện người dùng",
    "requestId": "uuid",
    "retryable": false,
    "error": "Chi tiết kỹ thuật tương thích cũ"
  }
  ```
- **Readiness Probe**: Endpoint `GET /api/ready` trả `200` khi Firebase sẵn sàng; trả `503` nếu thiếu cấu hình lõi.
- **Task 125:** `X-Request-Id` hợp lệ từ client được giữ nguyên; mỗi request `/api/*` ghi một dòng `[access]` JSON (route mẫu, status, ms) vào Log Analytics `law-vinfast-battery` (30 ngày, trần 0,5 GB/ngày); lỗi 500 dùng `_internal_error` (không trả `str(e)`); route blueprint trả `error` object vẫn có `code`/`userMessage` chuỗi.

### 3.2. Luồng Onboarding & Idempotency
- Khảo sát người dùng lưu draft cục bộ (`OnboardingDraft` trong Secure Storage) và Firestore (`users/{uid}/onboardingDrafts/current`).
- Commit qua `POST /api/mobile/onboarding/commit` với header `Idempotency-Key`.
- Server xác thực tuổi tối thiểu, ODO, thông số pin và lưu document ID xác định, ngăn chặn hoàn toàn việc tạo xe trùng lặp khi retry mạng yếu.

### 3.3. Battery Telemetry Schema v1 (`battery-telemetry/v1`)
Mọi điểm dữ liệu đo đạc tuân thủ cấu trúc:
```json
{
  "schemaVersion": "battery-telemetry/v1",
  "vehicleId": "VF-FELIZ-001",
  "chargerId": "shelly-plug-s-gen3-01",
  "chargingSessionId": "session-20260905-001",
  "recordedAt": "2026-09-21T10:30:00Z",
  "measurements": {
    "soc": { "value": 75.0, "unit": "%", "source": "bms", "confidence": 1.0, "measuredAt": "2026-09-21T10:30:00Z" },
    "power": { "value": 2200, "unit": "W", "source": "shelly_meter", "confidence": 0.98, "measuredAt": "2026-09-21T10:30:00Z" }
  }
}
```
- Các chỉ số: `soc`, `soh` (`%`), `voltage` (`V`), `power` (`W`), `energy` (`Wh`).
- Mọi đơn vị kW/kWh được backend tự động chuyển về W/Wh.

### 3.4. AI Lifecycle & Quản Trị Mô Hình
- **Huấn luyện & Canary**: Candidate chỉ được triển khai Canary 10% khi có tối thiểu 20 mẫu test, MAE cải thiện ≥2%, RMSE không xấu hơn 3%, bias không tăng.
- **Personal AI**: Chỉ kích hoạt khi xe có tối thiểu 30 mẫu telemetry đã xác thực trải qua ít nhất 14 ngày. Chưa đủ điều kiện luôn fallback về Base Model.

### 3.5. Smart Charging & An Toàn Phần Cứng (IoT)
- **Tải tối đa cho phép**: ≤ 12A / 2500W (tiêu chuẩn an toàn điện áp lưới sinh hoạt).
- **Safety Watchdog**: trước khi bật: 12 A / 2 500 W / 75 °C / 190–255 V; khi đang sạc ngắt sau 2 lần đọc liền ở ≥ 11,5 A, ≥ 2 450 W, ≥ 75 °C hoặc ngoài 190–255 V (`_apply_safety`). Mất tín hiệu **không** tự ngắt (ride-through, báo sau 5 phút); trần `toggle_after` của ổ vẫn giới hạn (sửa QA 167).
- **Auto Cutoff (Task 126, hiện thực thật)**: phiên `stop_mode=target` — máy chủ (`/live` + worker 30 s) tắt khi Wh đã nạp + P×20 s ≥ `wh_per_pct`×(mục tiêu − đầu) → `target_reached`; xe < 15 W liên tục 3 phút → `charger_idle`; `toggle_after` trên Shelly là **trần** `min(600 phút, dự đoán×1,5 + 20 phút)` để vẫn tự tắt khi máy chủ chết (`ceiling_timer`). Mô hình chung `web/shelly/charge_model.py` ↔ `ChargeEstimator.wallSeconds` (vector `web/tests/fixtures/charge_model_vectors.json`); `wh_per_pct` học từ % user đọc trên đồng hồ xe (`confirm_actual_soc`, hồ sơ `learned`). Ước tính vẫn `isDisplayOnly`; ON vẫn chỉ qua vuốt. Lịch sử rác (< 30 Wh, chưa xác nhận %) ẩn theo `history_quality` (không xóa). Lộ trình: `TripEnergyModel` ↔ `web/assistant/trip_model.py` (vector `trip_model_vectors.json`); BatteryBot `estimate_trip`/`estimate_charge`/`plan_trip`/`prepare_target_charging`.
- **Task 127 (16/10/2026) — học do user bấm, pin đầy, số đọc:** mọi phiên (cả hẹn giờ) tắt `battery_full` khi sau đỉnh ≥ 150 W công suất < 40 W liên tục 5 phút và là đuôi sạc thật (không phải rút xe 420 → 0 W) → SoC 100 %, nhãn tự động. Dữ liệu **xếp hàng** (`learned.pending`, `users/{uid}/tripSamples`, `users/{uid}/batteryReadings`); ước tính chuyến đi đổi khi user bấm Huấn luyện ở AI cá nhân, ước tính sạc còn tự huấn luyện (QA 148) (`/api/learning/<vid>/status|train|readings|trips`, `web/shelly/learning.py`), luôn giữ bản cũ nếu kém hơn; app báo một lần khi đủ (sạc ≥ 3 mẫu mới, chuyến ≥ 10). Lộ trình v2: %/km theo tốc độ TB (chữ U), tải, mưa — hệ số fit từ 77 chuyến thật của chủ xe (`web/tests/fixtures/owner_rides_sample.csv`), nguồn `model|odo|catalog`. % pin/ODO: nhập tay, BatteryBot (ghi số đọc `chat`) hoặc ảnh đồng hồ đọc trên máy (`DashboardReader`, ML Kit; iOS ≥ 15.5); hai số đọc không có sạc ở giữa = một chuyến `odo_segment`.

- **QA 129 (18/10/2026) — một nguồn số liệu:** km/% và quãng đường chỉ qua `estimateRange` (`range_estimator.dart`: mô hình chuyến đã học > catalog×SoH) với `learnedModelsProvider` (server `/api/learning/<vid>/status`; invalidate sau Huấn luyện); thời gian sạc ngoài tab Sạc dùng Wh/% + công suất đã học. Giám sát pin chỉ hiện dữ liệu thật (không nhiệt độ/cell/N/A, không ghi Firestore khi mở). Trạng thái phiên = kết quả, "thiếu số đo" là ý riêng. Máy chủ ghi Trung tâm thông báo cho mọi phiên kết thúc (`write_inbox_item`, id như app). Sổ cái Thành tựu theo xe, ngưỡng 30 Wh, đồng bộ toàn bộ mỗi 24 h. Số đọc pin cập nhật `batteryDataUpdatedAt`. Nhóm nghìn = khoảng trắng hẹp (`core/utils/number_text.dart`), thập phân dấu chấm. QA 137 (chủ app chọn): **tiền** viết `formatVnd` = "249.000đ" (chấm nghìn, đ liền, chỉ cho tiền); **không dùng dấu ~**: trong câu viết "khoảng", ô số có nhãn "ước tính" thì chỉ ghi số, danh sách cần phân biệt thì thêm chữ "ước tính"; Pinova Bot cũng theo quy tắc này. `vehicleProvider` là luồng trực tiếp (`ChargeLogRepository.watchVehicle`): % và ODO lưu ở đâu cũng hiện ngay mọi màn.
- **QA 131 (18/10/2026) — quét đồng hồ:** `scanDashboard()` (`features/ai/dashboard_scan_screen.dart`, gói `camera`) quét trực tiếp, `DashboardLayoutParser` đọc theo vị trí chữ (%, ODO/KM, loại tốc độ/°C, chữ số 7 đoạn, ghép "48 18", ODO cũ làm mốc), `DashboardScanVote` khóa khi 3/6 khung trùng; kết quả chỉ điền sẵn sheet, user vẫn bấm Lưu. Số trên LCD đọc bằng `SevenSegmentReader` (Dart thuần, isolate; ML Kit chỉ dự phòng vì không đọc được chữ số 7 đoạn), fixture ảnh thật `test/fixtures/dashboard`. Giao diện (Cài đặt → Giao diện, `appearanceProvider`, lưu `users/{uid}/smartChargePreferences/appearance`): Tổng quan luxe/lcd/compact/minimal, Sạc dial/bar/lcd/detail, bật sạc slide/hold/tap (`ChargeConfirmControl`; tap là lựa chọn của chủ app 19/10/2026, mặc định vẫn vuốt, vẫn sau ô xác nhận). Ảnh xe: một nguồn `VehicleImages`/`VehiclePhoto` (`core/widgets/vehicle_photo.dart`; Feliz = `assets/vehicles/feliz_mint.webp`), đã bỏ trình xem 360°. Không chạy `flutter test integration_test`/`flutter run` trên điện thoại của user.

### 3.5.1. Xác nhận bật/tắt sạc (Task 115)
- **Bật relay mặc định "vuốt để sạc"** (QA 131: user có thể đổi sang Giữ 1 giây hoặc Bấm 1 lần trong Cài đặt → Giao diện; mọi kiểu vẫn sau ô xác nhận/thẻ BatteryBot) (`core/widgets/luxe_slide_to_confirm.dart`): sheet Bắt đầu (sau ô xác nhận "pin là ước tính") và thẻ BatteryBot cho tool `start_timed_charging` (`ActionConfirmationCard.energizingTool`). Một lần chạm không bao giờ bật relay; TalkBack kích hoạt bằng chạm đúp.
- **Tắt sạc là nút bấm thường** (không thêm thao tác cản trở OFF). Giao diện chỉ là bước xác nhận; repository vẫn kiểm tra backend tươi trước mọi lệnh.

### 3.6. Cơ Chế Kết Nối Shelly 3-Flow & Cấp Mã Admin (v1.1.6+)
- **Flow 1 (mDNS/LAN Auto-discovery)**: Ứng dụng tự động quét mạng nội bộ tìm kiếm thiết bị Shelly Plug S Gen3 qua mDNS.
- **Flow 2 (Cloud / AP Fallback)**: Khi không tìm thấy qua quét cục bộ, chuyển sang kết nối qua Shelly Cloud API hoặc Access Point của thiết bị.
- **Flow 3 (Admin Connection Code)**: Khi cả Flow 1 & Flow 2 không thể kết nối, người dùng nhập mã kết nối 6 ký tự do Quản trị viên cung cấp.
  - Admin tạo thiết bị và sinh mã tại trang `/shelly` trên Web Dashboard (`POST /api/admin/shelly-devices`).
  - Server tạo mã 6 ký tự ngẫu nhiên (uppercase alphanumeric), lưu trữ trong Firestore `shellyConnectionCodes` (hạn dùng 24h, vô hiệu hóa ngay sau khi đổi).
  - Mobile App gửi mã qua `POST /api/shelly/redeem-code` để nhận cấu hình Shelly mã hóa và tự động liên kết xe an toàn.
- **Task 108 (11/10/2026) — luồng hiện hành `server_cloud`/`vault_cloud` qua Azure:** redeem nâng cả liên kết legacy; ON chỉ sau safety test không tải (timer 20s). Mọi lệnh Cloud qua `CloudDispatchGate` (1 in-flight, giãn 1,1s). Lỗi đọc tạm thời (`TRANSIENT_READ_CODES`) **không** được đánh dấu phiên `unknown`. Đọc trạng thái dùng cache ngắn (profile 60s, status idle 10s khi relay OFF, capabilities 30s); lệnh/ON/kiểm tra an toàn luôn đọc tươi. App: `ShellyConnectionCoordinator` là nguồn trạng thái chung (snapshot lưu, grace 3 phút); poll `/live` 60s khi rảnh, 5s khi sạc, chỉ khi foreground. Timeout lệnh điều khiển 45s, tool chat 120s. Gói Firebase Spark: luôn `limit()` khi đọc chẩn đoán. Chi tiết và việc còn mở: `PROJECT_STATUS.md` mục 108.
- **Task 123 (14/10/2026) — lệnh nhanh, đồng bộ một nguồn:** ON = 3 lượt Cloud (`prepare_on` GET an toàn → `set` → readback), context >6s đọc lại, trong slot vẫn `_assert_safety_context` ≤10s; không retry ON. OFF đọc lại ≤5 lần; Cloud chưa báo OFF thì phiên `stopping` + `offPendingReadback` (app **không** gửi OFF lần 2), reconcile/worker kết thúc `cancelled/manual`, quá 25s mới OFF dự phòng. API min 1 replica. GET dùng cache kiểm thu hồi token 5 phút. App: 1 controller/xe (args theo `vehicleId`), controller ↔ coordinator hai chiều, burst đọc 1/2/4/7s sau lệnh, `forgetLive` bỏ bản đọc cũ đang chạy, server mode không POST telemetry. Ước tính dùng `ChargeEstimator`/`estimateRangeKm`/`formatChargeDuration` dùng chung, luôn `isDisplayOnly`. Cập nhật sau (15/10): gate Shelly Cloud + lease/heartbeat worker ở Azure Table `shellyDispatch` (`SHELLY_DISPATCH_TABLE_ACCOUNT`, `SHELLY_CONTROL_STATE=table`; rollback `16-vehicle-media.ps1 -DisableDispatch`); BatteryBot gửi lệnh không đọc `/live` trước/sau, tin phản hồi máy chủ (từ chối 403/404/409 trước lệnh → báo rõ, lỗi khác `unknown`, không gửi lại ON); TẮT đã đọc lại OFF thì trả lời ngay, ghi kết thúc phiên chạy nền (reconcile hoàn tất nếu lỗi); ON đã xác minh gửi push dữ liệu cho mọi điện thoại cùng tài khoản (`SmartChargeRemoteEvents`). Audit lệnh có `timings_ms`. Phiên/vault/liên kết/membership/khóa thiết bị vẫn ở Firestore (giai đoạn 2 chưa làm).
- **Task 125 (15/10/2026) — rà soát & sửa an toàn:** reconcile (`/live`, worker) không đụng phiên `arming/starting` <60 s; lưu `active` bị xung đột → tắt ổ + 409 `sessionChangedElsewhere`; `get_session` đọc tươi phiên chưa kết thúc; lease cổng Cloud 20 s; `/live` một truy vấn phiên/poll + cache membership 60 s. Server mode: app không ghi ChargeLog/active session (server là nguồn ghi duy nhất); Dừng không bị chặn bởi một lần đọc lỗi; tab Sạc key theo `vehicleId`; đếm ngược dùng `SmartChargerStatus.readAt`/`timerRemainingAt`. Thông báo phiên sạc id `<uid>_sc_<session>_<state>`. Production không có `DEV_ADMIN_KEY`; decorator `developer` chỉ theo `_dev_admin_allowed()`. Mã kết nối: 24 h (≤168), 1 lần, 10 lần sai/10 phút/tài khoản. File `.env` không được commit.

### 3.6.1. Ngôn ngữ thiết kế LUXE (Tasks 117–121)
- **Dark-only.** `AppTheme.darkTheme` = `LuxeTheme.data()` (`core/theme/luxe_theme.dart`), dựng một lần. `lightTheme`/`amoledTheme` đã deprecated và cũng trả LUXE. `SettingsService.getThemeModeValue()` luôn là `dark`.
- **Màu:**
  - Nền `#050506`, chữ `#F2F2F0`, muted `#9A9EA5`, dim `#8C9097` (≥4,5:1 trên mọi lớp nền, kể cả phần sáng nhất của thẻ xe; QA 170 R-35).
  - Glass/hairline là trắng alpha; platinum là thang `platinumHi…platinumLow`.
  - Accent duy nhất cho trạng thái đã xác minh là **emerald** `#34D399`. Champagne `#E8C170` cho cảnh báo/cần chú ý (QA 152: không còn dùng cho ước tính), rose `#F59E9E` cho lỗi/nguy hiểm, steel `#9DB8E8` cho thông tin.
  - `CockpitColors` và `AppUiColors` chỉ còn là alias trỏ về LUXE (`AppColors` đã xóa 19/11/2026). Code mới dùng `LuxeColors`.
- **Kit:**
  - `core/widgets/luxe_kit.dart`: `LuxeScaffold`, `LuxeAppBar`, `LuxeCircleButton`, `showLuxeSheet`/`LuxeSheetHeader`, `LuxePageHeaderText`, `LuxeCountUp`, `LuxeStatTile`, `LuxeRing`, `LuxeSparkline`, `LuxeEmptyArt`, `LuxeShimmer`, `LuxeSegmented`, `LuxeNotice`.
  - `core/widgets/luxe_settings.dart`: nhóm/hàng/công tắc/medallion/confirm.
  - Auth dùng `features/auth/widgets/luxe_auth_widgets.dart`.
  - `LuxeOrb` (quả cầu nhuộm màu) khác `LuxeMedallion` (giếng kim loại).
- **Motion:**
  - Dùng `LuxeMotion.enter/exit`, `LuxeReveal` (520ms, stagger 70ms, tối đa 8 mục), chuyển trang `LuxePageTransitionsBuilder`.
  - Không có animation trang trí lặp vô hạn. Vòng lặp chỉ được gắn với trạng thái thật (đang sạc, đang quét, đang tải), phải tôn trọng `TickerMode` và `disableAnimations`, nếu không `pumpAndSettle` sẽ treo.
  - Ngoại lệ duy nhất (QA 136, chủ app chọn): màu Aurora của gói Ultra chảy chậm từ **một** đồng hồ `PlanMotionHost` (`core/theme/plan_style.dart`, ~25 fps, 12 s/vòng) đặt trên Navigator; chỉ chạy khi gói Ultra + `AppAppearance.ultraEffects` + không `disableAnimations`, dừng theo `TickerMode`. Widget chỉ đọc qua `PlanFlow`; test Ultra phải bật `disableAnimations`. QA 137: trang Premium có `PlanMotionHost` riêng (18 s/vòng) để phần Ultra luôn chuyển động chậm với mọi gói (vẫn đứng yên khi Giảm chuyển động).
  - 2D vẽ bằng `CustomPainter`; không thêm package animation (`flutter_animate`, `shimmer`, `google_fonts` đã gỡ).
  - Giảm chuyển động: không dùng `AnimatedSize(duration: Duration.zero)` (assert "mutated in its own performLayout"); hiển thị thẳng child (QA 138).
- **Bắt buộc:**
  - Vùng chạm ≥48dp; mọi màn mới phải có test 320dp ở chữ ×1/×2.
  - Không hiển thị dữ liệu giả; không in lỗi thô (`$e`) ra UI.
  - Giữ `ValueKey`/`GuideRegistry` và cổng an toàn sạc.
  - Task 125: `LuxeText.eyebrow` là platinum (emerald chỉ cho trạng thái đã xác minh); mascot/avatar/nút bot nổi/chấm trạng thái chỉ chuyển động khi có hoạt động thật; thẻ xác nhận BatteryBot: champagne chờ, rose không thực hiện, emerald đã xác minh.
- **QA 139 (27/10/2026, rà soát giao diện, chủ app duyệt):**
  - Màu nhấn gói Free là platinum (`PlanStyle.free.accent`); vòng chọn % lấy `PlanStyle.accentColors` (núm hiện tại than chì, núm mục tiêu màu nhấn). Emerald chỉ cho đã xác minh/đang sạc thật.
  - Ước tính (dung lượng pin, mục tiêu) không emerald. (QA 152 thay phần màu: bạch kim hoặc chữ mờ, không champagne.)
  - Toast: lỗi rose (chỉ viền và icon), cảnh báo champagne, không màu ngoài bảng.
  - `PremiumLocked`: lọc xám, sáng 80% (`lockedFilter`, chữ phụ khoảng 4.8:1) thay cho mờ 38%; `StackFit.passthrough` để ô bị khóa giãn như ô thường.
  - Thông báo ngắn chỉ qua `AppPopup` (`showMessage` cho câu do app viết, vẫn chặn ID/URL/email/IP), không `SnackBar`.
  - Sheet qua `showLuxeSheet` (nền phía sau `luxeSheetBarrier`). Sheet tự vẽ khung dùng `LuxeColors.sheet`, bo 28. Mục gập dùng `LuxeFold`.
  - Icon chỉ Material Rounded. Lịch sử luôn kWh 2 số lẻ, thời lượng viết đủ ("12 giờ 18 phút"). Không "≈", không "...", % liền số.
  - Tổng quan: thẻ "Dung lượng pin · ước tính" lấy `/api/learning/<vid>/health` cho Pro/Ultra, Free thấy khóa PRO; ô thứ ba của dải số liệu hiện dung lượng hoặc "SoH bạn nhập".
  - Cỡ chữ: chỉ dùng các bậc trong `LuxeText.scale` (11–26 cho chữ, 28–60 cho số lớn); dưới 10 chỉ cho nhãn trong painter. `AppUiColors` chỉ còn cho màu theo theme (màu nhấn, nền); màu cố định dùng `LuxeColors`.
  - Luật nguồn kiểm tra tự động trong `test/widget/qa139_ui_fixes_test.dart`: không icon outlined, không CockpitColors/AppColors ngoài theme, màu hex ≤ 300, cỡ chữ trên thang, không vòng lặp ngoài danh sách hoạt động thật, không `AnimatedSize` thời lượng 0.

- **QA 140 (29/10–01/11/2026, chủ app duyệt):**
  - 4 tab `AppTab`: Tổng quan · Sạc pin (`chargeSectionProvider`: Sạc AI | Theo giờ | Lịch sử) · Tiện ích (`features/utilities/`, mọi chức năng: Sức khỏe pin, Sạc đêm, Lộ trình, AI cá nhân, Bảo dưỡng, Thành tựu) · Cài đặt (chỉ cài đặt). Nhảy tab bằng `openChargeControl`/`openChargeHistory`, không đặt `currentTabProvider` bằng số.
  - Màu: chỉ trạng thái thật dùng emerald (đã xác minh, đang sạc, đã kết nối, hoàn thành, đã lưu); mọi màu nhấn khác là `context.planAccent` (painter nhận `accent`). Luật nguồn `test/widget/qa140_plan_colors_test.dart` (danh sách file được dùng emerald). Thông báo Android tô theo gói (`NotificationAccent`).
  - Sạc theo giờ: chọn giờ ngắt (`stopAt`, 5 phút – 10 giờ), máy chủ tính thời lượng ngay trước ON; đổi giờ khi đang sạc qua `PATCH .../sessions/<id>/stop-at` (đọc lại trong khe lệnh, phiên kết thúc giữa chừng thì tắt ổ). Muộn hơn phải xác nhận như bật sạc.
  - Đếm ngược sạc theo giờ ngắt tuyệt đối của ổ (`timerEndsAt` + `serverTime` từ `/live`), không theo "giây còn lại" của snapshot Cloud.
  - Ultra (chủ app chọn 01/11): bảng màu kiểu Viber hồng `#F27FE0` → tím `#A66CFF` → xanh tím `#6C74FF`, màu nhấn `#B98BFF`. **Không còn màu chảy khắp app**: `PlanMotionHost(running: false)` ở app, chỉ trang Premium (quảng cáo gói) có đồng hồ riêng chạy. Hiệu ứng khi thao tác/hoạt động thật (kéo núm, giữ nút sạc, bot trả lời, đang sạc) đọc `PlanMotion.effectsOf(context)`. Chạm/nhấn/rê/thanh cuộn theo màu gói (theme). Avatar Pinova Bot vẽ bằng code theo gói (`_PlanAccessoryPainter`: Pro viền thép + huy hiệu, Ultra hào quang + sao 4 cánh).
  - Sức khỏe pin mở cho mọi gói (ước tính); xu hướng, bài kiểm tra, biểu đồ thói quen và lịch gợi ý là Pro/Ultra (`battery_health`, cờ `full` từ máy chủ). Đánh giá thói quen (`shelly/habits.py`, `/api/learning/<vid>/assessment`) chỉ viết nhận xét từ số đã tính, không bịa.
  - Thông báo sạc: nút Dừng chạy được khi app đã tắt (`ChargeStopAction`, isolate nền); mọi nơi khởi tạo plugin thông báo dùng chung `NotificationService.onResponse`. Kênh sạc mức DEFAULT, không âm thanh (để hiện màn khóa).
  - Quét đồng hồ: mốc ODO luôn là số lớn hơn giữa số truyền vào và ODO mới nhất của xe; `readDashboard` thử bản xoay ±6°/±12° khi thiếu số.

- **QA 141 (01/11/2026, rà UI/UX trên máy):**
  - kWh luôn `formatKwh` (2 số lẻ), thời lượng đã qua luôn `historyDuration` (làm tròn phút) ở mọi danh sách; số phiên bản chỉ từ `installedVersion`.
  - Số đã học (km/1 %, quãng đường) hiện "—" tới khi `learnedModelsProvider` trả về, không hiện số catalog rồi đổi.
  - Ảnh bản đồ chỉ qua `GET /api/trip/tiles/<z>/<x>/<y>.png` (nhà mạng VN chặn `*.openstreetmap.org`); bản store đặt `MAP_TILE_URL` sang nhà cung cấp có giấy phép.
  - Lưới ô hai cột cao bằng nhau mỗi hàng (`IntrinsicHeight`); mỗi ô/tab là một nút TalkBack.
  - Bot hứa "mình sẽ mở …" mà không gọi `navigate` thì máy chủ gắn lệnh mở (`promised_navigation`).

- **QA 142 (01/11/2026):**
  - Quét đồng hồ theo dòng xe: `DashboardTemplate` (vùng %, ODO, °C, tốc độ bỏ qua); thêm dòng xe mới = thêm một mẫu + `forModel`. Khoảng: ODO 0–999 999, % 0–100, nhiệt độ pin 0–100 °C; cảnh báo 45 °C / 55 °C (`BatteryTempLine`), chỉ cảnh báo, không chặn bật sạc.
  - Quy tắc ứng xử Pinova Bot chỉ do máy chủ quản (`assistant/conduct.py`, `users/{uid}/assistantConduct/state`): app không gửi được số lần vi phạm; khóa, spam, mẹo, vi phạm xử lý trước quota và mô hình; chỉ nói "đã gửi email" khi email thật sự gửi; SOS luôn trước mọi khóa.

- **QA 143 (02/11/2026, kiểm thử bằng tài khoản mới, chủ app duyệt sửa hết):**
  - SOS: `_EMERGENCY_PATTERN` (`assistant/guardrails.py`) ↔ `EmergencyText` (`core/utils/emergency_text.dart`, chế độ cơ bản trên máy) bắt cả từ đơn có dấu ("cháy", "khói", "nổ", "giật điện"); không dấu chỉ bắt cụm (vì "chay" = "chạy", "khoi" = "khỏi"); câu hỏi phòng ngừa không có dấu hiệu đang xảy ra thì bỏ qua. Lần vi phạm 3 không kèm hành động (không tự mở Trợ giúp).
  - ODO một khoảng 0–999 999 km (`MAX_ODO_KM` server, `maxOdoKm` app). Sửa ODO nhỏ hơn số cũ chỉ ở Xe của tôi → Thông số chi tiết, có hỏi lại.
  - Khảo sát không ghi đè họ tên/SĐT đăng ký (`onboarding_identity` server, `AuthService.lastRegistration` app). `_ensureUserDoc` không ghi tên rỗng.
  - Quãng đường khi chưa nhập SoH = km/1 % danh mục (không nhân SoH); SoH chưa nhập hiện "—", không hiện 100. Bot nhận `rangeKm` đã học + trừ 5 %.
  - Chưa liên kết Shelly (`/live` 404 `notConfigured`) không phải lỗi máy chủ: không thông báo mất kết nối, không thử lại.
  - Đăng xuất: đặt lại tab/xe qua `ProviderScope.containerOf` trước khi `await signOut` (màn bị gỡ khi AuthGate dựng lại).
  - Danh mục xe theo số VinFast công bố (30 km/h, 65 kg, 1 pin): km/1 % = quãng đường / 100; `batteryChemistry` (LFP/Lead-acid/Li-ion). Firestore: `web/scripts/qa143_catalog_specs.py` (mặc định chạy thử, chỉ đổi giá trị còn đúng số cũ).
  - `LuxeGlass(selected)` và các mã hex emerald cũ dùng màu nhấn gói (test cấm hex `0x..34D399` ngoài `core/theme/`). Build Android profile/release thiếu `APP_API_BASE_URL` bị dừng (`-PallowMissingApiUrl=true` để bỏ qua).
  - SOS trong app: `AssistantTurn.emergency` (từ `emergencyBypass`) luôn giữ câu an toàn của máy chủ; thẻ dừng sạc chỉ khi có phiên, không thì ghi rõ "không có phiên sạc nào cần dừng". Câu SOS không hứa thẻ/phiếu "bên dưới".
  - `ShellyConnectionCoordinator.redeemCode` sai mã: phát lại trạng thái trước, chỉ trả snapshot lỗi cho bước nhập mã (không đổi trạng thái liên kết dùng chung).
  - Ngữ cảnh bot: `rangeKm` + `kmPerPercent` + `kmPerPercentSource` (catalog/learned) lấy từ `estimateRange`; bot không gọi số định mức là "đã học".
  - Form Đăng nhập/Đăng ký tự kiểm lại sau lần bấm đầu (`AutovalidateMode.onUserInteraction`). Màn có nút bot nổi chừa ≥ 128 dp cuối danh sách.

- **QA 145 (03/11/2026, chủ app chọn) — thanh toán Premium:**
  - Kênh theo bản build (`--dart-define=PAYMENT_CHANNEL`): `direct` (APK tự phát hành, mặc định) trả bằng **MoMo**; `store` (Google Play/App Store) không bao giờ hiện MoMo, chỉ nhận đơn miễn phí (mã 100 %) tới khi làm billing của store.
  - Máy chủ tính giá và cấp gói (`web/billing/payments.py`, `momo.py`); app chỉ hiện báo giá (`PaymentSheet`). Trả trước, không tự gia hạn: mua cùng gói cộng sau ngày hết hạn; Pro → Ultra quy phần Pro đã trả còn lại thành tiền trừ vào Ultra (dư thành ngày Ultra); đổi xuống chờ hết hạn (`downgradeLater`). Dùng thử/Admin cấp không có tín dụng.
  - Gói chỉ bật khi đơn `paid`: IPN MoMo (`POST /api/billing/momo/ipn`, kiểm chữ ký HMAC, sai số tiền → `review`), tra cứu khi app hỏi `/api/billing/orders/<id>` hoặc mở `/api/billing/me` (đối soát đơn chờ). Một đơn chỉ cấp một lần (marker create-once + `apply_purchase` bỏ qua `orderId` đã áp).
  - `paymentOrders/{id}` (+ bản sao `users/{uid}/paymentOrders`) chỉ Admin SDK; xóa tài khoản giữ bản ghi giao dịch gốc (kế toán). Mã khuyến mãi: 1 lần/tài khoản (`users/{uid}/billing/promoUses/codes/{CODE}`), `maxUses` tùy chọn, chỉ tiêu khi đơn được chốt.
  - Cấu hình: `PAYMENTS_ENABLED`, `PAYMENT_PUBLIC_BASE_URL`, `MOMO_PARTNER_CODE`, `MOMO_ACCESS_KEY`, `MOMO_SECRET_KEY` (secret), `MOMO_ENDPOINT` (mặc định sandbox). Thiếu → checkout 503, đơn miễn phí vẫn chạy. Trang công khai `/dieu-khoan-premium`, `/thanh-toan/ket-qua` (redirect MoMo). Admin: Gói & Khuyến mại → Giao dịch MoMo (hỏi lại, hoàn tiền = thu hồi gói của đơn).
  - Hiện tại (04/11/2026, chủ app chọn): **chưa thu tiền**, `PAYMENTS_ENABLED` tắt, chủ app chưa có merchant MoMo (chỉ có ví cá nhân, không có khóa API). Gói bật bằng mã giảm 100 %; nút mua dẫn tới ô nhập mã. Không ghi lời hứa trên giao diện cho tính năng chưa có (nhắc hết hạn 3 ngày chưa làm).

- **QA 146 (04/11/2026, chủ app chọn) — học dự đoán % sạc:**
  - `_robust_wh` là trung vị trọng số theo % đã nạp × độ mới; không kẹp min theo mẫu 100 %. Sai số hiện cho user qua `honest_mae`.
  - Tag theo dữ liệu sạc, không theo tuổi xe: `Đang học` tới khi đủ 5 lần sạc và tổng ≥ 100 %; đủ dữ liệu mà công tắc tự huấn luyện đang tắt thì `bấm Huấn luyện` hoặc `bật Tự huấn luyện`. Nút Huấn luyện vẫn chỉ Ultra; Wh/1% tự học ở mọi gói (QA 148).
  - Đồng hồ xe có lúc hụt rồi bù ở lần sau; bù lệch (`gauge_offset_pct`, `charge.shadow`) chỉ vào điểm ngắt qua lớp ở QA 147.
  - `battery_health` (Dung lượng pin còn lại) tách khỏi mô hình: đổi cách huấn luyện không được làm số này đổi (test khóa số; từ QA 166 là 98,6 % / 2367 Wh). Đừng đổi nhãn/`censored` của mẫu nếu chưa xét ảnh hưởng tới nó.
  - Dung lượng danh định chỉ dùng để hiển thị, tính sức khỏe pin và làm điểm xuất phát của xe chưa học; xe đã học giữ Wh/%. App đọc qua `VehicleModel.capacityWhFrom`.

- **QA 147 (04/11/2026, chủ app chọn) — dự đoán % sạc nhiều lớp (`shelly/charge_ai.py`):**
  - `base` (Wh/%) → `offset` (lệch lần trước, trả hết ở lần sau, không cộng dồn) → `ai` (ridge nhỏ). Lớp chỉ đổi khi huấn luyện (nút hoặc tự động, QA 148) với gói có quyền, và chỉ khi thắng trên lần sạc chưa thấy (`_beats`: MAE ≥ 5 %, RMSE, bias); AI cần ≥ 30 lần sạc, ≥ 14 ngày, ≥ 20 lần kiểm tra. Lần tới 100 % không chấm điểm.
  - Đã có AI thì chỉ finetune, kể cả Huấn luyện lại. Không thêm đặc trưng khi chưa có dữ liệu; `batteryTempC` hiện chỉ thu thập.
  - `soc_correction_pct` chỉ cho Sạc AI, mục tiêu < 99 %, ±15 %, ≤ nửa phần % cần sạc. Không đụng trần timer, ngắt khi đầy, an toàn. `learned.ledger` (200) cho AI; `samples` (12) và `battery_health` giữ nguyên.

- **QA 148 (06/11/2026, chủ app chọn) — sạc đến % cho mọi người dùng:**
  - Mục tiêu 100% không cắt theo năng lượng: chỉ kết thúc bằng tín hiệu đầy, sạc rảnh hoặc trần timer; % ước tính tối đa 99 tới khi có tín hiệu đầy.
  - Wh/1% tự học cho mọi gói, không có nút (`_auto_train_charge`, 2 mẫu lần đầu, 3 mẫu các lần sau; kém hơn thì giữ số cũ; công tắc `autoTrain`, tắt cho phép học thì dừng hết). Lớp bù lệch, AI nhỏ, nút Huấn luyện, báo cáo là Ultra. Đường này chạy cả trong worker: không gọi `learning_status`, không import `assistant`.
  - Lần tới ≥ 99% không chấm điểm và có trọng số 0,15 trong `_robust_wh`; số của hãng mờ dần theo số lần sạc của xe. Đừng đưa lần sạc đầy vào điểm số.
  - Pin đầu là đầu vào quan trọng nhất: số không phải vừa đọc trong 2 giờ, hoặc là số ước tính sau sạc, phải xác nhận trước khi dự đoán (`StartSocFreshness`). Ô nhập % sau sạc không điền sẵn và không bắt buộc; đọc quá 6 giờ thì hỏi xe đã chạy chưa, đã chạy thì không học.
  - Bù lệch dùng một lần (`carried_offset_pct` trên phiên). Finetune AI chỉ chấm trên lần sạc chưa thấy. Dung lượng lấy từ hồ sơ xe, không lấy số app gửi.

- **QA 149 (08/11/2026) — chuyển động như phim ngắn, khung quét Feliz:**
  - Màn Bắt đầu: 4 cảnh màu `SceneColors` (`core/theme/scene_palette.dart`, chỉ cho màn kể chuyện, không phải màu trạng thái); mỗi cảnh một lượt 2,6 s, tua về khi ra khỏi màn hình nên vuốt lại phát lại; không vòng lặp; Giảm chuyển động đứng yên.
  - Đổi gói: vòng sáng + tia sáng (chỉ khi nâng), huy chương xoay chậm dần, tên gói lau vào và lóe một lần, dấu tích tự vẽ, thoát bằng phóng qua; vẫn 5 s, chạm bỏ qua.
  - Chuyển trang `LuxePageTransitionsBuilder` 460/340 ms (tiến lại gần + trang dưới lùi). `LuxePressScale` cho nút Filled. Hiệu ứng mới dùng các bậc này, không thêm package.
  - Máy quét: viền là `DashboardTemplate.glass` (đường cong kính, `glassPath`); vệt sáng quét chỉ chạy khi đang quét. Bỏ phiếu 4/8 khung, hơn 2 phiếu, số dài phải tự có ≥ 2 phiếu mới nhận số ngắn; chữ số trong vùng cao 5–16% kính; ODO không vượt số cũ quá 3 000 km. Khóa sai tệ hơn chậm một khung.
  - Hướng dẫn màn hình (`CoachMarkOverlay`) đóng cùng route đã mở nó; màn nào hiện % pin (Tổng quan, Cài đặt, Pinova Bot) đọc ước tính khi đang sạc.
  - Nút Pinova Bot ra khỏi màn hình khi đang cuộn xuống (`setScrollingAway`), về mép khi cuộn dừng; viên "Đang sạc" ở dải riêng trên thanh tab, không nổi trên trang.
  - `AppPopup`: mỗi thông báo tự gỡ chính nó (hẹn giờ, nút X); `dismiss` gỡ mọi thông báo đã chèn, kể cả chưa kịp vẽ. Màn hiện "pin bây giờ" đọc `chargingEstimateProvider` trước (ước tính của phiên đang sạc) và ghi "Đang sạc · ước tính"; Pinova Bot không gợi ý sạc khi xe đang sạc.

- **QA 150 (11/11/2026, kiểm thử trước phát hành, báo cáo ở `PROJECT_STATUS.md` mục 150):**
  - `AppPopup`: câu tiếng Việt do app viết hiện đúng như đã viết ở `showSuccess/showInfo/showWarning` (`_authored`); văn bản không có chữ tiếng Việt, hoặc có URL, email, IP, chuỗi dài, tên kiểu máy vẫn bị thay. Không cần thêm từng câu vào `_approved` nữa; đừng nối ID thiết bị hay lỗi thô vào câu thông báo.
  - Pinova Bot: `promised_navigation` bỏ qua câu hỏi mời ("Bạn có muốn mình mở … không?"); chỉ lời hứa mới mở màn.
  - Màn chúc mừng đổi gói nêu đích danh quyền lợi có thật; `costAdvanced`, `offpeakSchedule`, `shareVehicle`, `monthlyReport` chưa có tính năng, không hiển thị ở đâu. Không viết "giá điện đêm/giờ điện rẻ" (app không tính theo giá điện).
  - Ổ Shelly là thiết bị mua riêng: chỗ nào mời thiết lập phải nói rõ điều này và rằng chưa có vẫn dùng được app; trạng thái cần thiết lập phải có nút mở thiết lập, không chỉ là dòng chữ.
  - Ô bị khóa (`PremiumLocked`): chạm vào thân ô mở sheet giải thích gói (đổi quyết định QA 136); tính năng vẫn không mở, viên gói vẫn mở trang Premium.
  - Hướng dẫn màn hình (`ScreenTour`) không tự mở cho tài khoản tạo quá 3 ngày, trừ khi người dùng bấm Xem lại hướng dẫn. Test đặt `ScreenTour.accountCreatedAt`/`now`.
  - Lịch sạc gợi ý (`habits.suggest_schedule`) theo khung giờ ±2 giờ chứa ≥ 3 lần và ≥ 40% số lần sạc; không đủ thì không gợi ý. Gara một xe mỗi mẫu: thêm trùng trả `alreadyExists`, app phải nói rõ là chưa thêm gì.
  - Hồ sơ dùng `profileInputProblem`/`passwordChangeProblem`; khảo sát về lại bước đang dở (`_resumeFromDraft`). Xe chưa có số pin thì Tổng quan hiện `LuxeFirstReadingPrompt` trước thẻ Shelly.
  - Lời khuyên sạc theo loại pin: dùng `isLeadAcidChemistry`/`batteryChemistryLabel` (app) và `habits.is_lead_acid` (máy chủ); ắc quy chì khuyên sạc đầy, không áp quy tắc 20–80% của pin lithium. Trang Premium: gói đang dùng gắn "ĐANG DÙNG"; chưa thu tiền thì nút chính là "Nhập mã để kích hoạt".
  - Trang công khai: `/dieu-khoan-su-dung` (`web/support/terms.py`, bản nháp chờ chủ app duyệt), `/chinh-sach-bao-mat`, `/dieu-khoan-premium`, `/xoa-tai-khoan`; đổi nội dung thì tăng `VERSION`. Số điện thoại lúc đăng ký không bắt buộc.
  - Nhắc bảo dưỡng: một thông báo mỗi lượt cho mỗi trạng thái (`MaintenanceReminderSummary`), ghi cả vào Trung tâm thông báo. Hướng dẫn màn hình cách nhau ít nhất 10 phút (`ScreenTour.spacing`). Loại dịch vụ bảo dưỡng không có màu riêng. Sạc đêm giữ giới hạn 80–90% cho mọi loại pin; xe ắc quy chì chỉ được nhắc dùng Sạc AI 100%.
  - Chọn giờ chỉ qua `showLuxeTimePicker` (không dùng `showTimePicker` của Material). Hoàn thành mốc bảo dưỡng có chu kỳ thì đề xuất mốc kế (`VinFastServiceCatalog.nextAfter`), người dùng xác nhận. Trung tâm thông báo hiển thị nội dung qua `inboxBody` (bỏ tiêu đề lặp).
  - Đánh dấu hoàn thành mốc bảo dưỡng có "Hoàn tác" (nhãn nút của `AppPopup` phải có trong `AppNoticeCopy.actionLabel`).
  - Tên gọi trong câu chữ: "ổ Shelly" (giới thiệu lần đầu: "ổ cắm thông minh Shelly"), "phiên sạc", "Sức khỏe pin", "danh mục xe"; không viết Smart Charge, SoH, catalog, UID, rơ-le, cell pin ra giao diện. Đăng ký gửi email xác minh nhưng không chặn; Hồ sơ có hàng gửi lại. Pinova Bot giữ đoạn chat gần nhất 30 phút trong bộ nhớ.
- **QA 151 (12/11/2026, chủ app chọn) — khoảnh khắc sạc:**
  - Rung và âm thanh chỉ qua `LuxeFeedback` (`core/services/luxe_feedback.dart`): không bao giờ chờ, không bao giờ ném lỗi, không được làm chậm lệnh sạc. Âm thanh theo công tắc Cài đặt → Giao diện → Âm thanh (lưu trên máy); iOS chưa có trình phát. Test đọc `LuxeFeedback.probe`.
  - `ChargeCeremony.started` chỉ gọi sau khi ổ đã đọc lại là BẬT; `ChargeCeremony.finished` chỉ cho phiên `completed` ≥ 30 Wh và phát trước sheet hỏi % thực tế. Mỗi cảnh một lượt, tự gỡ, Giảm chuyển động thì không vẽ.
  - Dòng điện trên thẻ đang sạc lấy nhịp từ `ActiveChargingCardV2.flowPeriod(powerW)` (dưới 15 W đứng yên). Màn tải dữ liệu lần đầu dùng `LuxeSkeleton`, không dùng vòng xoay giữa màn.
  - Pinova Bot: mặt chỉ vẽ qua `BotFace` (`core/widgets/bot_face.dart`), dùng chung cho bot toàn thân và avatar. Biểu cảm phải theo việc thật: `worried` cho cảnh báo, `sorry` khi bot không làm hoặc không trả lời được, `celebrating` khi có việc thật vừa xong (`AssistantContextCoordinator.react`), `sleepy`/`charging` do `restingMood` chọn. Đổi biểu cảm có một phản ứng một lượt, không thêm vòng lặp.
  - Trang mở từ một ô (tab Tiện ích) dùng `LuxeExpandRoute` với `LuxeExpandOrigin.take()`; ô gọi `LuxeExpandOrigin.mark(context)` trước `onTap`. Màn mở khóa thành tựu ở tab Sạc chờ `celebrationDelay` và không phát đè lên `ChargeCeremony`. Lưu bị từ chối và lỗi `userInitiated` rung hai nhịp qua `LuxeFeedback.error()`.
  - Màn dài có tiêu đề nằm trong phần cuộn dùng `LuxeScaffold(scrollTitle:)` (tên ngắn, khác chữ tiêu đề trang để test không tìm thấy hai lần). Thẻ phụ ở Tổng quan dùng `LuxeGlass(quiet: true)`; chỉ thẻ xe và thẻ mời hành động giữ viền đủ. Nút bot nổi chỉ đầy đủ ở đầu trang; giữa trang nó nép vào mép.
  - Tối ưu cho máy cấu hình thấp: chủ app quyết định tạm thời chưa làm.
- **QA 152 (12/11/2026) — màu:**
  - Pinova Bot (`battery_bot_mascot.dart`, `bot_face.dart`) chỉ dùng `LuxeColors` và màu gói, không viết mã hex (có test). Mắt lúc sạc theo màu gói, không emerald.
  - Màu của một mức pin lấy từ `LuxeColors.level(percent, normal)`: dưới 10% rose, tới 20% champagne, còn lại màu gói. Đừng tự chọn ngưỡng hay màu riêng cho từng màn.
  - Champagne chỉ cho cảnh báo và việc cần chú ý (chủ app đồng ý 12/11, thay quy tắc QA 139). Số ước tính dùng bạch kim hoặc chữ mờ, kèm chữ "ước tính". Chỗ champagne cũ nào là ước tính thì đổi theo khi chạm tới.
  - `LuxeGlass` có ba tầng: `quiet` (thẻ phụ), thường, `raised` (một thẻ chính của màn: thẻ xe, thẻ đang sạc lúc chuyển trạng thái). Mỗi màn tối đa một thẻ `raised`.
  - Biểu đồ: giá trị mới nhất (hôm nay, lần sạc gần nhất) sáng nhất, phần còn lại lùi một bậc.
  - Dòng phiên bản là 2.1.x từ 12/11/2026.
  - Ảnh xe ở Tổng quan không bay sang Xe của tôi (chủ app bỏ 13/11); chạm vẫn mở Xe của tôi. Đừng thêm lại `Hero` ở đó.
- **QA 153 (13/11/2026, chủ app chọn):**
  - Sạc theo giờ tối đa **7 giờ** (`TIMED_MAX_MINUTES` máy chủ, `TimedChargingSectionV2.maxLength` app, Pinova Bot); QA 154: Sạc AI cũng 7 giờ. Giờ ngắt mặc định lấy qua `TimedChargingSectionV2.defaultEnd` (không bao giờ vượt giới hạn).
  - Phiên theo giờ còn BẬT trong 20 giây sau giờ ngắt: vẫn gửi TẮT dự phòng ngay, ghi `completed/planned_timer`; quá 20 giây mới là `interrupted/deadline_cutoff`.
  - Sạc đêm: kế hoạch `started` mà phiên đã kết thúc thì thành `done` khi đọc (`_settle_night_plan`). Màn Sạc đêm hiện đúng % của xe, không kẹp và không tự đổi % hiện tại; pin cao hơn mục tiêu − 5% thì không có nút hẹn. Thẻ gợi ý buổi tối (`NightNudge`, 21:00–02:00) chỉ mở màn Sạc đêm, không tự hẹn; có công tắc tắt.
  - Sức khỏe pin: `estimate` giữ cách tính; `spread`, `baseline` và xu hướng dài là phần thêm. Biểu đồ xu hướng không nối từng lần sạc (đường liền là trung vị 5 lần); nhãn ghi sai số, không ghi "tin cậy cao" khi chỉ dựa vào số lần sạc. Thay đổi nằm trong sai số thì nói là chưa thấy thay đổi rõ.
  - Nền `LuxeBackdrop(mood:)` chỉ theo trạng thái thật (đang sạc `active`, pin ≤ 20%). `LuxeGlass(signature: true)` chỉ cho thẻ xe ở Tổng quan. Gói Free không còn quầng emerald ở nền. Thang chữ không còn bậc 11 và 15.
  - Lộ trình: tầm đi lấy từ `TripEnergyModel.reachKm` (cùng công thức với `plan`), vòng trên bản đồ lùi `roadDetour`.
  - File trong OneDrive có lúc bị khóa khi đang đồng bộ (`OSError 22` lúc ghi): thử lại sau vài trăm ms, file không bị hỏng.
- **QA 154 (13/11/2026, chủ app chọn):**
  - Mọi phiên sạc tối đa **7 giờ**, kể cả Sạc AI (`SESSION_MAX_MINUTES` máy chủ, `ChargeEstimator.maxMinutes` app). Dự đoán dài hơn bị từ chối; đừng nâng riêng một phía.
  - Bảo dưỡng: đến hạn theo km **hoặc** ngày hẹn. Chỗ nào hỏi `urgency`/`isOverdue`/`isDueSoon` để hiển thị hay nhắc phải truyền `now`; không truyền thì chỉ tính km. Ngưỡng `dueSoonKm` 200 (QA 155), `dueSoonDays` 7.
  - Hoàn thành một mốc chỉ qua `MaintenanceCompleteSheet` (ODO lúc làm bắt buộc, không vượt ODO xe quá 50 km; chi phí, ghi chú tùy chọn). Mốc kế là mốc sau của sổ tính từ `completedOdo` (QA 155). Sửa, xóa, hoàn tác phải đặt lại cờ đã nhắc.
  - Tổng kết năm (`MaintenanceYearSummary`) nói rõ bao nhiêu hạng mục có ghi chi phí; không có thì không hiện 0đ. Chu kỳ đã theo sổ Feliz S (QA 155).
- **QA 155 (13/11/2026) — bảo dưỡng theo sổ tay:**
  - Lịch định kỳ là `VinFastSchedule` (sổ Feliz S mục 6.1.2: 1 000 km / tháng 1, rồi mỗi 5 000 km / 6 tháng, 19 hạng mục mỗi lần, chỉ kiểm tra và bôi trơn). Đừng thêm chu kỳ riêng cho từng hạng mục hay mốc thay phụ tùng khi không có nguồn.
  - "Tạo lịch chuẩn" tạo **một** mốc `ServiceType.inspection` cho mỗi lần; danh sách việc lấy từ `VinFastSchedule.workAt`. `dueSoonKm` là 200.
  - Form thêm mốc: ô nhập trước, chọn loại thì tự điền (`_applyType`), không ghi đè chữ đã gõ.
- **QA 156 (13/11/2026) — quét đồng hồ:**
  - Khung camera và bài đo đều đọc qua `SevenSegmentReader.scanFrame` (kéo sáng, xoay thẳng, dò lại vị trí kính bằng `fitWindow`, rồi đọc theo vùng). Đổi bộ đọc thì chạy `test/unit/qa156_scan_bench_test.dart` (`SCAN_BENCH_N`, `SCAN_BENCH_SPREAD`, `SCAN_BENCH_VERBOSE=1`) và so số trước sau; ngưỡng test: sai ≤ 1%, đúng ≥ 95%.
  - Thà không có số còn hơn số sai: hình cỡ chữ số không giải mã được (`unreadGlyph`) cạnh một số, mảnh cao lệch, hay hai số tranh phiếu đều làm khung đó bỏ số. Đừng nới các chốt này để tăng tỉ lệ "đọc được".
  - Phép đo hiện chỉ dựa trên một ảnh thật của một xe; số liệu không phải độ chính xác ngoài đời.
- **QA 157 (13/11/2026, chủ app chọn) — đồng hồ lệch giữa hai lần sạc đầy:**
  - Trên xe chủ app, 2 lần sau sạc đầy lệch khoảng 0,5%, từ lần thứ 3 khoảng 5%. Nhắc sạc đầy sau 3 lần; từ lần thứ 3 `charge_ai.drift_margin` nạp dư 1–3% (mọi gói, không cho mục tiêu 100%). Khi không chắc thì dư, không thiếu.
  - Đánh giá mô hình phải tách hai nhóm (`drift_report`); một con số MAE gộp che mất mẫu này. Nhiệt độ pin dưới 10°C coi là đọc sai.
  - Đọc sổ sạc của chủ app: `tools/read_charge_ledger.ps1` (chỉ đọc, chủ app chạy, kết quả ở `charge-ledger.local.json`, không commit).
- **QA 158 (15/11/2026, chủ app chọn) — độ tin cậy của đồng hồ:**
  - Mức `high/medium/low` (`charge_ai.gauge_trust`) tính từ **mọi phiên sạc thật** và lượng điện kể từ lần sạc đầy gần nhất (tín hiệu đầy của bộ sạc ở mọi kiểu phiên, hoặc số đọc ≥ 99%). Biên sạc dư, trọng số học (`TRUST_WEIGHT`), chấm điểm và nhắc sạc đầy đều theo mức này; không bao giờ chặn sạc.
  - Chưa từng sạc đầy thì không cộng biên. Lần sạc đầy của xe đã học thì hiệu chuẩn ngay (`charge_model.recalibrate`): đo độ trôi chỉ khi bộ sạc báo đầy, Wh/1% đổi quá 3% thì đi nửa đường, ngưỡng theo độ trôi đo được khi đủ 5 lần.
  - Hồ sơ học có thêm `driftLog`, `trustCalibration`, `whHistory`, `crossLog`, `trend`; mọi chỗ dựng `LearnedProfile(...)` bằng tham số tên phải mang theo các trường này.
  - ODO lúc cắm sạc chỉ để thu (`crossLog`); chỉ dùng cho điểm ngắt khi `web/scripts/qa158_cross_check.py` cho thấy giảm sai số rõ.
- **QA 159 (15/11/2026, chủ app chọn) — quét: mất chữ số đầu:**
  - Số có nét sáng ở ô ngay bên trái chữ số đầu mà không đọc được thì bỏ (`lostDigitLit`). Đừng nới chốt này để tăng tỉ lệ "đọc được".
  - Kính được định vị bằng số tốc độ (`DashboardTemplate.speed`, `locateGlass`); kính nhỏ thì cắt lại từ khung camera (`scanFrame(recut:)`), % chỉ lấy từ lần đọc thứ hai. Thêm dòng xe mới phải đo `speed` trên ảnh thật.
  - % một chữ số không khóa khi trong cửa sổ có số hai chữ số chứa nó. Camera tự zoom tới 3× khi kính dưới 75% khung; hết mức thì nhắc đưa gần.
  - Bài đo `qa156_scan_bench_test.dart` chạy trên mọi ảnh trong `photos` (mỗi ảnh quét sai thật thêm một mục), cả dải cầm xa.
- **QA 160 (16/11/2026) — quét: giữ ODO và nhiệt độ:**
  - Dấu mất chữ số đầu (`lostGlyph`) chỉ chặn %; `unreadGlyph` vẫn chặn mọi số. Kính từ số tốc độ phải thắng kính từ khung ngắm theo điểm `fitWindowScored` (hòa thì giữ số tốc độ).
  - Zoom chỉ theo khung có ODO hoặc nhiệt độ; đã zoom mà 5 khung liền mất cả hai thì về 1× cho tới hết lần quét. Nhật ký quét mỗi khung có `temp`, `glass`, `zoom`.
- **QA 161 (16/11/2026, chủ app chọn) — mất kết nối:**
  - Trạng thái kết nối chỉ lấy từ `AppConnection.instance` (kiểm tra `/api/ready` không kèm mã đăng nhập; `ApiService` báo `sawServer`/`missedServer`). Đừng thêm bộ kiểm tra riêng ở từng màn.
  - Báo mất kết nối chỉ bằng thẻ nổi `OfflineDock` (không dải trên cùng, không thông báo trùng trong trang); trang giữ dữ liệu với `OfflineStamp`; trang chưa có dữ liệu dùng `ErrorState`/`LuxeOfflineEmpty`. Màn mới dùng `LuxeScaffold` có tiêu đề là có nhãn.
  - Thao tác cần máy chủ gọi `OnlineGate.allows('…')` trước; Tắt sạc không bao giờ qua chốt này. Test thay `AppConnection.instance` bằng probe giả và mạng giả (`qa161_offline_test.dart`).
- **QA 162 (16/11/2026, chủ app chọn):**
  - Splash báo xong ở `BootstrapSplash.motionEnd` (4,2 giây), hồ sơ đọc sẵn bằng `AuthenticatedPrefetch` trong lúc vẽ logo. Đừng thêm việc chờ vào splash; việc nặng chạy sau khi vào app.
  - Thẻ mất kết nối có mặt Pinova Bot (`_BotBadge`), Bot nói ở ngôi "mình"; mặt chỉ động khi đổi biểu cảm hoặc đang thử lại.
  - Dung lượng pin còn lại: Wh/% gộp có trọng số (% tăng ≥ 20, độ tin đồng hồ, độ mới; bài kiểm tra ×2 trong 90 ngày; bỏ lần lệch). Mọi nơi hiển thị đi qua `HealthVerdict.of`; không viết `test ?? estimate`, không kẹp số ở 100. So cách tính bằng `web/scripts/qa162_health_replay.py` trên sổ sạc thật trước khi đổi.
- **QA 163 (16/11/2026, chủ app chọn) — Mẹo nhỏ và Pinova Bot 3.2:**
  - Kho mẹo một nguồn: sửa `web/assistant/tips_vi.json` thì chép y hệt sang `app/assets/tips/tips_vi.json` (có test). Mẹo có con số phải có nguồn; mẹo theo loại pin dùng `appliesTo`.
  - Bong bóng mẹo: tối đa 1/ngày, không ở tab Sạc, cách bong bóng khác 2 giờ, theo công tắc trong Cài đặt Pinova Bot (`TipLibrary`, `TipPicker`). Chạm mở Mẹo nhỏ.
  - Cài đặt Bot do máy chủ giữ (`memory.set_settings`); "điều Bot nên biết" luôn trong `<untrusted_context>`. Câu hỏi gợi ý là dòng "GỢI Ý:" máy chủ tách ra (`split_follow_ups`).
  - Pinova Bot có phiên bản riêng: đổi Bot thì tăng `PinovaBotRelease.current` (app, thêm ghi chú vào `releases`) và `BOT_SERVER_VERSION` (máy chủ).
- **QA 164 (17/11/2026, chủ app chọn):**
  - Sức khỏe pin: số chính so với mốc những tháng đầu (`tracking`, mốc cố định trong `healthLog.reference`, không bao giờ đổi); sổ theo tháng `health_log` ghi ở `queue_sample`, mọi chỗ dựng `LearnedProfile(...)` bằng tham số tên phải mang `health_log`. Sai số số tuyệt đối gồm hiệu suất bộ sạc (`totalPct`). Hiển thị chỉ qua `HealthVerdict.of`.
  - Mẹo trong ngày chỉ qua `TipLibrary.today` (cố định trong ngày); đừng gọi `TipPicker.pick` trực tiếp cho "Mẹo hôm nay".
  - Pinova Bot stream: `engine.chat(on_event=)`, chữ qua `VisibleText` (không lộ "GỢI Ý:" hay nhãn); kết quả `done` mới là câu chính thức. Thêm thao tác relay mới thì sửa cả APIM bicep lẫn `web/gemini_relay`.
  - Chat mới gọi `startConversation(const [])`, mở chat cũ gọi với tin của nó; ảnh gửi một lần qua `AssistantSignals.attachImage`, không lưu ảnh ở đâu cả. Giọng nói chỉ qua `VoiceBridge` (Android, không xin quyền micro).
- **QA 165 (17/11/2026, chủ app chọn) — chữ tối giản, chi tiết ở "Chế độ develop":**
  - Mặc định chỉ hiện số, nhãn, một câu và thao tác; giải thích cách tính, nguồn số, sai số, tham số mô hình chỉ khi `DevViewScope.on(context)` (hoặc `ref.watch(devViewProvider).on`, `DevOnly`). Câu có hai mức dùng `DevViewScope.pick(context, ngắn, đầy đủ)`.
  - Không bao giờ ẩn sau develop: lỗi, thao tác, xác nhận, cảnh báo an toàn, quyền riêng tư, thanh toán. Bản ngắn của câu quyền riêng tư vẫn phải nói đúng (ví dụ ảnh có thể lên máy chủ).
  - Test kiểm phần đầy đủ phải bật `DevView.instance.debugSet(unlocked: true, on: true)` và tắt lại ở tearDown.
- **QA 166 (18/11/2026, chủ app chọn) — dung lượng pin đo thay vì đoán:**
  - Lần sạc nặng theo 1/σ² (`health_sigmas`, `HEALTH_DRIFT_POINTS` chỉ là giá trị khởi đầu), thay trọng số độ tin × độ mới và hệ số ×2 bài kiểm tra của QA 162. Đừng thêm hệ số trọng số tự đặt; số nào đoán phải nằm trong `systematic` và khoảng `totalLowPct`/`totalHighPct`, không lẫn vào sai số đo.
  - Đồng hồ xe trôi xuống giữa hai lần sạc đầy (14 điểm sau 5 lần trên xe chủ app, `driftLog`): lần dừng giữa chừng triệt tiêu độ trôi, lần tới đầy (`taper_full`) thì không, nên chỉ tính khi tin cao (khác: `reason: "drift"`). Xe tự ngắt ở 0% theo đồng hồ, không phải lúc pin cạn. Đừng coi lần tới đầy hay lúc xe ngắt là số đo không sai số.
  - Hệ số ổ cắm → pin: số đo DC (`chargerCalibration`), rồi giới hạn từ bộ sạc định mức (`chargerRatedW` trên xe hoặc `charging.maxDcPowerW` của danh mục, chia `learned.power_w`), rồi 0,90. Danh định theo nhãn thì `nominalCapacitySource: "label"`. Đổi một trong các số này phải chạy lại `qa162_health_replay.py` (phần "Máy chủ sẽ tính", dùng sổ tháng đang lưu) và `qa166_capacity_study.py` trên sổ thật.
  - Mẫu sạc mang `startSource`/`startAgeMin`/`endAfterMin`/`tailWh`/`plateauW`; nhập ≥ 99% sau `battery_full` vẫn là `taper_full`. Sổ theo tháng version 2 theo giai đoạn (`epochs`, `references`); mốc mỗi giai đoạn lập một lần; mốc QA 164 không tính lại được thì lập lại một lần (mốc cũ trong `replaced`).
  - Danh mục xe chỉ ghi số hãng công bố: số không công bố để 0 hoặc trống, app hiện "Chưa công bố" (`catalogSpecRows`). Đổi danh mục production bằng script mặc định chạy thử (`qa166_feliz_specs.py`), chỉ đổi số cũ.
  - Đừng viết `float(x or 100)` cho %: 0% là giá trị thật.

- **QA 167 (19/11/2026, chủ app chọn) — bất thường khi sạc, điểm phiên sạc:**
  - Một nguồn: `web/shelly/charge_anomaly.py` (Python thuần, chạy cả trong worker). So với mức bình thường của chính xe (`AiVehicleProfiles.chargeReference`, học từ phiên không có báo động); số `apower` của Cloud đứng yên hàng giờ nên công suất lấy từ bộ đếm điện (hoặc `by_minute`).
  - Báo động nhóm nguy hiểm (`CUT_KINDS`) ngắt ngay qua `_apply_safety`, lý do `anomaly_cutoff` (kênh khẩn). Cảnh báo chỉ gửi khi cờ `CHARGE_ANOMALY_WARNINGS` bật và xe đã có ≥ 10 phiên được đánh giá; trước đó ghi `shadow`. Không bao giờ khóa cảnh báo/báo động sau gói; điểm và quá trình là `charge_report` (Pro).
  - Đổi ngưỡng phải chạy `web/scripts/qa167_anomaly_replay.py` trên file xuất thật (0 báo động trên mọi phiên thật) và `web/tests/test_qa167_anomaly.py` (tiêm lỗi, ≥ 400 phiên bình thường không báo nhầm). Câu thông báo chỉ dựng từ số đo.
  - Nhiệt ổ và điện áp từ Cloud cũng đứng yên: chỉ đổi khi lệch khoảng 5 °C / 5 V (đo 26/11/2026 trên 14 phiên). Quy tắc nhiệt so theo bậc (`TEMP_STEP_C`, sàn σ = bậc/√6, ngắt ở z 6); đừng hạ sàn σ dưới bậc đo. Phiên giả trong test dùng `temp_step` để có bậc này.
  - Điểm: 4 phần (bình thường = tỉ lệ phút không bất thường, thói quen = `charge_habits`, hiệu suất = trong 2σ được 100, giám sát = độ phủ), trung bình đều, trần 40/70.
- **QA 168 (19/11/2026, chủ app chọn) — Giám sát sạc (Tiện ích):**
  - Cài đặt theo xe (`AiVehicleProfiles.chargeMonitor`, `GET`/`PUT /api/learning/<vid>/charge-monitor`): nhận cảnh báo, độ nhạy, loại, giờ yên lặng. Chỉ áp cho cảnh báo; báo động nhóm nguy hiểm và ngưỡng cứng không bao giờ chỉnh được.
  - Cảnh báo thật = cờ `CHARGE_ANOMALY_WARNINGS` **và** ≥ 10 phiên được đánh giá **và** công tắc của chủ xe. Loại tắt ghi `muted`, giờ yên lặng ghi `quiet`, không đẩy.
  - Độ nhạy chỉ dời ngưỡng cảnh báo (`SENSITIVITY`); đổi số phải chạy lại replay và bộ tiêm lỗi QA 167. Màn và điểm: trạng thái/sự kiện/cài đặt mọi gói, điểm Pro (`charge_report`).
- **QA 169 (19/11/2026, chủ app chọn) — Tổng quan:**
  - Mỗi số chỉ hiện một lần: thẻ xe (%, tuổi số đọc, km + dải ước tính, trạng thái ổ Shelly + "Sạc ngay"), thao tác nhanh (Lộ trình, Bảo dưỡng, Giám sát sạc) + Cập nhật % pin & ODO, Sức khỏe pin, 7 ngày qua. Đừng thêm lại dải số liệu hay thẻ quãng đường.
  - Thanh tự vẽ bằng `FractionallySizedBox` quanh `DecoratedBox` rỗng phải có `widthFactor` (không thì rộng 0); test nên kiểm kích thước.

- **QA 170 (25/11/2026, chủ app chọn) — sửa theo rà soát UI/UX (`docs/qa_evidence/qa170-ra-soat-ui-ux-2026-11-23.md`):**
  - Nhắc sạc đầy chỉ theo độ tin của đồng hồ (`gaugeTrust`, QA 158), không đếm lần sạc lưng chừng; `habits` không trừ điểm lần sạc đầy bắt đầu khi độ tin `medium/low` (`calibrationFulls`, `extraFullShare`). Mẹo nói theo cùng quy tắc.
  - Khảo sát hiện 7 bước (chỉ số 3, 4 bị bỏ qua để bản nháp cũ vẫn mở lại được): bỏ ngày sinh, quãng đường; bước 5 hỏi % pin hiện tại và ghi thành số đọc đầu tiên sau commit. Danh sách xe có ô tìm, VinFast lên đầu.
  - Tổng quan: thẻ "Việc tiếp theo", mỗi lúc một việc (% pin trước, ổ Shelly sau); hướng dẫn 4 bước chỉ mở khi người dùng bấm xem lại; chưa liên kết ổ thì thẻ xe không có "Sạc ngay". Khối cần ổ dùng `ShellyNeeded` (một dòng + "Tìm hiểu ổ Shelly").
  - Cài đặt: Pinova Bot, Giao diện, Thông báo đẩy (`PushNotificationsRow`) ở tab Cài đặt; không còn mục Ngôn ngữ. Lịch bảo dưỡng chuẩn chỉ cho dòng Feliz (`VinFastSchedule.appliesTo`); ODO lúc "đã làm" lớn hơn ODO xe thì ghi vào xe (hỏi lại khi lệch > 500 km).
  - Chuyển trang 300 ms `easeOutCubic`. Free: công tắc bật là rãnh bạch kim đặc + dấu tích; Pro: nút thép xanh, thẻ `raised` viền thép. Vùng chạm ≥ 48 dp gồm nút tròn của Lịch sử (`HistoryGlassButton`), chip Bảo dưỡng.
  - Chờ lâu: `LuxeWaitText` (đổi câu sau 2 s, báo máy chủ chậm sau 6 s). `request_timing.mark()` thêm `steps` vào dòng `[access]` (checkout, onboarding commit, billing/me) để tìm bước chậm.
  - Hồ sơ AI: thiếu `consentEnabled` nghĩa là cho phép học; xóa dữ liệu AI giữ cài đặt Giám sát sạc. Stream Gemini đọc UTF-8 (`response.encoding`).
  - Tên gọi một nguồn: "Ổ Shelly" (không "Sạc thông minh Shelly"), "Bảo dưỡng", "Theo giờ" (không "Hẹn giờ" cho kiểu sạc); nhãn kết quả phiên chỉ qua `historyStatus`; thời lượng ngắn `formatChargeDurationShort` ("45p", "4g10"). Thẻ đang sạc ghi "XE CHƯA NHẬN ĐIỆN" khi ổ đã đọc < 15 W (`powerMeasured`).
  - Chữ ≥ ×1,15: nút Pinova Bot nổi luôn nép mép. Số chưa có hiện "—" kèm nút nhập (ODO Bảo dưỡng, thanh pin không có đầu màu). Theo giờ: − / + dừng ở mốc hợp lệ (`endAfter` làm tròn lên), pin ≥ 99% hỏi lại trước khi bật. Tắt "Cho phép AI học" thì Sức khỏe pin và Giám sát sạc nói vì sao số đứng yên (`consentEnabled`, `learningAllowed`; thiếu cờ = bật).
  - Trung tâm thông báo: máy chủ ghi mọi mục loại "system", icon chọn theo nội dung (`_styleOf`: phiên sạc theo `payload.state`, id có `_anomaly_`). Trợ giúp: mục `optional` (ổ Shelly, camera) không đếm "nên xem". Màn Giám sát pin cũ đã gỡ; Bot `battery_monitor` mở Sức khỏe pin. Mọi kiểu Tổng quan dùng `HeroChargeStatusRow`, không hiện SOH tự nhập. Lịch sử lọc hai hàng (Kiểu sạc, Kết quả). Màn chờ native có logo Pinova (`ic_launcher_foreground`). Màn nào có nút ở đáy cần tránh thẻ mất mạng thì giữ `OfflineDock.stopButtons` (nút Dừng, máy quét).
  - Nhóm 1 (26/11): chữ theo cỡ của máy: số/nhãn chính không bọc `FittedBox(scaleDown)` (nó hủy cỡ chữ người dùng chọn); ở `textScaler.scale(14) >= 14 * 1.3` thì xếp dọc (đo ở cỡ chữ thân bài: Android 14 phóng chữ không tuyến tính, cỡ 100 gần như không đổi nên `scale(100)` không bao giờ tới 130) hoặc cho xuống dòng; nhãn vẽ trong painter nhận `textScale` (kẹp 1–1,6). Màn dựng bằng `ListView` một con (`async.when`) bọc `Semantics(container: true, explicitChildNodes: true)`, nếu không TalkBack đọc cả trang thành một nút. % pin trước khi sạc dùng chung `BatteryReadingSheet` (`EditCurrentBatterySheet` chỉ là lớp bọc: `onConfirmed`, `showOdo`, `showCutoff`). Hàng nhãn–giá trị: giá trị `Expanded` + `TextAlign.end` để số thẳng mép phải. `PremiumLocked(reserveTagSpace)`: viên gói nằm trên mép trên của hàng; chữ > ×1,15 thì xếp lên trên. Thẻ hướng dẫn giữ một chiều cao qua các bước. Hiệu ứng toàn màn không dùng `Opacity` phủ cả màn hay `MaskFilter.blur` trên hình lớn (độ mờ đưa vào màu). Billing: đơn và bản sao ghi trong một batch, các lần đọc độc lập chạy song song, `apply_purchase(summary=False)` khi không cần tóm tắt (test đếm lượt Firestore: `test_qa170_billing_round_trips.py`).
  - Nhóm 2 (26/11, chủ app chọn): ô Tiện ích chỉ hiện số máy đã có (`UtilitiesTileText`: quãng đường qua `estimateRange` khi `learnedModelsProvider` đã trả, AI cá nhân theo `chargeLearningTag`/số lần sạc đã học, mốc bảo dưỡng qua `utilitiesMaintenanceProvider` cùng truy vấn với màn Bảo dưỡng, mẹo qua `TipLibrary.today`); không gọi máy chủ riêng cho một ô. `LuxeTileGrid`: ô lẻ cuối kéo rộng cả hàng. Thẻ xe Tổng quan: ảnh 120 dp, khoảng 420 dp cả thẻ. Pinova Bot không có hướng dẫn 2 bước; thẻ giới thiệu đóng khi gửi tin đầu. Vòng chọn % Sạc AI: `min(340, rộng, max(240, 30% chiều cao màn))`, có chú thích hai núm. Sạc đêm "Hẹn lại như lần trước" chỉ điền lại mục tiêu + giờ dậy và hỏi % pin; hẹn vẫn qua `ChargeConfirmControl`. Thói quen sạc: nhận xét có `stat` (máy chủ); ô số bị cảnh báo lên đầu, chữ champagne + "Cần chú ý", ô khác `quiet`. Sức khỏe pin có "GIỮ PIN BỀN" (2 mẹo nhóm battery hợp loại pin, `TipLibrary.leadAcidOf`). Xe của tôi: vòng Sức khỏe pin là `HealthVerdict.of` (không dùng SoH tự nhập), nút có chữ. Hồ sơ: mã tài khoản chỉ ở chế độ develop, email qua `breakableEmail`. Ổ Shelly ghi xe gắn với ổ và `lastReadText`. Thẻ thông báo: tiêu đề + giờ một hàng, nội dung tối đa 2 dòng. Chi tiết phiên: nút chính chỉ khi chưa nhập % sau sạc. AI cá nhân: xóa dữ liệu là nút chữ "Xóa dữ liệu AI cá nhân". Bảo dưỡng: nút nổi chỉ khi đã có mốc, chip lọc xuống dòng, bộ lọc trống ẩn.
- **Đang sạc (29/11/2026, chủ app gửi ảnh lúc sạc):** trạng thái đang sạc toàn app (Tổng quan, viên "Đang sạc", nền, Pinova Bot) lấy từ `ActiveChargingSessionCoordinator`, đọc `users/{uid}/smartChargingSessions` theo `state` (máy chủ lưu mỗi phút, có `estimated_soc`) gộp với ChargeLogs; đừng chỉ đọc ChargeLogs (máy chủ không ghi `smartChargingSession` vào đó, id ngẫu nhiên nên `limit(100)` bỏ sót phiên mới). Thông báo đang sạc một mẫu `ChargeProgressContent.charging` ("Đang sạc · 11% → 100%", đầu thẻ "Pin ước tính" + đếm ngược, thanh %, "đầy khoảng HH:MM"/"đạt X% khoảng"/"tự ngắt lúc") cho cả tin máy chủ đẩy lẫn dịch vụ nền (ghi vào ô của dịch vụ, id 24072; Dừng sạc qua `ChargeStopAction`); biểu tượng dịch vụ qua meta-data `com.bes.vinbatery.NOTIFICATION_ICON` → `ic_stat_pinova`. Ô số trên thẻ đang sạc cùng cỡ (số 17 + đơn vị 12,5, không `FittedBox`), 2 ô/hàng khi số rộng nhất không vừa; khi có phiên, dòng ổ Shelly chỉ ghi `readLine` (không lặp W/V/A). Đợt 2 (chủ app chọn): đếm ngược theo phút ("5 giờ 33 phút", `formatChargeDuration`); nút Pinova Bot nép mép ở tab Sạc pin khi đang sạc; giờ đầy một mốc `ChargeEstimator.targetFinish` tính từ `updated_at` của phiên (màn hình và thông báo không lệch phút); tin máy chủ khi phiên kết thúc có tiêu đề theo kết quả và tóm tắt `charge_summary` ("11% → 100% · 2.14 kWh · 5 giờ 30 phút", chỉ khi ≥ 30 Wh; lý do an toàn giữ câu giải thích đủ); Android 16 Live Update qua plugin trong app `app/packages/pinova_live_update` (Java, khôi phục thông báo flutter_local_notifications đã đăng, đổi sang `ProgressStyle` + extra `android.requestPromotedOngoing` + `setShortCriticalText("11%")`, cập nhật tại chỗ khi thông báo còn dấu của plugin và còn nút; dưới API 36 hoặc lỗi thì giữ thông báo thường; quyền `POST_PROMOTED_NOTIFICATIONS`). Đợt 3 (chủ app chọn): phiên Theo giờ xe không nhận điện tự tắt sau 10 phút (Sạc AI 3 phút, `charge_model.idle_cutoff_seconds`); trạng thái "Ổ bật · xe chưa nhận điện"/"Đang bật ổ…" chỉ qua `chargePhaseProvider` (`idle_since`, `state` của phiên máy chủ); Theo giờ hỏi lại % pin cũ hơn 2 giờ như Sạc AI; thông báo dừng do người dùng bấm đi kênh im lặng.

### 3.7. BatteryBot (trợ lý AI)

- **Hiện hành (Task 124, 15/10/2026):** app `HybridAssistantEngine` → `POST /api/assistant/chat` (Flask, `web/assistant/`, Gemini `GEMINI_CHAT_MODEL` qua REST). **Gemini chặn Azure East Asia (Hồng Kông)** → API gọi qua relay APIM Consumption ở Japan East (`GEMINI_RELAY_URL`, secret `gemini-relay-token`, header `X-Relay-Token`; `deploy/azure/gemini-relay-apim.bicep`); khóa Gemini chỉ nằm trong named value của APIM. Subscription Student: chỉ 1 Container Apps environment, không tạo được App Service plan, vùng cho phép eastasia/japaneast/koreacentral/indonesiacentral/indiasouthcentral.
- Kiến thức: `assistant/knowledge.py` + Firestore `assistantKnowledge` (dashboard `/assistant`). Bộ nhớ: `users/{uid}/assistantMemory` + `assistant/settings.learningEnabled` (mặc định bật; màn "BatteryBot đang nhớ gì"); không lưu transcript. Lượt tin theo gói (Free 10, Pro 30, Ultra 100, `billing/features.py`; Azure Table). Gemini 3 bắt buộc gửi lại `thoughtSignature`.
- Hành động: `navigate` chạy ngay; sạc/dừng/nhắc lịch luôn qua `BatteryBotLocalEngine` + gateway đã xác minh (bật theo kiểu xác nhận đã chọn, mặc định vuốt); pin/ODO/xe/mục tiêu/giá điện và `set_app_setting` (chỉ thông báo đẩy) là thẻ một chạm + "hoàn tác". Mất mạng/hết lượt → chế độ cơ bản trên máy.
- Lịch sử chat, hành vi, gợi ý chủ động chỉ trên máy (`localOnly`; 1 bong bóng/30 phút, 5/ngày). Dự đoán sạc trên máy luôn `isDisplayOnly`, không phải quyền ON. Thiếu model phải báo unavailable, không giả lập AI.
- **Đã gỡ (QA 131, 19/10/2026):** chatbot Gemini/SSE cũ trong `web/ai_server` và proxy `/api/chat/*`, `/api/behavior/*` (app không còn gọi). Đặc tả: `docs/specs/BATTERYBOT_ASSISTANT.md`.
- **QA 172 (01/12/2026, chủ app chọn) — đánh giá Pinova Bot, GĐ1 (bản đánh giá, phát hiện, lộ trình GĐ2–GĐ6: `docs/specs/BATTERYBOT_ASSISTANT.md` mục 8; GĐ5 ở khối kế tiếp):**
  - Gói chỉ lấy từ máy chủ (`AssistantEngine.plan_tier`); app không gửi `tier`, prompt và ToolGate dùng cùng giá trị. Chỉ lượt thử của quản trị viên giữ `tier` của ngữ cảnh giả.
  - Prompt một nguồn: tầng 0–4 luôn dựng từ mã (`schemas.CORE_CHARTER_LAYER_TEXT` = `engine.PERSONA`, `PERSONA_PRESETS`, `default_prompt_layers`, `with_code_layers`); chỉ tầng 5 lấy từ bản đã xuất bản, `update_draft` từ chối chữ sửa ở tầng 0–4. Sửa quy tắc Bot là sửa mã. Giá, lượt tin, dùng thử, tính năng theo gói chỉ đọc từ `billing/features.py` (`knowledge.plan_summary`, `PLAN_FEATURE_LABELS`). Chỉ tiếng Việt. Tầng không được có dấu ngã (lint).
  - Chặn tin theo giá trị bí mật: `assistant/secret_text.py` ↔ `core/utils/secret_text.dart` (`SecretText`), vector chung `web/tests/fixtures/secret_text_vectors.json`; "Quên mật khẩu thì làm sao?" phải được trả lời. App chặn thêm email.
  - SOS: dấu hiệu đang xảy ra (`_EMERGENCY_NOW`) và cụm không nguy hiểm (`_EMERGENCY_HARMLESS`: khói bụi, khói xe, khói thuốc) ↔ `emergency_text.dart`, vector chung `emergency_text_vectors.json`; đổi một phía thì đổi cả hai và vector.
  - Chống nhầm xe: app gửi `model` và `plate` của từng xe; biển số không vào prompt (`prompt_context`); dòng xe so với mọi xe trong tài khoản; không lưu biển số thì không kiểm biển số; chỉ chặn khi có thao tác vật lý (`PHYSICAL_VEHICLE_TOOLS`).
  - Phiên sạc tối đa 420 phút một nguồn `shelly/charge_model.SESSION_MAX_MINUTES` (service tái xuất); Bot dài hơn thì bỏ thao tác và nói lý do (`TOO_LONG_REPLY`).
  - Hai thao tác một lượt: máy chủ xếp `order_actions` (thẻ dữ liệu → thẻ sạc/nhắc lịch → một màn, luôn cuối); app giữ thao tác sau theo `callId`, `confirm` trả `next`, sheet thêm một tin Bot. Màn không mở khi thẻ trước bị hủy.
  - Bộ nhớ lưu đủ `STORED_FIELDS` (hạn, độ tin, trạng thái); mục cùng nhóm cùng `fact_shape` (bỏ số) thì thay mục cũ; tên gọi người dùng chỉ từ `callMe`. Kiến thức bỏ mục khớp yếu (`MIN_SCORE`, `MIN_SHARE`); mục quản trị viên lưu cùng id vẫn thắng mục trong mã. Sức khỏe pin trả cho mọi gói (`full=false` cho Free).
  - Không viết dữ liệu thật của chủ app (email, UID, tên, mã ổ) vào mã, test hay seed; Playground luôn dùng tài khoản giả `playground-demo` (test quét nguồn `test_qa172_bot.py`).
- **QA 172 GĐ5 (01/12/2026, chủ app: "Làm GĐ5 luôn") — trang quản trị `/assistant` chỉ phần thật** (đặc tả mục 7):
  - `server.py` truyền Firestore cho `PinovaConfigStore(db)` (trước đó mỗi container giữ một file, kill switch chỉ đổi ở bản API nhận lệnh). Bản: `pinovaConfigStore/runtime_state`, mọi bản API đọc lại sau 60 giây; kill switch: tài liệu riêng `pinovaConfigStore/killSwitch`, 30 giây; câu hỏi Bot trả lời bằng thông tin chung: `assistantGeneralQuestions`, mỗi câu một tài liệu, đã che, chỉ lượt thật, xóa sau 90 ngày không hỏi lại. Firestore lỗi: Bot dùng giá trị đọc trước, thay đổi của quản trị viên trả 503 `configUnavailable`.
  - Một bản chỉ giữ tầng 5, giọng mặc định (không Lịch thiệp), nhiệt độ 0–1, ba công tắc rào chắn + quy tắc ứng xử, bật/tắt công cụ (Dừng sạc luôn bật; công cụ tắt thì Bot nói "đang tạm tắt"). Công tắc và chế độ chỉ đọc đóng cả công cụ máy chủ (`run_tool` trả `TOOL_OFF_RESULT`, không chạy), không chỉ thao tác trên app (ToolGate); công cụ mới phải có mục trong ma trận `schemas.default_tool_definitions` để công tắc có tác dụng. Xuất bản không có cổng điểm: thử bằng Playground (Gemini thật, `playground-demo`, dry run: không nhớ, không vào hàng chờ).
  - Bộ câu kiểm với Gemini thật chỉ chạy tay: `web/scripts/pinova_bot_eval.py` (không chạy trong CI). Đừng thêm lại số liệu, lượt eval, canary hay hồ sơ bộ nhớ giả vào trang quản trị; số liệu theo lượt là việc của GĐ2.
- **QA 172 GĐ4 (02/12/2026, chủ app chọn cả bốn năng lực) — Pinova Bot 3.5.0** (đặc tả mục 1, 4, 6, 8):
  - `get_charge_monitor`, `get_maintenance` (`assistant/care_tools.py`) đọc bằng uid của người đăng nhập; xe của tài khoản khác → `vehicleNotFound`. Cảnh báo, báo động mọi gói; điểm phiên chỉ khi có `charge_report` (máy chủ kiểm lại). Bảo dưỡng: đến hạn theo km **hoặc** ngày hẹn (có `now`), 0 km là chưa có ODO (không tính km còn lại), lịch chuẩn chỉ Feliz. Luật chung với app qua `web/tests/fixtures/maintenance_vectors.json`.
  - Màn của `navigate` là một danh sách: `web/tests/fixtures/assistant_screens.json` ↔ `engine.SCREENS`/`SCREEN_LABELS` ↔ `AppAssistantActionHost.opensTab`/`pageFor`. Thêm màn thì sửa cả ba.
  - Chế độ cơ bản trả lời từ `app/assets/assistant/knowledge_vi.json` (xuất từ `knowledge.BUILTIN` bằng `web/scripts/export_bot_knowledge.py`; sửa kiến thức thì chạy lại, test so hai bên) và mẹo trên máy, tìm như máy chủ (`OfflineKnowledge`, vector `assistant_knowledge_vectors.json`). Thân mục kiến thức viết cho người đọc: không tên trường, không lệnh cho mô hình (quy tắc để ở `CORE_CHARTER_LAYER_TEXT`).
  - Bong bóng theo sự kiện (`EventSuggestions`, `EventBubbles`, `assistantEventsProvider`): nguồn là Trung tâm thông báo (payload có `vehicleId`, phiên kết thúc có `energyWh`) và mốc bảo dưỡng của xe đang chọn. Không ở tab Sạc pin, không đè bong bóng khác, cách bong bóng bất kỳ 30 phút, giới hạn chung với `SuggestionService` (1/30 phút, 5/ngày), mỗi sự kiện nói một lần; không nói sạc xong khi xe đang sạc. Câu phải vừa 320 dp ở chữ ×2 (test đo bằng Roboto). Chạm mở màn qua `assistantActionHostProvider` (`navigate`).
- **QA 173 (01/12/2026, chủ app chọn) — Pinova Bot GĐ2, 3.5.0 (đo lường, 👍/👎, kết quả thẻ):**
  - Mỗi lượt chat một dòng `[assistant]` JSON (`assistant/turn_log.py`, `TurnLog` do route tạo, `engine.chat(turn_log=)` điền), kể cả lượt trước mô hình, bị từ chối hay lỗi. Chỉ số, cờ, mã ngắn: không chữ của người dùng hay Bot, không uid (`turn_log.line` lọc lại). Thêm trường thì thêm vào `FIELDS` và kiểu lọc của nó. Token đọc từ `usageMetadata` qua `gemini.collect_usage()` (contextvar, cùng luồng); đường stream lấy chunk cuối.
  - 👍/👎: `POST /api/assistant/feedback` (`assistant/feedback.py`), luôn đánh giá + số liệu kỹ thuật, không chữ; câu hỏi và câu trả lời chỉ khi 👎 và tích ô trong `BotDislikeSheet` (mặc định tắt, đóng sheet là gửi không kèm chữ), có bí mật hay email thì bỏ cả hai. `users/{uid}/assistantFeedback/{messageId}` chỉ Admin SDK, `expiresAt` 90 ngày (TTL policy bật khi deploy). Câu nói gửi gì và lưu 90 ngày luôn hiện, không sau chế độ develop.
  - Số liệu của câu trả lời (`BotTurnMeta`: nguồn, `turnId`, phiên bản, công cụ, thao tác, độ trễ) đi theo `LocalChatReply.meta`, `ChatApiService` giữ theo id tin trong lần chạy app. Route trả thêm `turnId`, `tools`, `promptVersion` (không thêm khóa vào kết quả của `engine.chat`, test so cả dict).
  - Kết quả thẻ vào lịch sử lượt sau dạng `{"role": "action", "tool", "status"}` (`confirmed`, `cancelled`, `failed`, `unknown`; `pending`/`expired` không ghi); máy chủ chỉ nhận tên công cụ thao tác trên app (`_CLIENT_NAMES`) và trạng thái đã biết, đọc thành ghi chú của app (`history_contents`), gộp lượt cùng vai.

### 3.8. Premium, Trợ giúp, sạc đêm, quét đồng hồ (QA 135, 25/10/2026)
- **Gói:** `web/billing/` (Free/Pro/Ultra, không trọn đời; `features.py` là bảng quyền một nguồn ↔ `app/lib/data/models/entitlement.dart`). Máy chủ quyết định: `service.require_feature(uid, ...)` (Shelly), quota Bot/AI ảnh theo gói, số xe, lịch sử 30 ngày Free. `users/{uid}/entitlements/*`, `promoCodes`, `supportTickets`, `nightPlans` chỉ Admin SDK (không có rule). `BILLING_ENFORCED=false` mở hết. Không bao giờ chặn Dừng sạc/an toàn; hết hạn không ngắt phiên đang chạy.
- **Trợ giúp:** `web/support/` (phiếu + email ACS qua `ACS_CONNECTION_STRING`/`SUPPORT_SENDER_EMAIL`/`SUPPORT_ADMIN_EMAIL`), app `features/support/` (tự kiểm tra có nút sửa).
- **Quét:** `SevenSegmentReader.readDashboard` = nhiều ngưỡng + `DashboardLayoutParser.combine`; khung camera chỉ đọc vùng khung ngắm (`GrayImage.crop`); fallback `POST /api/scan/dashboard` (Gemini, không lưu ảnh). Thử nghiệm bằng `test/unit/qa135_scan_synthetic_test.dart` (≥ 95 %).
- **Quét bằng YOLO (27/11/2026, chủ app):** mô hình YOLO26-s của chủ app (19 nhãn) chạy TFLite trên máy và ONNX trên máy chủ; luật số một nguồn `web/scan/detector.py` ↔ `YoloDashboardRules` (vector `dashboard_detector_vectors.json`, đổi luật thì sửa cả hai). Phiên bản do chủ app tải lên ở trang Admin "Mô hình quét đồng hồ" (`tools/publish_dashboard_model.ps1` xuất và chấm bài đo `web/scripts/dashboard_model_bench.py`), chỉ bản đạt bài đo (sai ≤ 1%, đúng ≥ 95%) kích hoạt được; app tải bản đang dùng (`DashboardModelSync`, SHA-256). Không có mô hình thì đọc 7 đoạn như cũ. File `.pt`/`dist/` không lên git; ảnh test phải ngoài tập train. API 0,5 GiB: ONNX không arena, rời bộ nhớ sau 15 phút. Máy quét (28/11): chốt nhanh chỉ cho số YOLO (3 khung ≥ 0,9, không số khác); đầu vào `gray|rgb` theo manifest, chỉ `rgb` khi thắng bài đo trên ảnh màu thật; khung sau đọc vùng sát kính một lượt; XNNPACK, không GPU (isolate); int8 hiện trượt bài đo; thống kê `scanModelStats` chỉ bộ đếm; khung huấn luyện chỉ trên máy, mặc định tắt; đọc xong phải bấm "Dùng số này".
- **Sạc:** đổi mục tiêu `PATCH .../sessions/<id>/target` (tăng = `extend_timer` relay ON + readback); sạc đêm `shelly/night.py` (worker bật, `strategy=night_target` có ngưỡng 60 °C/công suất/quá giờ, kênh `pinova_urgent`); % pin chai `charge_model.battery_health`.
- **Hướng dẫn:** `core/services/screen_tour.dart` (một lần mỗi tài khoản mỗi lần cài, sau tour Tổng quan; Android `allowBackup=false`). Nút lưu có chờ: `LuxeSubmitButton`.
- **QA 136 — giao diện theo gói:** `LuxeTheme.data(tier:)` (cache mỗi gói) + `PlanStyle` (ThemeExtension: màu nhấn, kính, nền) → Free giữ LUXE, Pro bạc–thép, Ultra Aurora tím–ngọc–emerald. Màu trạng thái (emerald đã xác minh, rose lỗi, champagne ước tính) không đổi theo gói. Tag gói `PlanTag`/`CurrentPlanTag` (`features/premium/plan_tag.dart`) ở Cài đặt, tiêu đề Tổng quan, Hồ sơ, Pinova Bot.
- **QA 136 — khóa đồng bộ:** điểm vào tính năng ngoài gói bọc `PremiumLocked` (mờ 38 %, không nhận chạm, chỉ nhãn gói mở Premium); chính màn tính năng bọc `PremiumRequired` (mở bằng bot/thông báo vẫn ra Premium). Lộ trình (`trip_estimate`) là **Pro**. Thêm tính năng trả phí mới phải làm cả hai lớp + bảng `features.py`.
- **QA 138 (26/10/2026) — rà soát trước phát hành** (`docs/qa_evidence/qa138-ra-soat-2026-10-26.md`):
  - Màn AI cá nhân mở cho mọi gói: xem dữ liệu, công tắc cho phép học và nút xóa dữ liệu là quyền của chủ xe; chỉ nút Huấn luyện là Ultra. Không khóa quyền riêng tư sau gói.
  - Xóa tài khoản trong app: Hồ sơ → Xóa tài khoản → `DELETE /api/account` (đăng nhập lại trong 10 phút, cụm `XOA TAI KHOAN`, từ chối khi đang sạc, dùng chung `_purge_account` với admin, xóa cả `nightPlans`/`supportTickets`). Trang công khai `/xoa-tai-khoan`; email liên hệ chỉ hiện khi đặt `ACCOUNT_DELETION_CONTACT`.
  - Bản store (Google Play, App Store): cập nhật chỉ qua store (`androidStoreUrl`/`iosStoreUrl` trong `/api/app/config`), không tải APK, không dịch vụ GPS nền, không quyền micro. Quyền mới phải có tính năng dùng thật.
  - Đổi mục tiêu khi đang sạc: `extend_timer` đọc lại relay ngay trong khe lệnh Cloud trước khi gửi; nếu phiên kết thúc giữa chừng thì tắt ổ có đọc lại (`_settle_failed_raise`). Ổ giả trong test phải tách "đọc" và "gửi" như Cloud thật (`tests/test_qa138_target_raise_race.py`).
  - Trang Premium và Pinova Bot chỉ ghi quyền lợi đã có (Ultra tối đa 10 xe; chi phí theo tháng là của mọi gói).
  - Sạc đêm: kênh khẩn `pinova_urgent` chỉ cho ngắt vì an toàn; lỗi khác (hết gói, có phiên khác, trễ) là thông báo thường. Lúc hẹn từ chối `planEndsBeforeStart` nếu gói hết trước giờ bật; tới giờ hết gói → `cancelled`, có phiên khác → `skipped`.
  - Nhắc huấn luyện AI chỉ khi `/api/learning/<vid>/status` trả `trainAllowed` (thiếu cờ = cho phép, để tương thích máy chủ cũ).
  - Firestore: `limit()` trên danh sách cần thứ tự phải có `order_by` (không có thì trả theo id tài liệu); phiếu hỗ trợ theo `updatedAt`, mã KM theo `createdAt`, kế hoạch đêm đọc theo trang.
  - Lộ trình: app chỉ gọi `GET /api/trip/places`, `POST /api/trip/routes` (`web/assistant/trip_routes.py`, Pro); máy chủ dùng `OsmRouter` (env `ROUTING_OSRM_URL`, `ROUTING_NOMINATIM_URL`), không gọi OSRM/Nominatim từ app.
  - `PremiumLocked(reserveTagSpace: true)` xếp nhãn gói lên trên khi chữ > ×1.3; hàng phải ≥ 48 dp ở mọi cỡ chữ (`test/widget/qa138_layout_sweep_test.dart` là test hồi quy).

---

## 4. Lệnh Kiểm Thử & Kiểm Soát Chất Lượng Chuẩn

Trước khi hoàn tất bất kỳ task nào, chạy các lệnh kiểm thử liên quan:

```bash
# 1. Backend Flask & AI Services (web/tests)
cd web
python -m pytest tests -v

# 2. Flutter Mobile App (app/)
cd ../app
flutter test

# 3. Admin Dashboard (web/dashboard)
cd ../web/dashboard
npm run lint
npm run build
```

### 4.1. Kiểm giao diện trên máy thật qua adb (QA 170, 23/11/2026)

- **APK thử:** `flutter build apk --profile --no-pub --target-platform android-arm64 --dart-define=APP_API_BASE_URL=<API production>`. `run.ps1` chỉ build release/debug và chép bản release vào `web/apk`.
- **Chạm theo nhãn, không theo tọa độ:** đọc nhãn từ `uiautomator dump` ngay trước mỗi lần chạm và kiểm Pinova đang ở trước. Back ở gốc tab Tổng quan thoát app (`PopScope`), lệnh chạm sau đó rơi vào app khác.
- **Tài khoản thật có ổ Shelly:** chỉ xem. Nút nguồn ở Theo giờ chỉ mở sheet xác nhận; lệnh chỉ gửi sau khi tích ô và xác nhận trong sheet (`StartChargeConfirmationSheet`), "Hủy" không gửi gì.
- **Máy quét đồng hồ** gửi một ảnh vùng ngắm lên máy chủ khi sau 2,5 giây chưa khóa được số: chỉ mở khi máy đang chĩa vào đồng hồ xe, hoặc khi đã tắt mạng để xem giao diện.
- **Thông báo nổi:** tắt tạm (`settings put global heads_up_notifications_enabled 0`, trả lại sau) trước khi chạm; thông báo nổi vừa lọt vào ảnh chụp vừa hứng lệnh chạm ở đầu màn hình. Nhãn trùng ("Sạc AI" vừa là đoạn chuyển mục vừa là chip lọc ở Lịch sử): chọn nút nằm trên cùng.
- **Gõ chữ qua adb** đi qua bộ gõ Telex ("ex" thành "ẽ"): gõ "exx", rồi đọc lại ô nhập trước khi gửi.
- **Phiên sạc thử không nối xe** (dưới 30 Wh) tự ẩn khỏi Lịch sử. Từ 2.2.8 thẻ báo mất mạng không che nút "Dừng sạc" nữa (R-41, thấy lại trên máy 29/11); lúc mất mạng lệnh Dừng không tới máy chủ, ổ chỉ tắt theo hẹn giờ của nó.
- **Back:** chỉ gửi khi thanh tab không hiện và có bằng chứng một trang hay sheet đang mở; "Pinova đang ở trước" là chưa đủ.
- **TalkBack qua adb:** `input tap` đi vòng qua TalkBack (vẫn là bấm thường). Đặt tiêu điểm bằng một lần chạm qua màn cảm ứng ảo (`uinput`), kích hoạt bằng Alt+Enter qua bàn phím ảo; tắt TalkBack rồi mới `uiautomator dump`.
- **Đổi tạm cài đặt máy** (`font_scale`; `transition_animation_scale` = 0 để bật Giảm chuyển động): đọc giá trị cũ, trả lại bằng `trap`, đọc lại để xác nhận.
- **Giới hạn máy:** `screenrecord` lỗi trên OnePlus 9 Pro (Android 14), Xiaomi 17 Ultra quay được 120 khung/giây; `pm clear` bị OxygenOS chặn (gỡ rồi cài lại); `settings put global` bị OnePlus từ chối (không tắt được thông báo nổi qua adb). Xiaomi 12S Ultra (Android 14): quay được 120 khung/giây; `uiautomator dump` mất 5–10 giây, nên lệnh chạm theo nhãn đến trễ chừng đó (tính vào khi canh giờ); máy tự khóa thì cửa sổ ở trước là `NotificationShade` và adb không mở khóa được: bật `svc power stayon true` trong lúc kiểm, xong trả `svc power stayon false`.
- **Tài khoản test không có hồ sơ AI:** lưu cài đặt Giám sát sạc tạo tài liệu `AiVehicleProfiles` thiếu `consentEnabled`, làm tắt quyền học (R-47); "Xóa dữ liệu AI cá nhân" đưa về mặc định. Kho giả trong `web/tests` không gộp tài liệu như Firestore, nên lỗi kiểu này phải thử bằng kho giả có `set(merge=True)`.
- **Bằng chứng:** ảnh ở `app/qa-evidence/` (không lên git), báo cáo ở `docs/qa_evidence/`. Các vấn đề giao diện còn mở: `docs/qa_evidence/qa171-ke-hoach-2026-11-29.md` (trạng thái 71 mục của QA 170 trên bản 2.2.26, phát hiện mới N-01 đến N-13, đề xuất phần nhìn V-01 đến V-16); báo cáo gốc: `docs/qa_evidence/qa170-ra-soat-ui-ux-2026-11-23.md`.

---

## 5. Quy Tắc Bắt Buộc Khi Làm Việc Cho AI Agent

1. **KHÔNG TỰ Ý TẠO FILE `.md` MỚI**:
   - Tuyệt đối không tạo các file như `PLAN.md`, `PLANx.md`, `QA_AUDIT_xxx.md`, `REPORT_xxx.md` rải rác trong repo.
2. **CẬP NHẬT `PROJECT_STATUS.md` SAU MỖI TASK**:
   - Mọi tiến độ, thay đổi code, kết quả kiểm thử và trạng thái blocker/task phải được ghi vào [PROJECT_STATUS.md](PROJECT_STATUS.md) mục **Task Completion Log**.
3. **GIỮ NGUYÊN KIẾN TRÚC TỐI THIỂU**:
   - Bất kỳ tài liệu giải thích chi tiết mới nào phải nằm trong `docs/specs/` hoặc gộp vào `AGENTS.md`.
