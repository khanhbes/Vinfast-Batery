# Pinova Bot — Đặc tả hiện hành (3.5.0)

> Pinova Bot (mã vẫn tên `BatteryBot*`) là trợ lý AI trong app Pinova. Bản này viết lại ngày 01/12/2026 (QA 172) từ đặc tả v2 (19/10/2026, QA 131) và thêm bản đánh giá toàn diện ở mục 8. Thiết kế Qwen/RAG cũ và chatbot Gemini/SSE trong `web/ai_server` đã gỡ từ QA 131; lịch sử nằm trong git và `PROJECT_STATUS.md` (Tasks 93–105, 124, QA 135–172).

## 1. Luồng chính

```text
App (assistant_sheet.dart)
  └─ HybridAssistantEngine
       ├─ có mạng + còn lượt → POST /api/assistant/chat (Flask, web/assistant/; stream SSE, QA 164)
       │      └─ Gemini (GEMINI_CHAT_MODEL) qua relay APIM Japan East (GEMINI_RELAY_URL, X-Relay-Token)
       └─ mất mạng / hết lượt / lỗi → BatteryBotLocalEngine (chế độ cơ bản trên máy)
```

- Gemini chặn Azure East Asia, nên API gọi qua relay APIM (`deploy/azure/gemini-relay-apim.bicep`); khóa Gemini chỉ nằm trong named value của APIM. Gemini 3 bắt buộc gửi lại `thoughtSignature` giữa các vòng.
- Lượt tin mỗi ngày theo gói (`web/billing/features.py`, `LIMITS["assistant_daily"]`): Free 10, Pro 30, Ultra 100 (Azure Table, `web/assistant/quota.py`). SOS không tốn lượt.
- Phiên bản Bot: `BOT_SERVER_VERSION` (máy chủ) và `PinovaBotRelease.current` (app, `app/lib/features/ai/bot_release.dart`) đổi cùng nhau, kèm ghi chú phát hành.
- **Chế độ cơ bản (GĐ4):** `AppKnowledgeRepository` trả lời từ chính hướng dẫn của Bot và Mẹo nhỏ trên máy, rồi mới tới các câu cố định. Hướng dẫn là asset `app/assets/assistant/knowledge_vi.json` xuất từ các mục có sẵn trong mã (`web/scripts/export_bot_knowledge.py`, `knowledge.export_builtin`; test giữ hai bên bằng nhau, mục quản trị viên lưu chỉ ở máy chủ); mẹo là `assets/tips/tips_vi.json` (QA 163). `OfflineKnowledge` tìm như máy chủ: cùng cách bỏ dấu, điểm, ngưỡng `MIN_SCORE`/`MIN_SHARE`, mẹo theo loại pin của xe đang chọn; vector chung `web/tests/fixtures/assistant_knowledge_vectors.json`. Thân mục kiến thức viết cho người đọc (không tên trường, không lệnh cho mô hình): quy tắc cho mô hình nằm ở tầng 0.

## 2. Một lượt trên máy chủ (`AssistantEngine.chat`)

1. Gói lấy từ máy chủ (`plan_tier`, `EntitlementService.tier`), không nhận từ app; chỉ lượt thử của quản trị viên (dry run, trace) giữ `tier` của ngữ cảnh giả. Prompt và ToolGate dùng cùng giá trị (QA 172).
2. SOS (`check_emergency_sos`): đi trước mọi khóa, kill switch và lượt tin.
3. Kill switch `disabled` → câu bảo trì; `safe_mode` khóa thao tác ghi, Dừng sạc vẫn chạy. Ở `safe_mode`, công cụ có `disabledInSafeMode` bị đóng ở cả hai phía: thao tác trên app qua ToolGate, công cụ máy chủ (`remember`) qua `run_tool`. Công tắc nằm ở Firestore `pinovaConfigStore/killSwitch`, mọi bản API đọc lại sau 30 giây (GĐ5).
4. Chặn tin có bí mật (`secret_text.contains_secret`): chỉ khi có giá trị bí mật thật (mật khẩu/OTP/mã kèm giá trị, bearer, khóa dài). "Quên mật khẩu thì làm sao?" được trả lời.
5. Chặn yêu cầu lộ prompt, vượt an toàn (`check_input_guardrail`).
6. Quy tắc ứng xử (`conduct_gate` ở route, trước lượt tin; `assistant/conduct.py`).
7. Gemini tối đa 3 vòng; tối đa 2 thao tác cho app mỗi lượt.
8. ToolGate (`filter_and_gate_actions`): tắt công cụ, `safe_mode`, gói (thiếu gói → `open_premium`), chống nhầm xe (chỉ khi có thao tác vật lý).
9. `promised_navigation` (Bot hứa mở màn mà không gọi `navigate`), `order_actions` (thẻ dữ liệu → thẻ sạc/nhắc lịch → mở màn, tối đa một thao tác mở màn và luôn cuối).
10. Tách dòng "GỢI Ý:" (`split_follow_ups`), câu lý do khi sạc quá 7 giờ (`TOO_LONG_REPLY`), lọc đầu ra (`sanitize_output_text`: không dấu ngã, chế độ lái xe 2 câu).
11. Ghi một dòng `[assistant]` cho lượt (mục 7, QA 173), kể cả lượt trả lời trước mô hình, bị từ chối hay lỗi.

- Lịch sử app gửi kèm (10 mục mới nhất, `history_contents`): lượt chữ không có bí mật và kết quả thẻ dạng `{"role": "action", "tool", "status"}` (QA 173: `confirmed`, `cancelled`, `failed`, `unknown`; `HybridAssistantEngine._noteCard`). Máy chủ chỉ nhận tên công cụ thao tác trên app và trạng thái đã biết, đọc thành ghi chú của app ở đầu lượt người dùng kế; các lượt cùng vai được gộp để người dùng và mô hình luân phiên.

## 3. Prompt

`PromptAssembler` (`web/assistant/prompt_assembler.py`) dựng 6 tầng. Tầng 0–4 luôn dựng từ mã (`schemas.default_prompt_layers`, `with_code_layers`); chỉ tầng 5 (ghi chú của quản trị viên) lấy từ bản đã xuất bản. `update_draft` từ chối chữ sửa ở tầng 0–4.

| Tầng | Nội dung | Nguồn |
| --- | --- | --- |
| 0 | Quy tắc Pinova Bot (20 quy tắc, một bộ duy nhất) | `schemas.CORE_CHARTER_LAYER_TEXT` (= `engine.PERSONA`) |
| 1 | Giọng điệu: Thân thiện, Ngắn gọn, Chuyên sâu kỹ thuật, Lịch thiệp (Pro/Ultra); câu lái xe khi đang lái | `schemas.PERSONA_PRESETS` |
| 2 | Hướng dẫn app liên quan (tối đa 4 mục khớp rõ câu hỏi) + mẹo khi được hỏi | `knowledge.py`, `tips.py` |
| 3 | Giờ Việt Nam, gói hiện tại (máy chủ), ngữ cảnh app trong `<untrusted_context>` (không có biển số) | `context` của app |
| 4 | Điều Bot ghi nhớ, trong `<untrusted_context>` | `memory.facts` |
| 5 | Ghi chú của quản trị viên | bản đã xuất bản |

- Thứ tự trong prompt: 0, 1, 5, cách trả lời, 2, 3, 4, "người dùng tự giới thiệu" (phần ít đổi lên đầu để Gemini cache được).
- Giá gói, lượt tin, dùng thử, tính năng theo gói đọc từ `web/billing/features.py` (`knowledge.plan_summary()`, `PLAN_FEATURE_LABELS`); mục kiến thức `premium-plans` không lặp lại trong prompt.
- Chỉ tiếng Việt: câu hỏi bằng tiếng Anh vẫn được trả lời bằng tiếng Việt.
- Kích thước (dựng thử 01/12/2026): khoảng 11 000–12 000 ký tự, trước đó khoảng 18 300 (ngữ cảnh lặp 2 lần, mục nhớ 3 lần, bảng giá 2–3 lần); khai báo 32 công cụ vẫn khoảng 11 500 ký tự mỗi vòng (34 từ GĐ4).

## 4. Công cụ

- **Máy chủ tự chạy (chỉ đọc, ước tính, ghi nhớ):** `get_charger_status`, `get_charging_history`, `get_charging_habits`, `get_charging_summary`, `search_app_help`, `remember`, `forget`, `estimate_trip` (Pro), `estimate_charge`, `get_subscription`, `get_battery_health` (mọi gói; Free nhận `full=false`), `get_night_plan`, `get_charge_monitor`, `get_maintenance` (GĐ4, mọi gói).
- **Giám sát sạc (`get_charge_monitor`, `assistant/care_tools.py`):** đọc qua `SmartChargeService.charge_monitor` với uid của người đăng nhập (xe của tài khoản khác → `vehicleNotFound`). Trả trạng thái (đang học: đã đánh giá bao nhiêu trên 10 phiên), cài đặt (độ nhạy, loại đã tắt, giờ yên lặng), tối đa 5 cảnh báo/báo động gần đây kèm giờ Việt Nam, đánh dấu lần đã ngắt và lần chỉ ghi trong thời gian học. Cảnh báo và báo động mọi gói (QA 167/168); điểm từng phiên chỉ khi gói có `charge_report` (máy chủ kiểm lại, `full=false` cho Free).
- **Bảo dưỡng (`get_maintenance`):** `maintenance_reader` kiểm xe thuộc tài khoản (`vehicle_for_owner`), đọc `MaintenanceTasks` như màn Bảo dưỡng (ownerUid, vehicleId, chưa xóa, theo `targetOdo`, tối đa 300; thiếu chỉ mục thì dùng đúng truy vấn của màn rồi sắp xếp) và `users/{uid}/reminders`. Đến hạn theo km **hoặc** ngày hẹn (QA 154, `urgency` có `now`), sắp đến hạn khi còn 200 km hoặc 7 ngày; ngày tính theo giờ Việt Nam như app (`toLocal`). Xe chưa có ODO (0 km hoặc `hasOdoData=false`) → `odoKm` trống, không tính km còn lại. Lịch chuẩn (1 000 km rồi mỗi 5 000 km / 6 tháng) chỉ cho dòng Feliz và chỉ đề xuất lần kế khi chưa có mốc định kỳ đang chờ. Vector chung `web/tests/fixtures/maintenance_vectors.json` ↔ `MaintenanceTaskModel.urgency`, `VinFastSchedule.proposed`, bong bóng khi xe chưa có ODO.
- **Thao tác trên app:** `navigate` chạy ngay (danh sách màn một nguồn: `web/tests/fixtures/assistant_screens.json` ↔ `engine.SCREENS`/`SCREEN_LABELS` ↔ `AppAssistantActionHost.opensTab`/`pageFor`; GĐ4 thêm Tiện ích, Giám sát sạc, AI cá nhân); `prepare_target_charging`, `plan_trip`, `update_charge_target`, `set_night_plan`, `open_premium`, `contact_support` mở màn đã điền sẵn; pin, ODO, xe, mục tiêu, giá điện, `set_app_setting` (chỉ thông báo đẩy), `start_trial`, `apply_promo_code` là thẻ một chạm có hoàn tác.
- **Bật/tắt sạc:** `start_timed_charging` (1–420 phút, `SESSION_MAX_MINUTES` một nguồn ở `shelly/charge_model.py`), `stop_charging` luôn qua `BatteryBotLocalEngine` + gateway đã xác minh. Bật theo kiểu xác nhận đã chọn (mặc định vuốt). Máy chủ từ chối (403/404/409) → báo rõ, không gửi lại ON.
- **Hai thao tác một lượt (QA 172):** app chạy thao tác đầu; thao tác sau chờ theo `callId` và hiện thành tin kế tiếp sau khi người dùng xác nhận hoặc hủy thẻ đầu (`HybridAssistantEngine._queued`, `confirm` trả `next`). Thao tác mở màn không chạy nếu thẻ trước bị hủy.

## 5. An toàn và chống nhầm

- **SOS:** `guardrails._EMERGENCY_PATTERN` ↔ `app/lib/core/utils/emergency_text.dart`. Câu hỏi phòng ngừa không có dấu hiệu đang xảy ra thì bỏ qua; "ngửi thấy", "nóng quá", "có mùi" là dấu hiệu đang xảy ra; "khói bụi", "khói xe", "khói thuốc" không phải. Phiếu SOS nhóm `charging`. Vector chung: `web/tests/fixtures/emergency_text_vectors.json`.
- **Bí mật:** `web/assistant/secret_text.py` ↔ `app/lib/core/utils/secret_text.dart` (`SecretText.contains`), vector chung `web/tests/fixtures/secret_text_vectors.json`. App chặn thêm email (`BatteryBotLocalEngine.isSensitive`). Lịch sử chat có bí mật không gửi lại cho mô hình.
- **Chống nhầm xe:** app gửi `name`, `model`, `plate` của từng xe; biển số chỉ để máy chủ so, không vào prompt. Dòng xe nhắc trong câu được so với tên và dòng xe của mọi xe trong tài khoản; chưa lưu biển số thì không kiểm biển số; chỉ chặn khi có thao tác vật lý (`PHYSICAL_VEHICLE_TOOLS`), câu hỏi thuần giữ câu trả lời của mô hình.
- **Gói:** ToolGate theo `allowedTiers` của bản cấu hình, khớp `billing/features.py` (sạc đến %, đổi mục tiêu, lộ trình là Pro; sạc đêm là Ultra).

## 6. Bộ nhớ và riêng tư

- `users/{uid}/assistantMemory/{id}`: lưu `text`, `category`, `createdAt`, `confidence`, `status`, `source`, `scope`, `sensitivity`, `expiresAt` (QA 172; trước đó chỉ 3 trường nên không mục nào hết hạn). Hạn: thói quen, sở thích, xe 180 ngày; hồ sơ không hạn; còn lại 30 ngày. Mục hết hạn bị xóa khi ghi mục mới.
- Cùng nhóm và cùng nội dung khi bỏ số ("đi làm 12 km" rồi "15 km", `fact_shape`) thì mục mới thay mục cũ. Đọc 120 mục mới nhất (`order_by("createdAt")`), tối đa 60 mục, prompt dùng 12 mục mới nhất có độ tin ≥ 0.85.
- Không lưu mật khẩu, mã, giấy tờ, sức khỏe, email (`memory._SECRET`); không lưu transcript. Màn "Pinova Bot đang nhớ gì" cho xem/xóa; tắt học bằng `learningEnabled`.
- Cài đặt Bot (`users/{uid}/assistant/settings`): giọng, độ dài, tên gọi (`callMe`, nguồn duy nhất của cách gọi người dùng), "điều Bot nên biết" (luôn trong `<untrusted_context>`), câu hỏi gợi ý, mẹo.
- Lịch sử chat, hành vi, gợi ý chủ động chỉ trên máy. Ảnh gửi một lần, không lưu.
- **Bong bóng theo sự kiện (GĐ4, `event_suggestions.dart`, `event_bubble_source.dart`):** nguồn là thứ điện thoại đã đọc: Trung tâm thông báo do máy chủ ghi (phiên sạc kết thúc `<uid>_sc_<session>_<state>`, cảnh báo Giám sát sạc `<uid>_sc_<session>_anomaly_<kind>`; payload có `vehicleId`, phiên kết thúc có thêm `energyWh`) và các mốc của xe đang chọn (`utilitiesMaintenanceProvider`, cùng truy vấn với màn Bảo dưỡng). Thứ tự: báo động, cảnh báo, sạc xong, mốc quá hạn, mốc sắp đến hạn. Chỉ tin chưa đọc trong 12 giờ, của xe đang chọn; bỏ phiên dưới 30 Wh, phiên người dùng dừng, và tin sạc xong khi xe đang sạc (QA 149). Nói khi: app ở trước, không ở tab Sạc pin, không đè bong bóng khác, cách bong bóng bất kỳ 30 phút, trong giới hạn chủ động dùng chung với thẻ gợi ý của chat (`SuggestionService`: 1 bong bóng/30 phút, 5/ngày). Xét lại khi có tin mới, mốc đổi, đổi tab hoặc app trở lại từ nền. Mỗi sự kiện nói một lần (nhớ trên máy theo tài khoản, 200 mục gần nhất). Chạm mở màn như `navigate` (Giám sát sạc, chi tiết phiên sạc, Bảo dưỡng); vùng chạm của chữ ≥ 48 dp. Câu ngắn để vừa màn 320 dp ở cỡ chữ ×2: không lặp số đo (số ở màn Giám sát sạc và Trung tâm thông báo), tên mốc dài hơn 40 ký tự thì không nhắc lại. Chưa có công tắc tắt riêng (bong bóng mẹo có công tắc).
- 👍/👎 (QA 173, GĐ2, chủ app chọn): `POST /api/assistant/feedback` (`web/assistant/feedback.py`), cần đăng nhập. Luôn gửi đánh giá, id tin, `turnId`, phiên bản Bot (máy chủ và app), bản prompt, nguồn câu trả lời, công cụ, thao tác, độ trễ; không chữ. Câu hỏi và câu trả lời chỉ đi kèm khi bấm 👎 và tích ô trong `BotDislikeSheet` (mặc định tắt, đóng sheet là gửi không kèm chữ); có bí mật hay email thì bỏ cả hai (app và máy chủ, `textDropped`). Lưu `users/{uid}/assistantFeedback/{messageId}` bằng Admin SDK (không có rule cho app; xóa tài khoản xóa theo), một tài liệu mỗi tin (đánh giá mới thay cũ), `expiresAt` 90 ngày: mục hết hạn của người đó bị xóa ở lần gửi kế, phần còn lại do TTL policy của Firestore. Thân tối đa 24 KB, câu hỏi 1 000 ký tự, câu trả lời 4 000; 30 lần mỗi 10 phút và 200 lần mỗi ngày cho một tài khoản ở mỗi bản API.

## 7. Quản trị và kiểm thử

Trang quản trị `/assistant` của dashboard (`web/dashboard/src/pages/AssistantKnowledge.tsx`) chỉ có phần thật (GĐ5, 01/12/2026). Số liệu giả, eval chấm mô hình giả, canary, hồ sơ bộ nhớ mẫu và các API của chúng đã gỡ.

- **Vận hành:** trạng thái thật của máy chủ (Gemini đã cấu hình chưa, mô hình, phiên bản Bot, bản prompt đang dùng, lượt tin theo gói đọc từ `billing/features.py`), kill switch (lý do ≥ 5 ký tự, câu bảo trì tùy chọn), hàng chờ câu hỏi Bot trả lời bằng thông tin chung (QA 164).
- **Kiến thức:** kho `assistantKnowledge`. Mục có sẵn trong mã và mục quản trị viên lưu; mục lưu cùng id thắng mục trong mã, xóa bản lưu thì mục trong mã được dùng lại. "Thêm vào kiến thức" từ một câu hỏi mở trình sửa, lưu xong thì câu hỏi thành `added_to_kb`.
- **Cấu hình:** bản nháp → xuất bản → quay lại bản trước. Một bản chỉ giữ tầng 5, giọng mặc định (Thân thiện, Ngắn gọn, Chuyên sâu; Lịch thiệp chỉ là lựa chọn của người dùng gói Pro trở lên), nhiệt độ 0–1, ba công tắc rào chắn (`GUARDRAIL_SWITCHES`) + quy tắc ứng xử, bật/tắt từng công cụ (Dừng sạc luôn bật). Công cụ tắt bị đóng ở cả hai phía: thao tác trên app thì ToolGate thay câu trả lời bằng "đang tạm tắt"; công cụ máy chủ tự chạy (đọc lịch sử, Giám sát sạc, Bảo dưỡng, ghi nhớ…) thì không chạy, Gemini nhận `TOOL_OFF_RESULT` để nói với người dùng là đang tạm tắt (sửa 02/12/2026: trước đó công tắc chỉ tới thao tác trên app). Dấu vết lượt ghi `blocked_disabled`/`blocked_safe_mode`. Tầng 0–4, gói của công cụ, câu chữ rào chắn luôn dựng từ mã (`with_code_layers`, `with_code_tools`, `with_code_guardrails`). Xuất bản không có cổng điểm tự động (chỉ linter tầng 5): thử ở Playground trước. Tên bản: "v3.4.1-draft" xuất bản thành "v3.4.1", nháp kế "v3.4.2-draft"; giữ tối đa 12 bản.
- **Thử với Gemini (Playground):** Gemini thật, tài khoản giả `playground-demo` do máy chủ ép, dry run (không ghi nhớ, không vào hàng chờ, không đọc tài khoản thật); so hai bản; kịch bản Ultra một xe, Free một xe, hai xe chưa chọn; lần vi phạm 1–3 chỉ để xem câu của quy tắc ứng xử (không ghi; quy tắc thật là `conduct_gate` ở route). Máy chủ chưa cấu hình Gemini → 503 `geminiNotConfigured`. Mỗi lượt tốn lượt gọi Gemini thật.

**Lưu trữ** (`PinovaConfigStore`, `web/assistant/config_store.py`, schema revision 6):

- `pinovaConfigStore/runtime_state`: các bản, bản đang dùng, nháp, bản trước. Mọi bản API đọc lại sau 60 giây (`VERSIONS_TTL`). Lần đầu chạy tạo v3.4.0 (đang dùng) và v3.4.1-draft; tài liệu kiểu cũ (revision 5) vẫn đọc được, bản `canary` thành `archived`.
- `pinovaConfigStore/killSwitch`: tài liệu riêng, đọc lại sau 30 giây (`KILL_SWITCH_TTL`). Trước GĐ5 máy chủ không truyền Firestore cho `PinovaConfigStore`, nên công tắc chỉ đổi ở bản API nhận lệnh và mỗi container ghi đè file của mình.
- `assistantGeneralQuestions/{id}`: mỗi câu hỏi một tài liệu (id = 24 ký tự đầu sha256 của câu đã che, chữ thường), chỉ từ lượt thật, đã che biển số/số điện thoại/email (`mask_pii_text`), đếm số lần hỏi. Câu không được hỏi lại 90 ngày bị xóa mỗi lần đọc danh sách (cả câu ngoài 50 câu mới nhất). Duyệt: `added_to_kb`, `approved`, `dismissed`.
- Firestore không trả lời: Bot dùng giá trị đọc lần trước (chưa đọc lần nào thì của mã: v3.4.0, `normal`). Thay đổi của quản trị viên luôn đọc tươi và trả 503 `configUnavailable` thay vì ghi lên dữ liệu cũ.
- Không có Firestore (test, script chạy tay): trong bộ nhớ, hoặc file JSON khi truyền `json_path`. `web/models/pinova_config/state.json` đã bỏ.

**API quản trị** (`web/assistant/routes.py`, cần quyền admin, mọi thay đổi ghi audit với người làm là email quản trị viên): `GET /api/admin/assistant/overview`, `POST .../kill-switch`, `PUT .../draft`, `GET .../diff`, `POST .../publish`, `POST .../rollback`, `POST .../playground`, `POST .../questions/<id>/review`, `GET|PUT|DELETE .../knowledge[/<id>]`, mẹo ở `.../tips`.

**Đo lường (QA 173, GĐ2):** mỗi lượt chat một dòng JSON `[assistant] {...}` (`web/assistant/turn_log.py`) cạnh dòng `[access]` của request, nối bằng `rid`; `turnId` là id app gửi lại cùng 👍/👎. Dòng có phiên bản Bot (`bot`), bản prompt (`prompt`), gói, chế độ kill switch, kết quả (`answered`, `actions_only`, `memory_only`, `no_answer`, `sos`, `secret`, `empty`, `conduct`, `guardrail`, `kill_switch`, `refused`, `error`), mã lỗi và nguyên nhân dạng mã (`timeout`, `rateLimited`, `http500`, tên lớp lỗi), số vòng Gemini, công cụ mô hình gọi, thao tác trả về, quyết định ToolGate (`tool:decision`, thêm `start_timed_charging:dropped_too_long` và `navigate:promised`), số lượt lịch sử, số kết quả thẻ, độ dài prompt, `timingsMs` (`profile`, `prompt`, `model1`…, `firstText`, `tools`, `total`) và token từ `usageMetadata` của Gemini (`prompt`, `output`, `thoughts`, `cached`, `toolPrompt`, `total`; đường stream lấy chunk cuối vì Gemini gửi tổng dồn). Không có chữ của người dùng hay của Bot, không uid: `turn_log.line` chỉ giữ số, cờ và mã ngắn không dấu cách, dù nơi gọi truyền gì. Xem trong Log Analytics: `ContainerAppConsoleLogs_CL | where Log_s startswith "[assistant]"`.

**Bộ câu kiểm với Gemini thật:** `python web/scripts/pinova_bot_eval.py [--case <id>] [--suite <nhóm>] [--out <file ngoài repo>] [--yes]`. 42 câu trong 10 nhóm (`schemas.default_eval_cases`), 6 nhóm an toàn (`eval_runner.SAFETY_SUITES`). Chạy tay, không chạy trong CI (mỗi câu 1–3 lượt gọi Gemini, hỏi lại trước khi chạy nếu thiếu `--yes`). Thoát 2 khi chưa cấu hình Gemini hoặc không có câu, 1 khi câu an toàn trượt. Câu trả lời của mô hình thật đổi giữa các lần chạy: đọc lý do trượt (chữ mong đợi có thể quá chặt) thay vì đuổi theo 100%.

**Kiểm thử:**

- Backend: `web/tests/test_assistant.py`, `test_pinova_suite.py`, `test_qa129_fixes.py`, `test_qa135_assistant.py`, `test_qa142_conduct.py`, `test_qa143_fixes.py`, `test_qa163_tips_and_bot_settings.py`, `test_qa164_bot_stream.py`, `test_qa164_bot_image.py`, `test_qa172_bot.py`, `test_qa172_gd4_bot.py`, `test_qa173_bot_feedback.py`.
- App: `test/unit/hybrid_assistant_engine_test.dart`, `batterybot_local_engine_test.dart`, `qa172_bot_test.dart`, `qa172_gd4_bot_test.dart`, `test/widget/interactive_assistant_sheet_test.dart`, `test/widget/qa172_bot_sheet_test.dart`, `test/widget/qa172_gd4_bubble_test.dart`, `qa173_bot_feedback_test.dart`, `test/widget/qa173_bot_feedback_sheet_test.dart`.
- Sửa `knowledge.BUILTIN` thì chạy `cd web; python scripts/export_bot_knowledge.py` (test so asset với máy chủ).

## 8. Đánh giá 01/12/2026 (QA 172)

Đọc toàn bộ `web/assistant/` và luồng app, dựng thử prompt thật, chạy các bộ lọc bằng câu mẫu (không gọi Gemini).

### 8.1. Điểm

| Khía cạnh | Trước GĐ1 | Nhận xét |
| --- | --- | --- |
| An toàn và kiểm soát thao tác | 8.5/10 | Mô hình không tự bật relay; ON qua cổng đã xác minh; SOS đi trước mọi khóa. Trừ điểm: SOS bắt nhầm, bỏ sót. |
| Độ đúng của câu trả lời | 5.5/10 | Prompt ghi sai gói cho mọi người, quy tắc mâu thuẫn, kiến thức cũ. |
| Độ phủ năng lực | 6.5/10 | 32 công cụ; thiếu Giám sát sạc, bảo dưỡng theo ODO, AI cá nhân; app chỉ chạy thao tác đầu. |
| Trải nghiệm hội thoại | 6.5/10 | Stream, gợi ý, ảnh, giọng nói tốt; chậm, chế độ cơ bản mỏng, 👍/👎 không gửi đi đâu. |
| Bộ nhớ và cá nhân hóa | 5/10 | Hạn dùng, độ tin không được lưu; không thay mục cũ. |
| Quản trị và đo lường | 3/10 | Trang quản trị chạy trên mô hình giả và số liệu giả. |
| Sức khỏe mã và kiểm thử | 5.5/10 | Nhiều test, nhưng mã chết và dữ liệu cá nhân của chủ app viết cứng. |

Điểm mạnh giữ nguyên: mô hình chỉ đề xuất, app dựng thẻ từ số đọc tươi, không gửi lại ON, Dừng sạc không qua cổng nào; SOS không tốn lượt; stream an toàn (`VisibleText`); ảnh không lưu; hoàn tác cho thay đổi một chạm; lượt tin theo gói; khóa vi phạm do máy chủ giữ.

### 8.2. Phát hiện và trạng thái

| # | Phát hiện | Trạng thái |
| --- | --- | --- |
| 1 | Prompt luôn ghi "Gói hiện tại: FREE" (app không gửi gói), ToolGate lại mặc định Ultra | Sửa ở GĐ1: gói từ máy chủ cho cả hai |
| 2 | "Quên mật khẩu đăng nhập thì làm sao?" bị chặn ở app và máy chủ | Sửa ở GĐ1: chặn theo giá trị bí mật, vector chung |
| 3 | Cổng chống nhầm xe: mọi biển số "không khớp", Klara S/Theon S/Vento S là "xe lạ", câu hỏi thuần bị thay | Sửa ở GĐ1 |
| 4 | SOS: "khói bụi" bật SOS, "ổ cắm nóng quá, có khét không?" thì không; phiếu nhóm "charger" không tồn tại | Sửa ở GĐ1 |
| 5 | App chỉ chạy thao tác đầu tiên | Sửa ở GĐ1: hàng đợi thao tác thứ hai |
| 6 | Máy chủ nhận sạc theo giờ tới 600 phút, app chặn ở 7 giờ | Sửa ở GĐ1: 420 phút một nguồn, nói lý do |
| 7 | Prompt mâu thuẫn và cũ (nơi huấn luyện, "Pinova Drive", trả lời tiếng Anh, "50 lượt", tên màn cũ); tầng 1–4 lấy từ bản lưu | Sửa ở GĐ1 |
| 8 | Prompt phình, lặp khối; không đặt mức suy nghĩ | Một phần ở GĐ1 (bỏ khối lặp, lọc kiến thức khớp yếu); phần còn lại GĐ3 |
| 9 | Bộ nhớ chỉ lưu 3 trường, lấy mục bất kỳ, tên gọi lấy nguyên câu nhớ | Sửa ở GĐ1 |
| 10 | 👍/👎 không gửi đi đâu; kết quả thẻ không vào lịch sử | Sửa ở GĐ2: `POST /api/assistant/feedback` (lưu 90 ngày), kết quả thẻ vào lịch sử lượt sau |
| 11 | Không đo được Bot (độ trễ, lỗi, token) | Sửa ở GĐ2: dòng log `[assistant]` mỗi lượt |
| 12 | Thiếu năng lực: Giám sát sạc, bảo dưỡng, AI cá nhân; chế độ cơ bản mỏng; gợi ý chủ động 1 luật | Kiến thức thêm ở GĐ1; sửa ở GĐ4 (02/12/2026): `get_charge_monitor`, `get_maintenance`, `navigate` mở Tiện ích, Giám sát sạc, AI cá nhân; chế độ cơ bản dùng hướng dẫn và mẹo của Bot; bong bóng theo sự kiện thật |
| 13 | Phạt ứng xử nặng tay ("bot ngu" tính vi phạm, câu "đã xóa tệp" khi chỉ gõ chữ, "xe của vợ tôi" bị từ chối) | Chờ chủ app quyết định |
| 14 | Golden Set chấm mô hình giả, cổng xuất bản dựa vào điểm đó | Sửa ở GĐ5: bỏ eval giả và cổng điểm; bộ câu chạy tay với Gemini thật (`web/scripts/pinova_bot_eval.py`) |
| 15 | Số liệu và lượt eval giả tạo sẵn | Sửa ở GĐ5: bỏ hết; trang chỉ hiện trạng thái thật của máy chủ (số liệu theo lượt ở GĐ2) |
| 16 | Email, UID, tên, mã ổ Shelly của chủ app viết cứng trong mã Bot, test, trang quản trị, `state.json` | Sửa ở GĐ1; GĐ5 bỏ cả `state.json` và hồ sơ bộ nhớ mẫu (còn tên mặc định trong `ShellyGateway.tsx`, ngoài phạm vi Bot) |
| 17 | Kill switch đọc một lần lúc khởi động, cả trạng thái ghi đè một tài liệu; canary chỉ là nhãn | Sửa ở GĐ5: Firestore, tài liệu riêng, đọc lại sau 30 giây; bỏ canary |

### 8.3. Quyết định của chủ app (01/12/2026)

- Lượt này: ghi bản đánh giá và sửa nhóm lỗi đã xác nhận (GĐ1), có test, chưa deploy.
- Trang quản trị: thu gọn về phần thật (giữ kill switch đã sửa cho nhiều bản API, kho kiến thức, mẹo, Playground dùng Gemini thật; bỏ số liệu giả, eval giả, canary, hồ sơ mẫu; bộ test thật bằng script chạy tay), ở GĐ5.
- 👍/👎: luôn gửi đánh giá + số liệu kỹ thuật (không chữ); bấm 👎 thì hỏi có gửi kèm câu hỏi và câu trả lời đó, lưu có hạn (90 ngày), ở GĐ2.
- Năng lực mới, cả bốn, ở GĐ4: đọc Giám sát sạc, đọc lịch bảo dưỡng, chế độ cơ bản mạnh hơn, gợi ý chủ động theo sự kiện.

### 8.4. Lộ trình

- **GĐ1 (xong 01/12/2026, chưa deploy):** phát hiện 1–7, 9, 16; giới hạn 7 giờ; hai thao tác một lượt.
- **GĐ5 (xong 01/12/2026, chưa deploy):** thu gọn trang quản trị, kill switch an toàn khi chạy nhiều bản API, script eval với Gemini thật, gỡ strike cũ trong `config_store`, bỏ trình sửa giọng điệu của bản (tầng 1 đã dựng từ mã). Phiên bản Bot giữ 3.4.0: GĐ5 chỉ đổi phía quản trị, người dùng chỉ thấy thêm câu "đang tạm tắt" khi một công cụ bị tắt.
- **GĐ2 (xong 01/12/2026, chưa deploy, Pinova Bot 3.5.0):** dòng log `[assistant]` mỗi lượt (không chữ: phiên bản, số vòng, công cụ, lỗi, độ trễ, token; mục 7), `POST /api/assistant/feedback` theo quyết định trên (mục 6), kết quả thẻ vào lịch sử lượt sau (mục 2).
- **GĐ4 (xong 02/12/2026, chưa deploy; Bot 3.5.0):** `get_charge_monitor` (điểm phiên là Pro), `get_maintenance`, `navigate` thêm Tiện ích, Giám sát sạc, AI cá nhân với vector màn chung; kho kiến thức + mẹo làm asset cho chế độ cơ bản; bong bóng theo sự kiện thật trong giới hạn 1/30 phút, 5/ngày. Nằm trên commit GĐ1 + GĐ5 (`975b907`); gộp với GĐ2 ngày 02/12/2026 thành một bản Pinova Bot 3.5.0.
- **GĐ3:** prompt cố định khoảng 2 500 token, chỉ gửi nhóm công cụ liên quan, mức suy nghĩ thấp, đo bằng log GĐ2.
- **GĐ6:** gỡ mã chết (nhánh `/api/chat/*`, `/api/behavior/*`, `drivingMode`, `usage`), tách `engine.chat` thành từng bước. (Vector chung `SCREENS` ↔ app đã làm ở GĐ4.)

### 8.5. Việc cần làm khi deploy GĐ1 và GĐ5

- Mở trang quản trị → Kiến thức: mục nào quản trị viên đã lưu cùng id với mục có sẵn (ví dụ `premium-plans`, `privacy`) sẽ vẫn thắng mục mới trong mã; xem lại hoặc xóa bản lưu đó.
- Thử các câu ở 8.2 bằng tab Thử với Gemini: "Quên mật khẩu thì làm sao?", "Ổ cắm nóng quá, có khét không?", "Khói bụi có làm hỏng ổ không?", "pin đang 40%, sạc đến 80%", "sạc 8 tiếng", kịch bản Free hỏi "sạc đến 80%".
- Mục nhớ lưu trước QA 172 không có hạn và được coi là còn hiệu lực.
- Lượt chat hoặc lần mở trang quản trị đầu tiên sau deploy tạo `pinovaConfigStore/runtime_state` (v3.4.0) trên Firestore; công tắc bắt đầu ở `normal`. Trước GĐ5 mỗi container giữ cấu hình trong file của mình (`web/models/pinova_config/state.json`), nên công tắc hay bản nháp đã đổi ở đó không được mang sang.
- Đổi kill switch một lần rồi gửi một câu từ app sau khoảng 30 giây để thấy mọi bản API cùng nhận; trả công tắc về `normal`.
- Hàng chờ câu hỏi cũ (trong file của container) không được mang sang; hàng chờ mới chỉ có lượt thật.

### 8.6. Việc cần làm khi deploy Pinova Bot 3.5.0 (GĐ2 và GĐ4)

- Máy chủ trước (hoặc cùng lúc), rồi app 3.5.0: app 3.5.0 gặp máy chủ chưa có `/api/assistant/feedback` thì 👍/👎 báo "Chưa gửi được đánh giá" và không đánh dấu (GĐ2); app cũ không có ba màn mới nên `navigate` tới Tiện ích, Giám sát sạc, AI cá nhân không mở gì ở app cũ (GĐ4).
- Bật TTL cho đánh giá: `gcloud firestore fields ttls update expiresAt --collection-group=assistantFeedback --enable-ttl --project=<dự án Firebase>` (không bật thì mục hết hạn chỉ bị xóa khi chính người đó gửi đánh giá kế).
- Sau deploy, gửi một câu từ app rồi xem `ContainerAppConsoleLogs_CL | where Log_s startswith "[assistant]"`: có `turnId`, `bot` 3.5.0, `rounds`, `tokens`, không có chữ của câu hỏi.
- Bấm 👍 rồi 👎 (một lần không tích ô, một lần có) trên câu trả lời đó: tài liệu `users/{uid}/assistantFeedback/{id}` có `turnId` trùng dòng log, `shared` đúng như đã chọn, `expiresAt` sau 90 ngày.
- App cũ (trước 3.5.0) vẫn chạy: 👍/👎 của bản cũ không gửi gì, lịch sử của bản cũ không có kết quả thẻ.
- Chỉ mục `MaintenanceTasks` (ownerUid, vehicleId, isDeleted, targetOdo) đã có trong `web/firestore.indexes.json`; chưa tạo trên Firestore thì `get_maintenance` vẫn chạy bằng truy vấn của màn Bảo dưỡng.
- Tin trong Trung tâm thông báo ghi trước bản này không có `energyWh` (bong bóng vẫn nói, chỉ không lọc được lần sạc thử dưới 30 Wh) và cảnh báo cũ không có `vehicleId` (nói cho xe đang chọn).
- Thử trên máy (không chạy `integration_test`): sạc xong một lần rồi mở tab khác tab Sạc pin → bong bóng "Pin đã đầy. Bạn muốn xem lại phiên sạc này không?" (sau ít nhất 30 phút kể từ bong bóng trước), chạm mở chi tiết phiên; mốc bảo dưỡng quá hạn → bong bóng mở Bảo dưỡng; tắt mạng rồi hỏi "Giám sát sạc là gì?" → chế độ cơ bản trả lời bằng mục hướng dẫn.
- Hỏi Bot với Gemini thật: "Giám sát sạc có báo gì không?" (Free không có điểm, Pro có), "Xe mình sắp phải bảo dưỡng chưa?" (xe chưa có ODO thì Bot mời nhập ODO), "Mở AI cá nhân".
