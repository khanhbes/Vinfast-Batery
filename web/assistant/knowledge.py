"""App knowledge for Pinova Bot: built-in entries + admin edits (Firestore).

Retrieval is a small keyword ranker over accent-folded text; the top entries
go into the prompt. Admin documents in ``assistantKnowledge`` override a
built-in entry with the same id or add new ones (enabled=false hides one).
"""
from __future__ import annotations

import re
import threading
import time
import unicodedata


def _vnd(amount: int) -> str:
    return f"{int(amount):,}".replace(",", ".") + "đ"


# QA 172: what each paid plan adds, in the app's words. Only features the
# app has (QA 138/150: off-peak, sharing and the monthly report are not
# built); the plan of each comes from billing.features, so a feature that
# moves plans moves here too.
PLAN_FEATURE_LABELS = {
    "target_charging": "Sạc AI (sạc đến % rồi tự ngắt)",
    "target_edit": "đổi mục tiêu khi đang sạc",
    "trip_estimate": "Lộ trình",
    "battery_health": "xu hướng và bài kiểm tra Sức khỏe pin, biểu đồ và lịch gợi ý ở Thói quen sạc",
    "charge_report": "điểm từng phiên ở Giám sát sạc",
    "assistant_image": "gửi ảnh cho Pinova Bot",
    "appearance": "kiểu giao diện",
    "history_export": "xuất lịch sử",
    "night_charging": "Sạc đêm an toàn",
    "learning_train": "nút Huấn luyện và các lớp AI ở AI cá nhân",
    "ultra_look": "màu giao diện riêng",
}


def plan_summary() -> str:
    """Pinova Premium in one paragraph. Prices, limits and the trial come from
    ``billing.features`` (QA 172: the prompt and this knowledge each had a
    copy, and the bot told everyone "50 lượt" a day)."""
    from billing import features as plans

    def added(tier: str) -> str:
        return ", ".join(label for feature, label in PLAN_FEATURE_LABELS.items()
                         if plans.required_tier(feature) == tier)

    def limits(tier: str) -> str:
        days = plans.limit(tier, "history_days")
        history = f"lịch sử {days} ngày" if days else "lịch sử đầy đủ"
        prefix = "tối đa " if tier == "ultra" else ""
        return (f"{prefix}{plans.limit(tier, 'max_vehicles')} xe, {history}, "
                f"Pinova Bot {plans.limit(tier, 'assistant_daily')} tin/ngày")

    pro, ultra = plans.PRICES["pro"], plans.PRICES["ultra"]
    return ("Gói Pinova Premium (Cài đặt → Pinova Premium). "
            "Free: an toàn khi sạc, sạc Theo giờ, quét đồng hồ, Sức khỏe pin (số ước tính), điểm Thói quen sạc, "
            f"Giám sát sạc, Bảo dưỡng, trợ giúp, {limits('free')}. "
            f"Pro ({_vnd(pro['month'])}/tháng hoặc {_vnd(pro['year'])}/năm): thêm {added('pro')}, {limits('pro')}. "
            f"Ultra ({_vnd(ultra['month'])}/tháng hoặc {_vnd(ultra['year'])}/năm): thêm {added('ultra')}, "
            f"{limits('ultra')}. Dùng thử {plans.TRIAL_TIER.capitalize()} {plans.TRIAL_DAYS} ngày, "
            "một lần mỗi tài khoản.")


def bot_daily_limits() -> str:
    """"Free 10, Pro 30, Ultra 100", read from billing.features."""
    from billing import features as plans

    return ", ".join(f"{tier.capitalize()} {plans.limit(tier, 'assistant_daily')}" for tier in plans.TIERS)


BUILTIN: list[dict] = [
    # -- QA 135, checked again against AGENTS.md in QA 172 ----------------------
    {"id": "premium-plans", "title": "Gói Pinova Premium (Free / Pro / Ultra)",
     "keywords": ["premium", "gói", "pro", "ultra", "free", "nâng cấp", "giá", "trả phí", "dùng thử", "mua"],
     "body": plan_summary() + " Chi phí theo tháng (Sạc pin → Lịch sử), ước tính sạc tự học theo xe và việc xem, "
             "tắt, xóa dữ liệu AI có ở mọi gói. App chưa thu tiền: gói bật bằng mã kích hoạt hoặc dùng thử. "
             "Hết hạn gói không ngắt phiên đang sạc."},
    {"id": "promo-code", "title": "Mã kích hoạt và mã khuyến mãi",
     "keywords": ["mã", "khuyến mãi", "giảm giá", "voucher", "coupon", "promo", "kích hoạt", "mã ưu đãi", "nhập mã"],
     "body": "Hiện app chưa thu tiền: gói Pro hoặc Ultra bật bằng mã do đội Pinova cấp. Vào Cài đặt → Pinova Premium, "
             "bấm 'Nhập mã để kích hoạt' ở gói muốn dùng (hoặc ô Mã khuyến mãi) rồi nhập mã; Pinova Bot cũng áp được "
             "mã bạn đọc cho nó (bạn bấm xác nhận). Mỗi mã dùng một lần cho mỗi tài khoản và có hạn dùng. Gói bật bằng "
             "mã hiện dòng 'Đã kích hoạt bằng mã ưu đãi · dùng đến …'. Nhập sai nhiều lần thì phải chờ 10 phút."},
    {"id": "help-center", "title": "Trợ giúp & khắc phục sự cố",
     "keywords": ["trợ giúp", "hỗ trợ", "lỗi", "không được", "liên hệ", "email", "khắc phục", "báo lỗi"],
     "body": "Cài đặt → Trợ giúp & khắc phục sự cố (mọi gói): app tự kiểm tra mạng, máy chủ, tài khoản, xe, ổ Shelly, "
             "quyền thông báo, camera, chạy nền và có nút sửa từng mục. 'Gửi yêu cầu hỗ trợ' gửi câu hỏi tới đội Pinova "
             "kèm kết quả kiểm tra (không gồm mật khẩu); trả lời hiện trong app và thông báo."},
    {"id": "target-edit", "title": "Đổi mục tiêu khi đang sạc",
     "keywords": ["đổi mục tiêu", "sạc thêm", "lên 90", "giảm mục tiêu", "sửa mục tiêu"],
     "body": "Khi đang sạc đến % (gói Pro), bấm 'Đổi mục tiêu' dưới thẻ đang sạc. Giảm: máy chủ ngắt ở mức mới. Tăng: "
             "máy chủ gia hạn giới hạn an toàn của ổ Shelly (vẫn kiểm tra điện áp, dòng, nhiệt) rồi mới nhận mục tiêu "
             "mới; bạn vuốt xác nhận vì sạc lâu hơn. Không gia hạn được thì giữ mục tiêu cũ."},
    {"id": "battery-health", "title": "Sức khỏe pin",
     "keywords": ["pin chai", "chai pin", "sức khỏe pin", "dung lượng còn", "pin còn tốt", "soh", "bài kiểm tra pin"],
     "body": "Tiện ích → Sức khỏe pin. Số chính là pin giữ được bao nhiêu so với lúc bắt đầu theo dõi (mốc lập từ những "
             "lần sạc đầu), kèm sai số; dung lượng so với số hãng công bố là ước tính phụ. Số tính từ điện năng ổ Shelly "
             "đo và % bạn đọc trên đồng hồ xe sau mỗi lần sạc, nên cần ổ Shelly và càng nhiều lần nhập % thật càng "
             "chính xác. Mọi gói xem số ước tính; xu hướng theo tháng và bài kiểm tra thuộc gói Pro. Bài kiểm tra: đi "
             "xe tới 30% hoặc thấp hơn, ghi % (quét đồng hồ), rồi sạc tới khi máy chủ nhận pin đầy. Thay đổi nằm trong "
             "sai số nghĩa là chưa thấy giảm rõ. Tắt 'Cho phép AI học' thì số đứng yên."},
    {"id": "night-charging", "title": "Sạc đêm an toàn",
     "keywords": ["sạc đêm", "ban đêm", "qua đêm", "sáng dậy", "giờ thức", "an toàn ban đêm", "cháy nổ"],
     "body": "Tiện ích → Sạc đêm an toàn (gói Ultra): nhập % pin hiện tại, mức 80/85/90% và giờ thức dậy, vuốt một lần "
             "để hẹn. Máy chủ bật sạc muộn nhất có thể để đạt mức đã chọn khoảng 20 phút trước giờ thức, pin không nằm "
             "ở mức cao suốt đêm (app không tính theo giá điện). Pin đã gần mức chọn (cao hơn mức đó trừ 5%) thì không "
             "cần hẹn. Ban đêm ngắt ngay khi ổ trên 60 °C, công suất cao bất thường hoặc sạc quá lâu; mọi điện thoại "
             "nhận cảnh báo kêu như báo thức. Ổ Shelly vẫn có hẹn giờ tự tắt. Nên cắm ổ ở nơi thoáng, không đặt xe "
             "gần vật dễ cháy."},
    {"id": "scan-tips", "title": "Quét đồng hồ xe",
     "keywords": ["quét", "camera", "đọc sai", "không nhận", "đồng hồ", "scan"],
     "body": "Tổng quan → 'Cập nhật % pin & ODO' → Quét đồng hồ. Đưa cả số % pin và ODO vào khung, tránh chói đèn, giữ "
             "máy yên 1–2 giây. App đọc ngay trên máy; sau khoảng 2.5 giây nếu chưa chắc sẽ gửi một ảnh vùng đồng hồ "
             "lên máy chủ để AI đọc (không lưu ảnh, số lượt theo gói). Đọc xong bấm 'Dùng số này' rồi so lại với đồng "
             "hồ xe trước khi Lưu."},
    {"id": "tabs", "title": "Các tab chính của app",
     "keywords": ["tab", "màn hình", "menu", "điều hướng", "ở đâu"],
     "body": "App có 4 tab dưới cùng: Tổng quan (pin, quãng đường ước tính, lối tắt), Sạc pin (ba mục Sạc AI, Theo giờ "
             "và Lịch sử), Tiện ích (Sức khỏe pin, Thói quen sạc, Giám sát sạc, Sạc đêm an toàn, Lộ trình, AI cá nhân, "
             "Bảo dưỡng, Thành tựu, Mẹo nhỏ) và Cài đặt (tài khoản, xe, ổ Shelly, Pinova Premium, Pinova Bot, giao "
             "diện, thông báo đẩy, trợ giúp). Nút Pinova Bot nổi ở mép phải màn hình."},
    {"id": "overview", "title": "Tổng quan",
     "keywords": ["tổng quan", "pin hiện tại", "quãng đường", "km", "odo", "đi được bao xa"],
     "body": "Tổng quan có thẻ xe đang chọn (% pin và lúc đọc, quãng đường ước tính, trạng thái ổ Shelly), thao tác "
             "nhanh (Lộ trình, Bảo dưỡng, Giám sát sạc), nút 'Cập nhật % pin & ODO', Sức khỏe pin và biểu đồ 7 ngày "
             "qua. Quãng đường = (pin − 5% dự trữ) × km cho 1% (học từ các chuyến đi của bạn; chưa đủ dữ liệu thì "
             "theo định mức dòng xe); đây là ước tính, không phải số đo của pin."},
    {"id": "battery-input", "title": "Nhập mức pin",
     "keywords": ["nhập pin", "mức pin", "sửa pin", "cập nhật pin", "núm bạc"],
     "body": "App không đọc trực tiếp pin của xe. Bạn nhập mức pin (và ODO) theo đồng hồ xe: Tổng quan → 'Cập nhật % "
             "pin & ODO' (nhập tay, hoặc Quét đồng hồ: app tự nhận % pin và ODO ngay trên máy, bạn kiểm lại rồi Lưu), "
             "chạm vào số % ở tab Sạc pin, hoặc nhờ Pinova Bot cập nhật. Trên vòng ở tab Sạc pin, núm màu của gói là "
             "mức muốn sạc tới."},
    {"id": "charge-ai", "title": "Sạc AI: sạc đến mức pin mục tiêu",
     "keywords": ["sạc ai", "dự đoán", "bao lâu", "thời gian sạc", "mục tiêu", "sạc đến", "tự ngắt", "80%"],
     "body": "Sạc pin → Sạc AI (gói Pro): chọn mức pin muốn sạc tới rồi bấm Dự đoán; máy chủ ước tính thời gian theo "
             "điện năng xe cần cho 1% pin và công suất sạc học từ chính xe bạn. Số pin cũ hơn 2 giờ thì app hỏi lại % "
             "trước khi dự đoán. Vuốt 'Sạc đến X%' để bật: máy chủ tự ngắt khi ước tính đạt X%; chọn 100% thì chờ tín "
             "hiệu pin đầy. Ổ Shelly có hẹn giờ trần an toàn (dự kiến × 1.5 + 20 phút, tối đa 7 giờ) để vẫn tự tắt "
             "nếu máy chủ mất kết nối. Xe ngừng nhận điện (pin đầy hoặc chưa cắm) quá 3 phút thì ổ tự tắt. Ở mọi "
             "phiên (cả Theo giờ), công suất dưới 40 W suốt 5 phút sau khi đã sạc mạnh nghĩa là pin đầy (100%) và ổ "
             "tự ngắt. Trong lúc sạc, thông báo trên điện thoại hiện % ước tính và giờ đầy; nút Dừng sạc trên thông "
             "báo dùng được cả khi app đã đóng."},
    {"id": "charge-learning", "title": "App học từ dữ liệu của bạn (AI cá nhân)",
     "keywords": ["nhập %", "sau khi sạc", "đồng hồ xe", "sai lệch", "chính xác", "học", "fine-tune", "odo", "huấn luyện", "ai cá nhân"],
     "body": "Xe không có kết nối pin, nên sau mỗi lần sạc app hỏi 'Đồng hồ xe đang báo bao nhiêu %?'. Nhập đúng số "
             "trên xe (và ODO nếu muốn); không nhập cũng được, ổ vẫn tự ngắt. Số bạn nhập và lúc app tự nhận biết pin "
             "đầy được lưu lại; khi đủ dữ liệu mới (2 lần sạc đầu, sau đó mỗi 3 lần), app tự cập nhật ước tính sạc ở "
             "mọi gói, trừ khi bạn tắt Tự huấn luyện ở Tiện ích → AI cá nhân. App chỉ dùng bản mới nếu nó không kém "
             "bản cũ. Gói Ultra có thêm nút Huấn luyện, lớp bù lệch đồng hồ và AI nhỏ. Ước tính chuyến đi chỉ đổi khi "
             "bấm Huấn luyện (gói Ultra, app báo khi có 10 chuyến mới). Nhập sau khi đã chạy xe thì không dùng để học. "
             "Có thể nhập lại % trong Lịch sử → chi tiết phiên."},
    {"id": "charge-timed", "title": "Sạc theo giờ",
     "keywords": ["hẹn giờ", "theo giờ", "ngắt lúc", "timer", "30 phút", "1 giờ", "tự ngắt", "đổi giờ ngắt"],
     "body": "Sạc pin → Theo giờ (mọi gói): chọn giờ ổ tự tắt (ví dụ bây giờ 7:00, chọn Ngắt lúc 9:30), chạm giờ để "
             "chọn hoặc dùng nút − / +. Từ 5 phút đến tối đa 7 giờ. Ổ Shelly giữ hẹn giờ ngay trong ổ nên tắt đúng giờ "
             "kể cả khi mất mạng. Số pin cũ hơn 2 giờ thì app hỏi lại % trước khi bật. Đang sạc vẫn bấm 'Đổi giờ ngắt' "
             "để ngắt sớm hơn hoặc muộn hơn (muộn hơn phải vuốt xác nhận như lúc bật). Xe không nhận điện quá 10 phút "
             "thì ổ tự tắt. Bật sạc luôn cần vuốt xác nhận và chỉ báo thành công sau khi đọc lại thấy ổ đã bật và hẹn "
             "giờ đang chạy."},
    {"id": "charge-stop", "title": "Dừng sạc",
     "keywords": ["dừng sạc", "tắt sạc", "ngắt", "stop"],
     "body": "Dừng sạc bằng nút Dừng sạc ở tab Sạc pin, trên thẻ đang sạc, trên thông báo (cả khi app đã đóng), hoặc "
             "nhờ Pinova Bot. Máy chủ gửi lệnh tắt và đọc lại; nếu Shelly Cloud báo chậm, phiên chuyển 'chờ xác nhận' "
             "và không gửi lại lệnh. Lúc điện thoại mất mạng, lệnh Dừng không tới được máy chủ; ổ vẫn tự tắt theo hẹn "
             "giờ của nó."},
    {"id": "charge-locked", "title": "Vì sao nút sạc bị khóa",
     "keywords": ["bị khóa", "không bật được", "khóa", "chưa sẵn sàng", "giám sát"],
     "body": "Nút sạc khóa khi: chưa liên kết ổ Shelly, ổ ngoại tuyến, chưa qua kiểm tra an toàn không tải, máy chủ "
             "giám sát sạc chưa sẵn sàng (thường vài phút sau khi cập nhật), ổ đang bật, đang có phiên khác, hoặc số "
             "đo ngoài ngưỡng an toàn (điện áp 190–255 V, tối đa 12 A, 2500 W, 75 °C)."},
    {"id": "safety", "title": "An toàn khi sạc",
     "keywords": ["an toàn", "quá nhiệt", "12a", "2500w", "điện áp", "ngưỡng"],
     "body": "Giới hạn an toàn: tối đa 12 A / 2500 W, điện áp 190–255 V, nhiệt độ ổ tối đa 75 °C. Máy chủ kiểm tra số "
             "đo trực tiếp trước mỗi lần bật; vượt ngưỡng sẽ không bật hoặc tự ngắt. Không để xe sạc không người trông "
             "ở nơi dễ cháy."},
    {"id": "shelly-connect", "title": "Kết nối ổ Shelly",
     "keywords": ["kết nối shelly", "liên kết", "mã kết nối", "6 ký tự", "shelly plug", "mua ổ"],
     "body": "Ổ cắm thông minh Shelly (Shelly Plug S Gen3) là thiết bị mua riêng; chưa có ổ vẫn dùng được app (nhập "
             "% pin, Lộ trình, Bảo dưỡng). Cài đặt → Ổ Shelly có ba cách nối: 'Cùng Wi-Fi', 'Tài khoản Shelly' và 'Mã "
             "kết nối' (mã 6 ký tự do đội Pinova cấp, dùng một lần, hạn 24 giờ). Sau khi nối cần chạy kiểm tra an toàn "
             "không tải: rút mọi thiết bị khỏi ổ rồi làm theo hướng dẫn. Mỗi ổ dùng chung tối đa 2 tài khoản."},
    {"id": "shelly-offline", "title": "Ổ Shelly mất kết nối",
     "keywords": ["mất kết nối", "ngoại tuyến", "offline", "tạm mất", "không đọc được"],
     "body": "Nếu app báo 'Tạm mất kết nối': kiểm tra ổ còn điện, đèn ổ, Wi-Fi nhà, và trong app Shelly chính hãng ổ "
             "có online không. Rút ra cắm lại để ổ khởi động lại và đồng bộ giờ. App tự đọc lại; trong lúc đó điều "
             "khiển bị khóa để an toàn."},
    {"id": "history", "title": "Lịch sử sạc",
     "keywords": ["lịch sử", "phiên sạc", "chi phí", "điện năng", "wh", "kwh", "báo cáo", "xuất"],
     "body": "Sạc pin → Lịch sử: thẻ tổng kết tháng (điện nạp, chi phí theo giá điện bạn đặt, thời gian, số phiên) và "
             "từng phiên theo ngày. Chọn 'Xe này' hoặc 'Tất cả xe'; nút Lọc chọn khoảng ngày, kiểu sạc (Sạc AI, Theo "
             "giờ) và kết quả. Chạm một phiên để xem chi tiết và nhập % pin sau sạc. Gói Free xem 30 ngày gần nhất; "
             "xuất lịch sử (nút trên thẻ tháng) thuộc gói Pro. Phiên thử dưới 30 Wh không hiện."},
    {"id": "tariff", "title": "Giá điện",
     "keywords": ["giá điện", "đồng/kwh", "tiền điện", "biểu giá", "đơn giá"],
     "body": "Giá điện (đồng/kWh) dùng để tính chi phí mỗi phiên sạc ở tab Lịch sử. Đặt ở Cài đặt → Ổ Shelly → Đơn giá "
             "điện, hoặc nhờ Pinova Bot đổi (bạn bấm xác nhận)."},
    {"id": "maintenance", "title": "Bảo dưỡng",
     "keywords": ["bảo dưỡng", "bảo hành", "lịch hẹn", "nhắc", "odo"],
     "body": "Tiện ích → Bảo dưỡng hiển thị các mốc bảo dưỡng; một mốc đến hạn theo km hoặc theo ngày hẹn, cái nào đến "
             "trước. Với dòng Feliz, nút Tạo lịch chuẩn theo sổ hướng dẫn VinFast Feliz S: lần đầu ở 1 000 km hoặc "
             "tháng thứ 1, sau đó mỗi 5 000 km hoặc 6 tháng; mỗi lần kiểm tra cùng 19 hạng mục (phanh, lốp, vành, giảm "
             "xóc, đèn còi, pin, động cơ và các hạng mục khác), sổ không định sẵn mốc thay phụ tùng. Dòng xe khác nên đối chiếu sổ của "
             "xe. Đánh dấu đã làm xong thì ghi ODO lúc làm (bắt buộc), chi phí, ghi chú và app đề xuất mốc sau. Pinova "
             "Bot có thể tạo, đổi ngày hoặc hủy lịch nhắc bảo dưỡng và bảo hành; ngày hết bảo hành do bạn cung cấp, "
             "không phải xác nhận của hãng. Pinova Bot đọc được các mốc quá hạn hoặc sắp đến hạn của xe đang chọn và "
             "nhắc một lần bằng bong bóng khi một mốc tới hạn."},
    {"id": "achievements", "title": "Thành tựu",
     "keywords": ["thành tựu", "huy hiệu", "hạng", "điểm"],
     "body": "Thành tựu ghi nhận thói quen tốt: sạc đúng mức bảo vệ pin, dùng Pinova Bot, duy trì bảo "
             "dưỡng. Mỗi thành tựu cho điểm và nâng hạng. Xem trong Tiện ích → Thành tựu."},
    {"id": "garage", "title": "Xe của tôi",
     "keywords": ["xe của tôi", "gara", "thêm xe", "đổi xe", "chọn xe", "phương tiện"],
     "body": "Cài đặt → Xe của tôi để thêm xe, sửa thông tin (tên, biển số, ODO, dung lượng pin) và chọn xe đang dùng. "
             "Mỗi mẫu xe chỉ thêm một lần; số xe tối đa theo gói. Mọi số liệu sạc, lịch sử, bảo dưỡng gắn theo xe "
             "đang chọn. Sửa ODO nhỏ hơn số cũ (nhập nhầm) ở Xe của tôi → Thông số chi tiết."},
    {"id": "specs", "title": "Thông số xe",
     "keywords": ["thông số", "dung lượng pin", "công suất sạc", "ảnh xe"],
     "body": "Thông số xe lấy từ danh mục xe: dung lượng pin (Wh), công suất sạc, quãng đường và tốc độ hãng công bố; "
             "số hãng chưa công bố ghi 'Chưa công bố'. Xem ở Cài đặt → Xe của tôi → Thông số chi tiết."},
    {"id": "trip", "title": "Lộ trình: đi được tới đâu",
     "keywords": ["hành trình", "chuyến đi", "đi xa", "đủ pin", "lộ trình", "hao pin", "đi được không", "bao nhiêu km"],
     "body": "Lộ trình (gói Pro; Tổng quan → thao tác nhanh, hoặc Tiện ích) ước tính % pin hao cho chuyến đi: chọn "
             "điểm đi (gõ hoặc 'Vị trí của tôi') và điểm đến trên bản đồ, hoặc nhập số km (1 đến 1 000 km); chọn tốc "
             "độ, thời tiết, số người, hàng, đường dốc, khứ hồi. App cho biết % khi tới nơi, kết luận đủ, sát hay không "
             "đủ và gợi ý: sạc trước đến X% (mở tab Sạc đã điền mục tiêu), chạy chậm, tuyến ngắn hơn, sạc ở điểm đến. "
             "Mức hao dựa trên km cho 1% học từ ODO và % bạn nhập; chưa đủ dữ liệu thì theo định mức dòng xe."},
    {"id": "battery-monitor", "title": "Theo dõi pin",
     "keywords": ["theo dõi pin", "nhiệt độ pin", "xu hướng"],
     "body": "Theo dõi pin nằm ở Tiện ích → Sức khỏe pin: dung lượng pin còn lại ước tính từ các lần sạc qua ổ Shelly "
             "và xu hướng theo tháng. Mức pin hiện tại và quãng đường còn đi được nằm ở thẻ xe trên Tổng quan."},
    {"id": "notifications", "title": "Thông báo",
     "keywords": ["thông báo", "push", "chuông", "nhắc"],
     "body": "Chuông ở góc trên mở Trung tâm thông báo. App hiện thông báo đang sạc (% ước tính, giờ đầy, nút Dừng sạc) "
             "và báo khi phiên kết thúc kèm tóm tắt (% đầu → % cuối, điện năng, thời gian), cảnh báo an toàn và nhắc "
             "bảo dưỡng. Bật hoặc tắt ở Cài đặt → Thông báo đẩy (hoặc nhờ Pinova Bot). Tắt thông báo đẩy thì điện "
             "thoại này cũng không nhận tín hiệu tức thì khi máy khác bật hay tắt sạc; trạng thái vẫn cập nhật ở lần "
             "đọc kế tiếp."},
    {"id": "language", "title": "Ngôn ngữ",
     "keywords": ["ngôn ngữ", "tiếng anh", "english", "tiếng việt", "language"],
     "body": "App hiện chỉ có tiếng Việt; chưa có bản tiếng Anh nên không có tùy chọn đổi ngôn ngữ. Pinova Bot cũng trả "
             "lời bằng tiếng Việt."},
    {"id": "multi-device", "title": "Dùng nhiều điện thoại",
     "keywords": ["điện thoại khác", "nhiều máy", "đồng bộ", "đăng nhập máy khác"],
     "body": "Đăng nhập cùng tài khoản trên nhiều điện thoại: dữ liệu xe, lịch sử và trạng thái sạc đồng bộ qua máy "
             "chủ. Khi một máy bật hay tắt sạc, máy kia nhận tín hiệu và cập nhật trong vài giây; mất tín hiệu thì cập "
             "nhật ở lần đọc kế tiếp (tối đa 60 giây)."},
    {"id": "battery-care", "title": "Mẹo giữ pin bền",
     "keywords": ["giữ pin", "bền pin", "80%", "chai pin", "mẹo"],
     "body": "Lời khuyên tùy loại pin của xe. Pin lithium (lithium sắt, NMC, Li-ion): sạc tới 80–90% cho dùng hằng "
             "ngày giúp pin bền hơn; sạc 100% khi cần đi xa. Ắc quy chì: ngược lại, nên sạc đầy sau mỗi lần dùng và "
             "đừng để lưng chừng hay cạn lâu ngày, vì ắc quy chì để thiếu điện sẽ mau yếu; không nên dừng ở 80%. Khi "
             "app nhắc sạc đầy một lần (để đồng hồ xe đo lại cho đúng) thì nên làm theo. Mọi loại: tránh để cạn dưới "
             "10% lâu, tránh sạc ngay khi pin còn nóng sau khi chạy, đỗ xe nơi thoáng mát."},
    {"id": "privacy", "title": "Pinova Bot nhớ gì",
     "keywords": ["nhớ gì", "quyền riêng tư", "xóa dữ liệu", "học", "bộ nhớ"],
     "body": "Pinova Bot ghi nhớ những điều bạn kể (ví dụ quãng đường đi làm) để trả lời sát hơn. Xem, xóa từng mục hoặc "
             "tắt 'Học từ điều bạn kể' ở Cài đặt → Pinova Bot → 'Pinova Bot đang nhớ gì'. Câu hỏi được xử lý bởi Google "
             "Gemini qua máy chủ của app; lịch sử chat chỉ lưu trên điện thoại, ảnh gửi cho Bot không được lưu. Số tin "
             f"mỗi ngày theo gói ({bot_daily_limits()}); hết lượt thì Bot trả lời ở chế độ cơ bản."},
    {"id": "bot-scope", "title": "Pinova Bot làm được gì",
     "keywords": ["bot làm được gì", "giúp gì", "trợ lý", "batterybot", "pinova bot"],
     "body": "Pinova Bot trả lời về app, xe, pin, sạc và ổ Shelly; đọc trạng thái sạc, lịch sử, tổng kết tháng, Sức khỏe "
             "pin, Giám sát sạc, lịch bảo dưỡng, gói và lịch sạc đêm của bạn; mở đúng màn hình (cả Tiện ích, Giám sát "
             "sạc, AI cá nhân); ước tính pin cho chuyến đi và thời gian sạc; chuẩn bị sạc đến X% hoặc bật sạc theo giờ "
             "(bạn vuốt xác nhận), dừng sạc; cập nhật mức pin, ODO, xe đang chọn, mục tiêu sạc, giá điện; tạo, đổi, hủy "
             "lịch nhắc bảo dưỡng; bật hoặc tắt thông báo đẩy; soạn yêu cầu gửi đội hỗ trợ. Mọi thay đổi đều có thẻ để "
             "bạn xác nhận. Gói Pro trở lên gửi được ảnh (đèn báo, ổ cắm) để Bot xem. Mất mạng hoặc hết lượt tin thì "
             "Bot trả lời ở chế độ cơ bản."},
    # -- QA 172: screens the bot did not know ---------------------------------
    {"id": "charge-monitor", "title": "Giám sát sạc",
     "keywords": ["giám sát sạc", "bất thường", "cảnh báo sạc", "cảnh báo khi sạc", "báo động", "điểm phiên",
                  "độ nhạy", "giờ yên lặng"],
     "body": "Tiện ích → Giám sát sạc: máy chủ theo dõi từng phiên sạc qua ổ Shelly và so với mức bình thường của chính "
             "xe (học từ các phiên không có báo động). Dấu hiệu nguy hiểm thì máy chủ ngắt ổ ngay, ở mọi gói, và không "
             "tắt được. Cảnh báo nhẹ hơn chỉ gửi khi xe đã có đủ dữ liệu (ít nhất 10 phiên được đánh giá) và bạn bật "
             "nhận cảnh báo; độ nhạy, loại cảnh báo và giờ yên lặng chỉnh ở màn này. Điểm và quá trình từng phiên "
             "thuộc gói Pro. Tắt 'Cho phép AI học' thì mức bình thường của xe ngừng học. Hỏi Pinova Bot 'lúc sạc có "
             "gì bất thường không?' để nghe trạng thái và các cảnh báo gần đây; Bot cũng nhắc một lần bằng bong bóng "
             "khi có cảnh báo mới."},
    {"id": "charge-habits", "title": "Thói quen sạc",
     "keywords": ["thói quen sạc", "điểm thói quen", "lịch sạc gợi ý", "sạc ban đêm", "nhận xét"],
     "body": "Tiện ích → Thói quen sạc: điểm thói quen và nhận xét tính từ các phiên sạc qua ổ Shelly (giờ cắm, mức pin "
             "lúc cắm và lúc rút, sạc đầy bao lâu một lần). Mọi gói xem điểm và nhận xét chính; gói Pro trở lên có biểu "
             "đồ, mọi nhận xét và lịch sạc gợi ý (chỉ khi có một khung giờ bạn hay sạc). Nhận xét chỉ dựa trên số đã "
             "đo, không đoán."},
    {"id": "personal-ai", "title": "AI cá nhân",
     "keywords": ["ai cá nhân", "cho phép ai học", "tự huấn luyện", "xóa dữ liệu ai", "huấn luyện lại"],
     "body": "Tiện ích → AI cá nhân (mọi gói): xem app đã học gì từ xe (Wh cho 1%, km cho 1%, số lần sạc và chuyến đi "
             "đã học), công tắc 'Cho phép AI học', 'Tự huấn luyện' và nút 'Xóa dữ liệu AI cá nhân'. Nút Huấn luyện và "
             "'Huấn luyện lại từ đầu' (trong menu ⋮) thuộc gói Ultra. Xóa dữ liệu thì app quay về định mức dòng xe; "
             "cài đặt Giám sát sạc vẫn giữ."},
    {"id": "tips", "title": "Mẹo nhỏ",
     "keywords": ["mẹo nhỏ", "mẹo hôm nay", "mẹo mỗi ngày", "lời khuyên"],
     "body": "Tiện ích → Mẹo nhỏ có các mẹo đi xe, sạc và giữ pin (mẹo theo loại pin của xe). Mỗi ngày có tối đa một "
             "bong bóng mẹo cạnh nút Pinova Bot (không hiện ở tab Sạc pin); tắt bằng 'Mẹo mỗi ngày' ở Cài đặt → "
             "Pinova Bot."},
    {"id": "bot-settings", "title": "Cài đặt Pinova Bot",
     "keywords": ["cài đặt bot", "giọng trả lời", "độ dài", "gọi bạn là", "xưng hô", "câu hỏi gợi ý", "lịch sử chat"],
     "body": "Cài đặt → Pinova Bot: chọn giọng trả lời (Thân thiện, Ngắn gọn, Chuyên sâu kỹ thuật; Lịch thiệp cho "
             "gói Pro trở lên), độ dài câu trả lời (Ngắn, Vừa, Chi tiết), 'Pinova Bot gọi bạn là', 'Điều Pinova Bot nên biết về bạn' (không ghi mật "
             "khẩu hay mã), 'Mẹo mỗi ngày', 'Chào buổi sáng', 'Câu hỏi gợi ý', 'Học từ điều bạn kể', 'Pinova Bot đang "
             "nhớ gì', 'Xóa toàn bộ lịch sử chat' và số tin còn lại hôm nay."},
    {"id": "login-help", "title": "Đăng nhập, quên mật khẩu",
     "keywords": ["quên mật khẩu", "đổi mật khẩu", "đăng nhập", "không đăng nhập được", "lấy lại mật khẩu", "xác minh email", "mật khẩu"],
     "body": "Quên mật khẩu: ở màn Đăng nhập bấm 'Quên mật khẩu?', nhập email để nhận hướng dẫn đặt lại mật khẩu (xem cả "
             "thư rác). Đổi mật khẩu khi đang đăng nhập: Cài đặt → Hồ sơ → 'Đổi mật khẩu' (cần mật khẩu cũ, mật khẩu "
             "mới ít nhất 6 ký tự). Email chưa xác minh vẫn dùng app được; gửi lại email xác minh ở Hồ sơ. Không gửi "
             "mật khẩu cho Pinova Bot hay đội hỗ trợ."},
    {"id": "delete-account", "title": "Xóa tài khoản",
     "keywords": ["xóa tài khoản", "hủy tài khoản", "xóa dữ liệu của tôi", "xoá tài khoản"],
     "body": "Cài đặt → Hồ sơ → Xóa tài khoản: nhập lại mật khẩu, gõ XÓA để xác nhận. Không xóa được khi đang có phiên "
             "sạc (dừng sạc trước). Xóa tài khoản xóa xe, lịch sử, dữ liệu AI và không hoàn tác được; bản ghi giao dịch "
             "gốc được giữ theo quy định kế toán. Trang hướng dẫn công khai: /xoa-tai-khoan."},
    # -- QA 172 GĐ4: the basic mode and the bubbles -----------------------------
    {"id": "basic-mode", "title": "Chế độ cơ bản của Pinova Bot",
     "keywords": ["chế độ cơ bản", "hết lượt", "hết tin", "mất mạng", "không có mạng", "bot không trả lời",
                  "ngoại tuyến"],
     "body": "Khi điện thoại mất mạng, máy chủ chưa trả lời hoặc bạn đã dùng hết lượt tin hôm nay, Pinova Bot chuyển "
             "sang chế độ cơ bản ngay trên máy: trả lời từ hướng dẫn app và Mẹo nhỏ có sẵn trong app (cùng nội dung "
             "Bot dùng khi có mạng). Xem pin, lịch sử, lịch nhắc, bật hoặc dừng sạc vẫn làm được khi app còn kết nối "
             "tới máy chủ (ví dụ lúc hết lượt tin), luôn có bước xác nhận. Chế độ cơ bản không hiểu câu dài như AI; "
             "có mạng lại hoặc sang ngày mới thì Bot trả lời như thường. Dấu hiệu nguy hiểm (khói, cháy, mùi khét) "
             "vẫn được hướng dẫn an toàn."},
    {"id": "bot-bubbles", "title": "Bong bóng gợi ý của Pinova Bot",
     "keywords": ["bong bóng", "gợi ý chủ động", "bot nhắc", "tắt gợi ý", "pinova bot nhắc"],
     "body": "Cạnh nút Pinova Bot đôi khi có bong bóng: mẹo trong ngày (tối đa một lần mỗi ngày), lời chào buổi sáng, "
             "và nhắc việc vừa xảy ra thật: một phiên sạc vừa kết thúc, cảnh báo của Giám sát sạc, mốc bảo dưỡng "
             "quá hạn hoặc sắp đến hạn. Bong bóng nhắc việc tối đa một lần mỗi 30 phút và 5 lần mỗi ngày, không hiện "
             "ở tab Sạc pin và mỗi việc chỉ nhắc một lần. Chạm bong bóng để mở đúng màn, bấm X để đóng. Tắt mẹo và "
             "lời chào ở Cài đặt → Pinova Bot."},
]


def fold(text: str) -> str:
    text = unicodedata.normalize("NFD", (text or "").lower()).replace("đ", "d")
    text = "".join(ch for ch in text if unicodedata.category(ch) != "Mn")
    return re.sub(r"[^a-z0-9%]+", " ", text).strip()


def _tokens(text: str) -> set[str]:
    return {token for token in fold(text).split() if len(token) > 1}


# A keyword hit scores 4 or more, a shared title word 0.6, a body word 0.15.
MIN_SCORE = 1.5
MIN_SHARE = 0.2


def export_builtin() -> dict:
    """QA 172 GĐ4: the built-in guide for Pinova Bot's basic mode on the
    phone (``app/assets/assistant/knowledge_vi.json``, written by
    ``web/scripts/export_bot_knowledge.py``; a test keeps the two equal).
    The admin's entries stay on the server. The bodies are read by people
    there: rules for the model belong in ``schemas.CORE_CHARTER_LAYER_TEXT``."""
    return {
        "note": "Generated by web/scripts/export_bot_knowledge.py from web/assistant/knowledge.py "
                "(QA 172 GĐ4). Do not edit by hand.",
        "minScore": MIN_SCORE,
        "minShare": MIN_SHARE,
        "entries": [{"id": entry["id"], "title": entry["title"], "keywords": list(entry.get("keywords") or []),
                     "body": entry["body"]} for entry in BUILTIN],
    }


class KnowledgeBase:
    COLLECTION = "assistantKnowledge"

    def __init__(self, db=None, *, ttl_seconds: float = 60):
        self.db = db
        self.ttl = ttl_seconds
        self._cache: tuple[float, list[dict]] | None = None
        self._lock = threading.Lock()

    def entries(self) -> list[dict]:
        with self._lock:
            if self._cache and time.monotonic() - self._cache[0] <= self.ttl:
                return self._cache[1]
        merged = {entry["id"]: dict(entry, source="builtin") for entry in BUILTIN}
        if self.db is not None:
            try:
                for snapshot in self.db.collection(self.COLLECTION).limit(200).stream():
                    data = snapshot.to_dict() or {}
                    if data.get("enabled") is False:
                        merged.pop(snapshot.id, None)
                        continue
                    if not data.get("title") or not data.get("body"):
                        continue
                    merged[snapshot.id] = {
                        "id": snapshot.id, "title": str(data["title"])[:120],
                        "keywords": [str(k)[:60] for k in (data.get("keywords") or [])][:20],
                        "body": str(data["body"])[:2000], "source": "admin",
                    }
            except Exception:
                pass  # built-in knowledge still answers
        values = list(merged.values())
        with self._lock:
            self._cache = (time.monotonic(), values)
        return values

    def admin_entries(self) -> list[dict]:
        """Every entry for the dashboard, including hidden ones."""
        merged = {entry["id"]: dict(entry, source="builtin", enabled=True) for entry in BUILTIN}
        if self.db is not None:
            for snapshot in self.db.collection(self.COLLECTION).limit(200).stream():
                data = snapshot.to_dict() or {}
                base = merged.get(snapshot.id, {})
                merged[snapshot.id] = {
                    "id": snapshot.id,
                    "title": str(data.get("title") or base.get("title") or "")[:120],
                    "keywords": [str(k)[:60] for k in (data.get("keywords") or base.get("keywords") or [])][:20],
                    "body": str(data.get("body") or base.get("body") or "")[:2000],
                    "source": "admin", "enabled": data.get("enabled") is not False,
                }
        return list(merged.values())

    def invalidate(self) -> None:
        with self._lock:
            self._cache = None

    def search(self, query: str, limit: int = 4) -> list[dict]:
        words = _tokens(query)
        folded = f" {fold(query)} "
        scored = []
        for entry in self.entries():
            score = 0.0
            for keyword in entry.get("keywords") or []:
                key = fold(keyword)
                if key and f" {key} " in folded:
                    score += 3 + len(key.split())
            score += 0.6 * len(words & _tokens(entry["title"]))
            score += 0.15 * len(words & _tokens(entry["body"]))
            if score > 0:
                scored.append((score, entry))
        if not scored:
            return []
        scored.sort(key=lambda item: -item[0])
        # QA 172: one word shared by chance ("bao" in "bảo dưỡng") is not a
        # match; keep only entries close to the best one.
        floor = max(MIN_SCORE, MIN_SHARE * scored[0][0])
        return [entry for score, entry in scored[:limit] if score >= floor]
