# Rà soát UI/UX Pinova trên máy thật — 22–23/11/2026 (QA 170)

Phạm vi: toàn bộ giao diện app bản 2.2.7+250 ở ba gói Free, Pro và Ultra, gồm bố cục, màu, câu chữ, chuyển động, trợ năng và hành trình của người dùng mới. Đây là bản đánh giá, chưa sửa dòng mã nào. Ảnh bằng chứng nằm ở `app/qa-evidence/qa170/` (thư mục này không đưa lên git); danh sách ảnh ở cuối file. Bổ sung chiều 23/11: thử TalkBack thật, mất mạng chủ động, giao diện máy quét và bộ lọc Lịch sử; các mục liên quan đã được cập nhật tại chỗ. Bổ sung cuối chiều 23/11: một phiên sạc thật (bật, mất mạng giữa lúc sạc, dừng), gói Ultra và gói Pro trên tài khoản mới, và đo lượng chữ từng trang. Bổ sung tối 23/11: rà mã app và máy chủ của từng tính năng (chín tiện ích, Tổng quan, Sạc pin, Lịch sử, Pinova Bot, Premium, Cài đặt) về logic, chức năng, cài đặt và tùy biến; chạy bộ test sẵn có; kiểm lại trên OnePlus những mục tài khoản test làm được. Kết quả ở R-47 đến R-71. Bổ sung đêm 23/11: chủ app trả lời ba câu hỏi (cờ cảnh báo đã bật; Thành tựu gói Free chỉ tính 30 ngày là ngoài ý muốn; giao đề xuất quy tắc sạc đầy), xem số thật của tài khoản chủ app trên OnePlus (Thói quen sạc, Giám sát sạc, Sạc đêm), và đọc thêm bộ điều khiển sạc.

**Cập nhật 29/11/2026:** báo cáo này giữ nguyên như lúc đánh giá bản 2.2.7+250. Trạng thái từng mục sau khi sửa (kiểm lại trên bản 2.2.26+269), các phát hiện mới và việc tiếp theo nằm ở `qa171-ke-hoach-2026-11-29.md`.

## Tóm tắt

Pinova có phần nhìn và độ chăm chút ở mức cao, và trung thực với số liệu (ghi rõ đâu là ước tính, sai số bao nhiêu). Điểm yếu lớn nhất là khoảng cách giữa hai trải nghiệm: chủ xe đã có dữ liệu thấy một app đầy đủ, còn người mới cài (nhất là người chưa có ổ Shelly) gặp nhiều màn trống, nhiều bước hướng dẫn và một tab Sạc pin bị khóa vì số pin giả.

Bốn lỗi nên sửa trước khi phát hành: Pinova Bot trả lời vỡ chữ (R-01), xe mới bị gán 100% pin (R-02), thẻ báo mất mạng che kín nút "Dừng sạc" khi đang sạc (R-41), và quyền học của AI bị tắt ngầm ở xe chưa có hồ sơ (R-47). Về logic của từng tính năng, phần tính toán được làm kỹ và có test; vấn đề nằm ở chỗ các tính năng nối với nhau: dùng chung một tài liệu lưu trữ (R-47, R-48), nói khác nhau về cùng một việc (R-52), tùy chọn không có tác dụng (R-49, R-55) và đồng bộ giữa các máy (R-51, R-58). Mục trợ năng R-03 ban đầu xếp mức cao; sau khi thử bằng TalkBack thật chiều 23/11, các nút đã thử đều kích hoạt được nên mục này hạ xuống trung bình.

| Hạng mục | Điểm /10 | Lý do ngắn |
|---|---|---|
| Nhận diện, độ hoàn thiện phần nhìn | 8,5 | Minh họa tự vẽ, kính tối nhất quán, Pinova Bot có cá tính |
| Chuyển động | 7 | Cuộn, sheet, đổi tab mượt ở 120 Hz; chuyển trang dồn vào 90 ms đầu, splash dài |
| Câu chữ | 7 | Trung thực, rõ; còn thuật ngữ kỹ thuật, một thứ nhiều tên, và hai tab sạc mở đầu bằng khoảng 100 tiếng giải thích |
| Nhất quán hệ thống thiết kế | 6,5 | Ba kiểu "đang chọn", bốn cách nhập % pin, màu vàng dùng nhiều nghĩa |
| Cấu trúc thông tin | 6 | Cài đặt lồng nhau, nút chính đặt sai việc ở vài màn |
| Trợ năng | 6 | TalkBack kích hoạt được các nút đã thử, tôn trọng Giảm chuyển động, chữ lớn không tràn; còn trang là một khối đọc, nút dưới 48 dp, bố cục vỡ ở chữ ×2 |
| Trải nghiệm người mới | 5 | 23 bước khảo sát và hướng dẫn, số giả, màn trống không dẫn đường |
| Luồng sạc (bật, theo dõi, dừng) | 8 | Hai bước xác nhận, thẻ tiến độ khi chờ, ổ được đọc lại sau mỗi lệnh, thẻ đang sạc rõ; trừ điểm vì nút Dừng bị che khi mất mạng |
| Màu theo gói | Ultra 8,5 · Free 6,5 · Pro 6 | Ultra khác hẳn; Pro là bản lạnh hơn của Free |
| Logic và dữ liệu của các tính năng | 6,5 | Mô hình tính có test và trung thực về sai số; trừ điểm vì quyền học bị tắt ngầm, xóa dữ liệu quá tay, tùy chọn không tác dụng, thông điệp mâu thuẫn giữa các tính năng |

**Bảy việc nên làm trước:**

1. Ép UTF-8 khi máy chủ đọc luồng trả lời của Gemini (R-01).
2. Khi có phiên sạc đang chạy, không để thẻ báo mất mạng che nút "Dừng sạc" (R-41).
3. Hồ sơ AI thiếu trường quyền học thì coi là bật, để lưu cài đặt Giám sát sạc hay lần sạc đầu không tắt việc học (R-47); hộp xóa dữ liệu AI nói đúng những gì mất (R-48).
4. Tab Sạc pin và Sạc đêm đọc cờ `hasBatteryData`; chưa có số thì mời nhập % pin thay cho con số 100% (R-02, R-07).
5. Một lượt trợ năng: tách các trang đang là một khối đọc, cho nút nguồn tiêu điểm riêng, nâng sáu nhóm nút dưới 48 dp, sửa 17 chỗ `Semantics` (R-03, R-06).
6. Rút đường vào của người mới, bớt chữ ở hai tab sạc và làm chế độ "chưa có ổ Shelly" (R-10, R-11, R-12, R-45).
7. Thêm chữ tiến độ cho các lần chờ dài và tìm nguyên nhân phía máy chủ (R-04).

## Phạm vi và cách làm

| | Xiaomi 17 Ultra | OnePlus 9 Pro (LE2125) |
|---|---|---|
| Android | 16 | 14 |
| Màn hình | 1200×2608, 400×869 dp, 120 Hz | 1080×2412, 360×804 dp, 60 Hz (máy đang bật tiết kiệm pin) |
| Tài khoản | Của chủ app: Ultra, VinFast Feliz 2025, có ổ Shelly, có dữ liệu thật. Cuối đợt: tài khoản test đầu (Ultra) và tài khoản test thứ hai `pinova.qa.pro.20261123@example.com` (Pro) | Tài khoản test mới `pinova.qa.20261122@example.com`: VinFast Feliz S, không ổ Shelly, Free → Pro → Ultra |
| Đã xem | Ultra đầy đủ; chuyển động 120 khung/giây; cỡ chữ ×1,3 và ×2; Giảm chuyển động; TalkBack; mất mạng; một phiên sạc thật; Ultra và Pro trên tài khoản mới | Cài mới, màn Bắt đầu, đăng ký, khảo sát, hướng dẫn; Free đầy đủ; Pro 14 màn; nhập mã hai gói; màn chúc mừng; tối 23/11: kiểm lại các phát hiện từ mã ở Lộ trình, Giám sát sạc, AI cá nhân, Sạc đêm và ba kiểu Tổng quan |
| Giới hạn | Tài khoản chủ app: chỉ xem, trừ một phiên sạc thử 5 phút được chủ app cho phép (chỉ cắm bộ sạc, không nối xe) | Không quay được màn hình, chỉ soi khoảng 5 khung/giây |

- **Khối lượng:** hơn 120 lượt màn và sheet (nhiều màn được xem ở hai hoặc ba gói), cộng 4 cảnh màn Bắt đầu, 9 bước khảo sát và 5 lượt hướng dẫn màn hình.
- **Công cụ:** ảnh chụp màn hình; `uiautomator dump` để lấy nhãn trợ năng và kích thước vùng chạm; quay màn hình 120 khung/giây rồi đo khoảng cách giữa các khung; đọc mã ở `app/lib` và `web/`; hai đoạn tái hiện cục bộ (R-01, R-47); chạy `flutter analyze`, `flutter test` và `pytest` trên mã hiện tại (R-59).
- **Bản build cho OnePlus:** `flutter build apk --profile --no-pub --target-platform android-arm64 --dart-define=APP_API_BASE_URL=<API production>`, 103.612.328 byte, SHA-256 `36206fb5…70def406`.
- **Mức chắc chắn ghi trong bảng:** "Máy" là thấy trên điện thoại; "Mã" là đọc được trong mã nguồn; "Đo" là số đo; "Giả thuyết" là chưa kiểm được.

## Điểm mạnh

- **Nhận diện riêng, tự vẽ:** 4 cảnh màn Bắt đầu, minh họa các màn trống, ô số ODO kiểu đồng hồ cơ, huy chương thành tựu, hình xem trước các kiểu giao diện (Ảnh 07, 23).
- **Pinova Bot có cá tính và dùng nhất quán:** cùng một khuôn mặt ở khảo sát, hướng dẫn, nút nổi, thẻ mất kết nối; biểu cảm đổi theo ngữ cảnh.
- **Trung thực với số liệu:** "ước tính", khoảng sai số ("12–18% tùy đường"), "Chưa cung cấp", "thiếu một phần số đo", "kết luận còn yếu".
- **An toàn sạc được thiết kế kỹ:** sheet xác nhận hai bước (tích ô xác nhận số pin rồi mới vuốt), thanh vuốt bị khóa nói rõ vì sao, giờ tự ngắt nêu rõ, "Hủy" luôn có; màn Giao diện còn có thanh "Vuốt để thử (không bật sạc)" (Ảnh 18, 23).
- **Minh bạch về dữ liệu:** màn "Pinova Bot đang nhớ gì" liệt kê từng điều đã nhớ kèm nút xóa; câu "An toàn luôn miễn phí ở mọi gói" trên trang Premium; quyền tắt học và xóa dữ liệu mở cho mọi gói.
- **Trợ giúp tự chẩn đoán:** từng mục có trạng thái, nút sửa tại chỗ, kết quả được đính kèm vào phiếu hỗ trợ (Ảnh 13).
- **Lịch sử sạc và chi tiết phiên giàu thông tin:** thẻ phiên có thanh khoảng %, điểm phiên, các giai đoạn, biểu đồ (Ảnh 28).
- **Màu trạng thái có kỷ luật ở phần lớn màn:** xanh ngọc cho đã xác minh, vàng cho cần chú ý, hồng cho lỗi và quá hạn.
- **Cuộn, sheet và đổi tab mượt:** 116–121 khung/giây trên màn 120 Hz, không khung nào quá 17 ms ở Tổng quan, các sheet và lúc đổi tab.
- **Màn chúc mừng đổi gói** là khoảnh khắc chuyển động hay nhất: vòng sáng bung, huy chương đáp, tên gói lau vào, quyền lợi điểm danh, có lối bỏ qua (Ảnh 15). Trên Xiaomi giây đầu của màn này còn giật (R-46).
- **Chữ lớn được tính tới:** ở cỡ chữ ×2 lưới Tiện ích tự về một cột, ba ô thao tác nhanh thành ba hàng, không có chữ tràn khung (Ảnh 20, 22).
- **Tôn trọng Giảm chuyển động:** đổi tab, mở trang và mở sheet đều cắt tức thì.
- **Tùy biến nhiều và có hình xem trước:** 4 kiểu Tổng quan, 4 kiểu tab Sạc, 3 kiểu xác nhận bật sạc; cài đặt Bot có câu ví dụ cho từng giọng trả lời.
- **Bộ chọn giờ tự làm** đúng phong cách và có nhãn trợ năng cho từng bánh xe ("17, Giờ", "35, Phút").
- **Mất mạng được xử lý tốt:** dữ liệu giữ nguyên kèm giờ cập nhật, nút bật sạc bị khóa, có mạng lại thì tự nối trong vòng khoảng 20 giây; Pinova Bot vẫn trả lời ở chế độ cơ bản trên máy (Ảnh 34, 36). Ngoại lệ là R-41.
- **Luồng sạc chạy đúng và nói rõ mình đang làm gì:** từ lúc vuốt tới lúc thẻ đang sạc hiện mất khoảng 9 giây; dừng sạc mất khoảng 6 đến 11 giây. Trong lúc chờ có thẻ tiến độ ba bước kèm thời gian thường gặp ("3 giây · thường 10–20 giây"), nên người dùng không phải đoán (Ảnh 45). Thẻ đang sạc có vòng xanh ngọc, đồng hồ đếm ngược, giờ ổ tự ngắt, bốn số đo và nhiệt độ ổ (Ảnh 37); sheet Dừng rõ và không bắt nhập lý do (Ảnh 40). Thông báo trên máy nói đúng "Xe chưa nhận điện" khi chỉ cắm bộ sạc.
- **Phiên sạc rác tự ẩn:** phiên thử 5 phút, 0 Wh không làm bẩn Lịch sử hay tổng kết tháng.
- **Lộ trình xử lý đúng khi chưa có số pin:** hiện "Chưa có mức pin, chạm để nhập" thay vì một con số giả; đây là mẫu nên dùng cho tab Sạc (R-02).
- **Sạc đêm có màn trống đúng kiểu:** khi chưa có ổ, trang nói rõ cần ổ Shelly và có nút "Thiết lập ổ Shelly" ngay tại chỗ.

## Vấn đề tìm thấy

### Bảng tổng

Bảng có 71 mục: 4 cao, 30 trung bình, 36 thấp, 1 đã loại. Bốn mục mức Cao là R-01, R-02, R-41 và R-47 (bảng xếp theo thứ tự phát hiện). R-47 đến R-71 là kết quả đợt rà mã tối và đêm 23/11; cột Căn cứ ghi rõ mục nào đã thấy trên máy.

| Mã | Mức | Nhóm | Vấn đề | Căn cứ | Ảnh |
|---|---|---|---|---|---|
| R-01 | Cao | Lỗi | Pinova Bot trả lời vỡ chữ, lộ cả dòng "GỢI Ý:" | Máy (2/2 lần) + tái hiện cục bộ | 02 |
| R-02 | Cao | Lỗi | Xe chưa nhập % pin hiện "100%, pin đã đầy" ở tab Sạc pin | Máy + mã | 03, 09 |
| R-03 | Trung bình | Trợ năng | Trang là một khối đọc, nút nguồn không có tiêu điểm riêng; 17 chỗ nút không khai hành động bấm (TalkBack vẫn kích hoạt được 4/4 nút đã thử) | Dump + mã + TalkBack thật | |
| R-04 | Trung bình | Hiệu năng | Chờ 7 đến 16 giây chỉ có vòng xoay | Máy | |
| R-05 | Trung bình | Lỗi vẽ | Vòng chọn % có vệt nối màu ở vị trí 3 giờ | Máy + mã | 04 |
| R-06 | Trung bình | Trợ năng | Sáu nhóm nút có vùng chạm dưới 48 dp | Dump | |
| R-07 | Trung bình | Dữ liệu | Số giả khi chưa có dữ liệu (00000 km, 0 km, chấm đỏ đầu thanh pin) | Máy | 05, 12 |
| R-08 | Trung bình | Trợ năng | Cỡ chữ ×2: vòng Sức khỏe pin vỡ, nhãn bị cắt mất nghĩa, vài chữ không phóng theo | Máy | 20, 21, 22, 33 |
| R-09 | Trung bình | Bố cục | Nút Pinova Bot nổi đè lên chữ và nút bấm | Máy | 20, 33 |
| R-10 | Trung bình | Người mới | 9 bước khảo sát và 14 bước hướng dẫn; hướng dẫn không chỉ việc cần làm | Máy | 06, 08 |
| R-11 | Trung bình | Người mới | Tổng quan lần đầu có ba lời mời ngang hàng; "Sạc ngay" là nút chính khi chưa có ổ | Máy | 05 |
| R-12 | Trung bình | Người mới | Chưa có ổ Shelly: màn trống không nói rõ, mời làm việc không làm được | Máy | 10, 11 |
| R-13 | Trung bình | Lỗi | Chạm vào vùng quanh viên gói trên thẻ hồ sơ ở Cài đặt mở trang Premium | Máy + mã | 31 |
| R-14 | Trung bình | Lỗi | "Đang bật sạc…" hiện trước khi người dùng xác nhận | Máy + mã | 19 |
| R-15 | Trung bình | Premium | Nút chính không theo gói đang chọn; gói đang dùng vẫn ghi "Nhập mã để kích hoạt" | Máy + mã | 14, 32 |
| R-16 | Trung bình | Màu | Free và Pro khó phân biệt; Free không có màu cho trạng thái bật | Máy + mã màu | 01, 11, 30 |
| R-17 | Trung bình | Chuyển động | Chuyển trang dồn chuyển động vào 90 ms đầu, đúng lúc rớt khung | Đo + mã | 17 |
| R-18 | Trung bình | Dữ liệu | Thành tựu: ngày mở khóa theo từng máy, chúc mừng bật lại trên máy thứ hai | Máy + mã | |
| R-19 | Trung bình | Khảo sát | Câu của Bot quay về "Hãy chọn một mẫu xe"; "Để sau" chạy hai kiểu; danh sách xe không tìm được | Máy + mã | 06 |
| R-20 | Trung bình | Cấu trúc | Cài đặt lồng nhau; Giao diện nằm sâu ba tầng | Máy | |
| R-21 | Thấp | Lỗi vẽ | Màn chúc mừng đổi gói lộ nội dung phía sau | Máy + mã | 15 |
| R-22 | Thấp | Lỗi vẽ | Sheet chọn xe vẽ hai thanh nắm | Máy + mã | 29 |
| R-23 | Thấp | Bố cục | Các chỗ vỡ bố cục nhỏ (9 chỗ, liệt kê bên dưới) | Máy | 05, 11, 28 |
| R-24 | Thấp | Câu chữ | Câu sai thực tế, thuật ngữ kỹ thuật, một thứ nhiều tên, đơn vị không thống nhất | Máy + mã | |
| R-25 | Thấp | Màu | Ổ Shelly đã kết nối: viên trạng thái màu gói thay vì xanh ngọc; nút ngắt kết nối sát nút chính | Máy | 24 |
| R-26 | Thấp | Thông báo | Mọi mục cùng một icon; nội dung lặp tiêu đề | Máy + mã | |
| R-27 | Thấp | Cấu trúc | Sức khỏe pin: nút chính dẫn sang màn khác; "Làm bài kiểm tra pin" nhảy thẳng sang tab Sạc | Máy + mã | |
| R-28 | Thấp | Câu chữ | AI cá nhân: quá nhiều số kỹ thuật ở chế độ thường | Máy | 25 |
| R-29 | Thấp | Bố cục | Lộ trình: kết quả nằm dưới 8 điều khiển; mất tên trang khi cuộn | Máy | 26 |
| R-30 | Thấp | Câu chữ | Giám sát sạc: "chưa đủ lần sạc" trên xe đã sạc nhiều; biểu đồ điểm không nhãn | Máy | 27 |
| R-31 | Thấp | Nhất quán | Bốn cách nhập cùng một số % pin | Máy | |
| R-32 | Thấp | An toàn | Theo giờ cho sạc gần 7 giờ khi pin đang 100% mà không hỏi lại | Máy | 18 |
| R-33 | Thấp | Người mới | Trợ giúp báo "Có 1 lỗi cần xử lý và 3 mục nên xem" trên app vừa cài | Máy | 13 |
| R-34 | Thấp | Hiệu năng | Splash dài; mở lần đầu có hơn 1 giây màn đen | Đo | 16 |
| R-35 | Thấp | Trợ năng | Chữ phụ `dim` dưới 4,5:1 ở vùng nền sáng nhất của thẻ | Đo trên ảnh | |
| R-36 | Thấp | Màu | Màu vàng dùng ngoài nghĩa cảnh báo; hai kiểu thẻ cho "chưa đủ dữ liệu"; ba kiểu "đang chọn" | Máy | 14, 30 |
| R-37 | Thấp | Câu chữ | Cài đặt Bot và màn bộ nhớ gọi cùng một công tắc bằng hai tên, đếm lượt hai cách | Máy | |
| R-38 | Đã loại | | Ô email biến "ex" thành "ẽ": do gõ qua adb, không phải lỗi app | Mã | |
| R-39 | Thấp | Nhất quán | Bộ lọc Lịch sử: hai chiều lọc chung một dãy chip; "Tất cả" vẫn sáng khi đang lọc theo kết quả | Máy | |
| R-40 | Thấp | Mất mạng | Viên "Ngoại tuyến" đè nút "Chụp ảnh" ở máy quét; thẻ mất kết nối lặp một ý; Pinova Bot không báo đang ở chế độ cơ bản | Máy | 34, 35, 36 |
| R-41 | Cao | An toàn | Đang sạc mà mất mạng: thẻ "Mất kết nối Internet" che kín nút "Dừng sạc"; chạm vào chỗ nút Dừng mở Cài đặt mạng của máy | Máy + dump + mã | 38 |
| R-42 | Trung bình | Lỗi | Tổng quan lúc đang sạc: thẻ xe vẫn ghi "Sạc ngay" và "cập nhật 5 ngày trước" (thấy ở phiên không nối xe) | Máy + mã | 39 |
| R-43 | Thấp | Bố cục | Theo giờ: nút − lùi được xuống dưới mức tối thiểu rồi mới báo lỗi; thời lượng mặc định 6 giờ 43 phút khi pin 100% | Máy | |
| R-44 | Thấp | Câu chữ | Chữ và số lúc sạc: "0.0 A" cạnh "0.04 A", từ "relay", viên "ĐANG SẠC · 00:17", "ĐANG SẠC 100%" khi xe chưa nhận điện, giờ "cập nhật lúc" cũ | Máy | 37, 38, 39 |
| R-45 | Trung bình | Nội dung | Lượng chữ: hai tab sạc mở đầu bằng khoảng 100 từ; AI cá nhân 130 đến 212 từ; năm con số "cần bao nhiêu lần sạc" khác nhau | Đo từ dump | |
| R-46 | Trung bình | Chuyển động | Màn chúc mừng đổi gói giật ở giây đầu (14 khung trong một giây trên Xiaomi); sau đó chỉ chạy 60 khung/giây trên máy 120 Hz | Đo (một lần) | 41 |
| R-47 | Cao | Lỗi | Xe chưa có hồ sơ AI: lưu một cài đặt Giám sát sạc, hoặc lần sạc đầu qua ổ, làm tắt "Cho phép AI học"; AI cá nhân và Sức khỏe pin không bao giờ có dữ liệu | Máy + mã + tái hiện cục bộ | 48 |
| R-48 | Trung bình | Dữ liệu | "Xóa model & dữ liệu cá nhân" xóa cả mốc Sức khỏe pin, mốc và cài đặt cảnh báo của Giám sát sạc; hộp xác nhận không nói | Máy + mã | 49 |
| R-49 | Thấp | Lỗi | Lộ trình: chọn thời tiết "Nóng" không đổi kết quả | Máy + mã | 46 |
| R-50 | Trung bình | Lỗi | Lộ trình, "Đã đến nơi": chuyến bị máy chủ loại vẫn báo "đã được lưu trước đó" và "AI sẽ học" | Mã | |
| R-51 | Trung bình | Dữ liệu | Thành tựu ở gói Free: tiến độ chỉ tính 30 ngày gần nhất và lùi dần (chủ app xác nhận ngoài ý muốn) | Mã | |
| R-52 | Trung bình | Nhất quán | Bốn nơi nói bốn điều về sạc đầy; Thói quen sạc khen và trừ điểm ngược với điều làm dự đoán và Sức khỏe pin chính xác | Mã + máy (số thật) | 52 |
| R-53 | Trung bình | Thông báo | Nhắc "Đến giờ sạc xe" của Thói quen sạc không tắt được trong app; đăng xuất không hủy các nhắc đã hẹn trên máy | Mã | |
| R-54 | Trung bình | Sạc đêm | Đêm không đủ giờ: dòng ước tính ghi giờ bật đã qua, vuốt "hẹn" thì ổ bật ngay; "Nhắc lúc 21 giờ" không phải thông báo | Máy (dòng ước tính, câu chữ) + mã (bật ngay) | 49, 51 |
| R-55 | Thấp | Giám sát sạc | Trong 10 lần sạc đầu, thẻ "Cài đặt cảnh báo" chỉnh được dù cảnh báo chưa gửi; "Tôi đã thêm pin" chỉ đặt lại mốc của Giám sát sạc | Máy + mã | 52 |
| R-56 | Thấp | Nhất quán | Tắt "Cho phép AI học": Sức khỏe pin và Giám sát sạc đứng yên mà không nói vì sao | Mã | |
| R-57 | Trung bình | Bảo dưỡng | "Lịch chuẩn VinFast" lấy từ sổ tay Feliz S, áp cho mọi dòng xe và mọi hãng | Mã | |
| R-58 | Trung bình | Tùy biến | Tùy chỉnh Tổng quan: máy mới đăng nhập ghi đè bố cục đã lưu bằng mặc định | Mã (chưa thử hai máy) | |
| R-59 | Trung bình | Chất lượng | Hai test tự động đang lỗi ở mã hiện tại (viền chọn màu xe dùng xanh ngọc; ảnh xe Feliz) | Chạy test | |
| R-60 | Thấp | Dữ liệu | Thông số xe: Sửa rồi Lưu biến ODO chưa có thành "0 km đã biết"; năm xe mặc định 2024 | Mã | |
| R-61 | Thấp | Tùy biến | Kiểu Tổng quan "Đồng hồ xe" và "Gọn": không nút Sạc, không báo đang sạc; "SOH" là số tự nhập, khác thẻ Sức khỏe pin | Máy + mã | 50 |
| R-62 | Thấp | Dữ liệu | Sức khỏe pin: số cũ không được báo ở chế độ thường; "Làm bài kiểm tra pin" không kiểm điều kiện | Mã | |
| R-63 | Thấp | Lộ trình | Quãng ngắn hiện "0% · 0–0% tùy đường"; "Hủy ghi" không hỏi lại; đã có tuyến thì không nhập km được; trên 1 000 km không báo lỗi | Máy + mã | 47 |
| R-64 | Thấp | Thói quen sạc | Giờ thức dậy gửi sang Sạc đêm lùi gần một giờ khi phút từ 56 đến 59; trừ điểm nhưng ghi "vẫn ổn"; ba nghĩa của "đêm" | Mã | |
| R-65 | Thấp | Bảo dưỡng | ODO nhập lúc "đã làm" không cập nhật ODO xe; không tạo được mốc chỉ theo ngày; danh sách cắt ở 300 mốc; máy thứ hai nhắc lại | Mã | |
| R-66 | Thấp | Giám sát sạc | Mỗi lần chạm khóa mọi công tắc trong lúc lưu; giờ yên lặng trùng nhau không báo; hai nút "học lại" hiện khi chưa học gì | Mã + máy | |
| R-67 | Thấp | Thành tựu | km và CO₂ tính bằng hệ số cố định, không ghi là ước tính; chỉ đồng bộ 500 phiên gần nhất | Mã | |
| R-68 | Thấp | Cài đặt | Nhiều lựa chọn lưu theo máy chứ không theo tài khoản, trong khi màn Giao diện ghi "Lưu theo tài khoản" | Mã | |
| R-69 | Thấp | Sạc đêm | Trang không tự cập nhật và không kéo để tải lại; lỗi tải kế hoạch hiện như chưa hẹn; worker không bọc từng kế hoạch | Mã | |
| R-70 | Thấp | Cấu trúc | Màn "Giám sát pin" cũ chỉ vào được qua Pinova Bot | Mã | |
| R-71 | Thấp | Câu chữ | Theo giờ: lỗi bật không rõ loại hiện câu tiếng Anh và app không đọc lại ổ ngay | Mã | |

### Chi tiết R-01 đến R-03

#### R-01 — Pinova Bot trả lời vỡ chữ

- **Người dùng thấy:** hỏi "Mẹo đi xe tiết kiệm pin", sau 5 đến 8 giây "Đang suy nghĩ" câu trả lời hiện dạng "Trong phá»., báº¡n nÃªn dÃ¹ng cháº¿ Ä.á». Eco…", kèm dòng "Gá»¢I Ã.: … | … | …" lẽ ra phải được tách thành nút gợi ý (Ảnh 02).
- **Lặp lại:** 2/2 lần hỏi, trên hai tài khoản và hai máy (OnePlus 02:34 và Xiaomi 10:02 ngày 23/11).
- **Căn cứ:** app giải mã đúng (`app/lib/features/ai/services/assistant_api.dart:291–293`). Máy chủ đọc luồng bằng `response.iter_lines(decode_unicode=True)` (`web/assistant/gemini.py:118`). Tái hiện cô lập trên máy tính với đúng `requests==2.32.5` mà `web/requirements-api.txt` ghim: luồng `text/event-stream` không khai charset bị đọc theo ISO-8859-1 và ra đúng dạng chữ vỡ đã thấy; chuỗi "GỢI Ý:" không còn khớp nên `split_follow_ups` không tách được (`web/assistant/prompt_assembler.py:48, 73–78`). Relay tự viết cũng gửi header không charset (`web/gemini_relay/relay.py:98`). Dòng đọc này vào mã từ commit `71b4860` (17/11, QA 164).
- **Chưa kiểm:** header thật mà relay production trả về.
- **Đề xuất:** đặt `response.encoding = "utf-8"` ngay trước vòng `iter_lines`; cách này không phụ thuộc header. Thêm test dùng phản hồi giả có chữ tiếng Việt và dòng "GỢI Ý:".

#### R-02 — Xe chưa nhập % pin hiện "100%, pin đã đầy" ở tab Sạc pin

- **Người dùng thấy:** tài khoản mới, Tổng quan ghi "— %", nhưng tab Sạc AI hiện vòng "100% · PIN HIỆN TẠI", viên "Pin đã đầy", ba mức 80/90/100% và nút "DỰ ĐOÁN THỜI GIAN SẠC" đều bị khóa. Tab Theo giờ ghi "Pin đầy khoảng 01:37", đúng giờ lúc đó (Ảnh 03, 09).
- **Hệ quả:** người mới mở tab Sạc pin lần đầu gặp đường cụt, và không bao giờ tới được chỗ giới thiệu "Sạc đến % tự ngắt (Pro)" vì nút đó chỉ hiện sau khi có dự đoán.
- **Căn cứ:** model mặc định 100 khi chưa có số đọc (`app/lib/data/models/vehicle_model.dart:55, 197–199, 260`); tab Sạc truyền `currentSoc: value.currentBattery.toDouble()` mà không kiểm cờ `hasBatteryData` (`app/lib/features/charge/charge_screen.dart:107–119`). Tổng quan có kiểm cờ nên hiện đúng.
- **Không phụ thuộc gói hay máy:** tài khoản mới gói Ultra trên Xiaomi (cuối chiều 23/11) vẫn thấy vòng 100% và các nút bị khóa (Ảnh 43); gói Pro đã thấy trên OnePlus. Số giả còn vào Sạc đêm: "Pin đang 100%, đã gần mức sạc đêm 85%… đêm nay chưa cần sạc."
- **Mẫu đúng đã có trong app:** Lộ trình hiện "Chưa có mức pin, chạm để nhập" khi chưa có số.
- **Đề xuất:** khi `hasBatteryData` là false, tab Sạc và Sạc đêm hiện lời mời nhập % pin (dùng lại `LuxeFirstReadingPrompt` của Tổng quan, hoặc cách của Lộ trình) thay cho con số 100%; không tính "pin đầy khoảng" khi chưa có số.

#### R-03 — Trang là một khối đọc; nút không khai hành động bấm (đã thử TalkBack, mức Trung bình)

- **Thấy trong cây trợ năng:** các nút sau có vai trò "nút" nhưng không bấm được (`clickable=false`): ba đoạn Sạc AI / Theo giờ / Lịch sử, nút − và + 15 phút, nút chọn giờ ngắt, nút tháng trước, nút xuất báo cáo, ba nút đầu sheet Pinova Bot, nút Hữu ích / Chưa hữu ích, băng gói ở Cài đặt, các ô huy hiệu ở Thành tựu.
- **Căn cứ trong mã:** 17 chỗ viết `Semantics(button: true, label: …, excludeSemantics: true, child: <widget bấm được>)` mà không có `onTap` riêng. `excludeSemantics` bỏ toàn bộ ngữ nghĩa của phần bên trong, kể cả hành động chạm:
  - `core/widgets/luxe_connection_notice.dart:419`, `core/widgets/offline_dock.dart:404`
  - `features/achievements/achievements_screen.dart:627`
  - `features/ai/assistant_sheet.dart:2324`
  - `features/ai/widgets/ai_charge_button.dart:71`, `charge_edit_controls.dart:24`, `chat_message_bubble.dart:559`, `history_luxe_widgets.dart:661` và `:1080`, `timed_charging_section_v2.dart:339`
  - `features/charge/charge_section_switcher.dart:117`
  - `features/maintenance/widgets/maintenance_complete_sheet.dart:182`, `vinfast_schedule_sheet.dart:257` và `:356`
  - `features/premium/plan_tag.dart:40`, `premium_banner.dart:33`
  - `features/settings/appearance_screen.dart:275`
- **Căn cứ phía Flutter (bản SDK dùng để build):** `SemanticsOwner.performAction` không làm gì khi nút không có trình xử lý; lớp `AccessibilityBridge` của Android chỉ đánh dấu bấm được khi nút có hành động TAP.
- **Thẻ "NGẮT LÚC" ở Theo giờ** (478 dp) là một nút bấm duy nhất gộp cả hướng dẫn, ghi chú an toàn và nhãn nút nguồn; nút nguồn không có nút riêng trong cây.
- **Ba trang là một khối đọc:** Sức khỏe pin, Thói quen sạc, Giám sát sạc dựng `ListView` chỉ có một phần tử (`battery_health_screen.dart:689`, `charge_habits_screen.dart:165`, `charge_monitor_screen.dart:197`), nên mọi chữ rời gộp thành một nút đọc từ đầu tới cuối trang.
- **Đã thử TalkBack thật (Xiaomi, chiều 23/11):** đặt tiêu điểm bằng một lần chạm, kích hoạt bằng phím tắt Alt+Enter của TalkBack. Cách này đổi được tab trên một nút bình thường, nên dùng được để so sánh.

  | Nút không khai hành động bấm | Tiêu điểm riêng | Kích hoạt |
  |---|---|---|
  | Đoạn "Theo giờ" | Có | Chuyển sang Theo giờ |
  | Nút − 15 phút | Có | Giờ ngắt 22:00 thành 21:45 |
  | Nút giờ ngắt | Có | Mở bộ chọn giờ |
  | "Tháng trước" | Có | Tháng 11 thành Tháng 10 |

- **Kết luận cho phần nút:** TalkBack kích hoạt được cả 4 nút đã thử, nên mức hạ từ Cao xuống Trung bình. Dự đoán trước đó ("chạm đúp không chạy") là sai với đường kích hoạt này.
- **Vẫn là lỗi, đã thấy trên máy:** ở Thói quen sạc, chạm vào giữa trang thì tiêu điểm bao cả trang, tức cả trang là một mục đọc. Ở Theo giờ, chạm vào nút nguồn thì tiêu điểm là cả thẻ 478 dp; nút nguồn không có tiêu điểm riêng.
- **Chưa kiểm:** chạm đúp bằng ngón tay thật (chạm đúp giả lập qua adb không được TalkBack nhận, kể cả trên nút bình thường); Switch Access và Voice Access, hai công cụ dựa vào cờ "bấm được" để lập danh sách nút; Sức khỏe pin và Giám sát sạc mới có căn cứ trong mã.
- **Đề xuất:** đưa `onTap` vào chính `Semantics` (7 chỗ khác trong app đã làm đúng cách này) hoặc bỏ `excludeSemantics`; tách ba trang thành nhiều phần tử danh sách; nút nguồn có nút ngữ nghĩa riêng. Sau đó chạy một lượt TalkBack.

### Chi tiết R-04 đến R-20

#### R-04 — Chờ 7 đến 16 giây chỉ có vòng xoay

- **Đo được:** "Hoàn tất" khảo sát hơn 7,4 giây; "Kích hoạt miễn phí" gói Pro hơn 8,4 giây, gói Ultra khoảng 16,5 giây. Trên Xiaomi (Wi-Fi, tài khoản test thứ hai): đăng ký khoảng 12 giây, "Hoàn tất" khảo sát 14 đến 16 giây, kích hoạt Pro 5 đến 10 giây. Trong lúc chờ không có chữ tiến độ. `/api/ready` gọi từ máy tính thường 0,3–0,4 giây, có một lần 15,9 giây.
- **Chưa kiểm:** nguyên nhân phía máy chủ. Mỗi request đã ghi một dòng `[access]` có số ms vào Log Analytics, nên tra được thời gian của `POST /api/mobile/onboarding/commit` và các endpoint đơn hàng.
- **Đề xuất:** sau 2 giây đổi chữ theo việc đang làm ("Đang lưu xe", "Đang kích hoạt gói"); tìm đoạn chậm trong log. Luồng bật và dừng sạc đã có sẵn thẻ tiến độ ba bước kèm thời gian thường gặp (Ảnh 45); dùng lại mẫu đó ở đây.

#### R-05 — Vòng chọn % có vệt nối màu

- **Người dùng thấy:** ở vị trí 3 giờ, cung đổi đột ngột từ sáng sang tối (Ảnh 04).
- **Căn cứ:** `ui.Gradient.sweep(…, TileMode.clamp, _start, _start + sweep)` với `_start = 0,75π`; khi cung đi qua 83,3% thì góc cuối vượt 2π và phần sau bị kẹp về màu đầu (`app/lib/features/ai/widgets/luxe_soc_dial.dart:776–846`). Xảy ra khi pin trên 83% hoặc mục tiêu là 90% hay 100%.
- **Đề xuất:** xoay gradient bằng ma trận để góc bắt đầu từ 0.

#### R-06 — Vùng chạm dưới 48 dp

| Nút | Kích thước đo | Ghi chú |
|---|---|---|
| Thanh Sạc AI / Theo giờ / Lịch sử | cao 44 dp | `minHeight: 44` ở `charge_section_switcher.dart:128` |
| Tháng trước / Tháng sau (Lịch sử) | 38×38 dp | |
| "Xe này / Tất cả xe" (Lịch sử) | cao 34 dp | |
| Chip lọc ở Bảo dưỡng | cao 40 dp | |
| Nút xuất lịch sử | 44×44 dp | |
| "Tìm và kết nối Shelly" | cao 46 dp | |

Số đo đã loại các nút bị cắt ở mép vùng cuộn. Chip lọc ở Lịch sử sạc đạt 48 dp.

#### R-07 — Số giả khi chưa có dữ liệu

- Bảo dưỡng hiện "0 0 0 0 0 km" khi chưa có ODO, kèm dòng nhắc nhưng không có nút nhập (Ảnh 12).
- Xe của tôi hiện "0 km" dù khảo sát ghi "Chưa cung cấp".
- Thanh pin ở Tổng quan có chấm đỏ ở đầu thanh khi chưa có số, trông như pin 0% (Ảnh 05).
- **Đề xuất:** dùng "—" cho mọi số chưa có, và đặt nút nhập ngay cạnh.

#### R-08 — Cỡ chữ ×2

- **Vỡ bố cục:** vòng Sức khỏe pin ở Tổng quan: số "100" tràn ra ngoài vòng, ký hiệu "%" đè lên nét vòng (Ảnh 20).
- **Nhãn bị cắt mất nghĩa:** "kWh 7 n…", "kWh mỗi…" ở thẻ 7 ngày; "VinFast Fel…" ở Cài đặt; dòng trạng thái ổ "… · 230 V · 0.…" ở tab Sạc (Ảnh 20, 21, 33).
- **Chữ không phóng theo:** viên chọn xe trên thanh trên, "115 km" và dải ước tính trong thẻ xe, "25 giờ 17 phút" ở Lịch sử, nhãn trục biểu đồ.
- **Tab Sạc AI:** hướng dẫn và cảnh báo chiếm hết màn đầu, vòng chọn % bị đẩy xuống dưới (Ảnh 21).
- Ở cỡ ×1,3 mọi thứ còn vừa, trừ nút Bot nổi che chữ ô "Giám sát sạc".

#### R-09 — Nút Pinova Bot nổi đè nội dung

- Thấy đè lên: mép ô "Giám sát sạc" ở Tổng quan (che chữ ở cỡ ×1,3), nút "Sạc ngay" và mũi tên thẻ hồ sơ (cỡ ×2), mũi tên các hàng ở Cài đặt, cuối dòng ghi chú ở Theo giờ, thẻ phiên ở Lịch sử, mép ô ở Tiện ích.
- **Đề xuất:** chừa lề phải cho nút, hoặc đưa nút vào thanh trên.

#### R-10 — Người mới: quá nhiều bước, hướng dẫn chưa đúng việc

- **Số bước:** 9 bước khảo sát, rồi hướng dẫn Tổng quan 4 bước ngay sau đó. Lần đầu vào Sạc pin thêm 3 bước, Lịch sử 3, Cài đặt 2, Pinova Bot 2; các lượt này cách nhau ít nhất 10 phút (`core/services/screen_tour.dart:67`). Tổng cộng 9 bước khảo sát và 14 bước hướng dẫn.
- **Nội dung:** hướng dẫn giới thiệu từng tab ("Mở tab này để xem trạng thái bộ sạc…") thay vì chỉ vào việc đầu tiên phải làm là nhập % pin.
- **Che vùng đang chỉ:** ở bước 2 của Sạc pin, tấm hướng dẫn che nửa dưới của chính thẻ đang được khoanh (Ảnh 08).
- **Để trang ở vị trí đã cuộn:** sau hướng dẫn Sạc pin, thẻ trạng thái ổ nằm ngoài màn hình (nhiều khả năng do hướng dẫn cuộn tới nút dự đoán rồi để nguyên). Lặp lại ở Cài đặt: sau hướng dẫn 2 bước, trang dừng ở mục Trợ giúp, băng Premium nằm ngoài màn hình.
- **Không thống nhất:** ô "Không tự mở lại" chỉ có ở hướng dẫn Tổng quan.
- **Mở lại trên máy khác:** đăng nhập cùng tài khoản trên máy thứ hai thì các lượt hướng dẫn chạy lại từ đầu, trong khi thẻ chào của Pinova Bot thì không hiện lại (hai kiểu ghi nhớ "đã xem" khác nhau).
- **Khảo sát hỏi sai thứ:** hỏi ngày sinh và mục đích dùng xe, không hỏi % pin là số cả app cần.

#### R-11 — Tổng quan lần đầu

- Ba lời mời ngang hàng trong một màn rưỡi: "Sạc ngay", "Nhập % pin", "Thiết lập ổ Shelly" (Ảnh 05).
- "Sạc ngay" là nút chính nổi nhất dù chưa có ổ và chưa có số pin.
- Hàng "Cập nhật % pin & ODO" trùng việc với thẻ "Nhập % pin".
- **Đề xuất:** một thẻ "Việc tiếp theo" với đúng một nút chính cho từng trạng thái.

#### R-12 — Chưa có ổ Shelly

- Lịch sử trống mời "Bắt đầu phiên sạc đầu tiên"; trạng thái trống nằm dưới một thẻ tháng rỗng và ba hàng chip lọc (Ảnh 10).
- Sức khỏe pin và Thói quen sạc ghi "Sạc qua ổ Shelly rồi…" nhưng không có nút tới thiết lập; hơn nửa màn trống.
- Giám sát sạc hiện đủ 7 công tắc cảnh báo dù không có gì để giám sát (Ảnh 11).
- Thành tựu 1/65, "7 ngày qua 0.00 kWh": gần như mọi thứ cần ổ, nhưng không nơi nào nói vậy.
- Màn thiết lập Shelly dùng "1. Wi-Fi gần / 2. Cloud / 3. Mã Admin", không nói mua loại nào và cắm thế nào.
- **Đề xuất:** khi chưa có ổ, thu gọn các khối cần ổ thành một dòng có nút "Tìm hiểu ổ Shelly", và nói rõ phần nào dùng được ngay (theo dõi pin, lộ trình, bảo dưỡng, Pinova Bot).

#### R-13 — Chạm giữa thẻ hồ sơ mở trang Premium

- **Thấy trên Xiaomi (Ultra):** chạm vào giữa thẻ hồ sơ ở Cài đặt mở Pinova Premium thay vì Hồ sơ (Ảnh 31). Xảy ra khi tên dài đẩy viên gói xuống giữa thẻ (tài khoản của chủ app); với tên ngắn, viên gói nằm cùng dòng với tên và chạm giữa thẻ mở đúng Hồ sơ (tài khoản test gói Pro).
- **Căn cứ:** viên gói trong thẻ mặc định bấm được và có vùng chạm tối thiểu 48 dp, rộng hơn viên nhìn thấy (`features/more/more_screen.dart:445`, `features/premium/plan_tag.dart:44–50, 58–74`).
- **Đề xuất:** truyền `tappable: false` cho viên gói nằm trong thẻ.

#### R-14 — "Đang bật sạc…" hiện sớm

- **Thấy:** bấm nút nguồn ở Theo giờ, dòng dưới nút đổi ngay thành "Đang bật sạc…" trong khi sheet xác nhận vừa mở và chưa có lệnh nào được gửi (Ảnh 19).
- **Căn cứ:** `_submitting` được bật trước khi chờ `onStart`, tức trước cả sheet (`timed_charging_section_v2.dart:235–242, 491–493, 509`). Nhãn trợ năng cũng thành "Đang bật sạc".
- **Đề xuất:** chỉ bật trạng thái này sau khi sheet trả về xác nhận.

#### R-15 — Trang Premium

- Chọn thẻ Pro nhưng nút chính vẫn là "Dùng thử Ultra miễn phí 7 ngày" (nhãn cố định ở `premium_screen.dart:961`).
- Gói đang dùng vẫn có nút đáy "Nhập mã để kích hoạt <gói>" (`premium_screen.dart:939–940`), thấy ở cả tài khoản Pro và Ultra (Ảnh 32).
- Nhập mã mất 7 lần chạm, có một sheet trung gian "Chưa mở thanh toán" chỉ để dẫn tới ô nhập mã.
- Phần phản hồi sau khi áp mã thì tốt: giá gạch, chữ "Miễn phí", hạn mã.
- Thấy lại trên Xiaomi với tài khoản test thứ hai: vừa kích hoạt Pro xong, ô mã bị xóa trống, giá quay về "249.000đ /năm" và nút đáy lại ghi "Nhập mã để kích hoạt Pro" (Ảnh 41).

#### R-16 — Free và Pro khó phân biệt

- **Tính từ mã màu:** hai điểm dừng đầu của nút chính Pro so với Free chênh ΔE 3,2 và 6,7; nền chênh 8,6 (dưới 10 là liếc qua khó phân biệt). Ultra so với Pro chênh 53,7.
- **Trên máy:** đặt cạnh nhau thì nhận ra Pro (nền ngả xanh, viền thẻ rõ hơn, đuôi nút ngả thép), nhưng Pro không có yếu tố nào chỉ Pro mới có (Ảnh 01, 30).
- **Free:** màu nhấn gần trùng màu chữ (ΔE 1,7). Công tắc đang bật là rãnh xám sáng với núm sáng, đang tắt là rãnh tối với núm xám: khác bằng độ sáng và vị trí, không có màu. Cột 7 công tắc ở Giám sát sạc khó đọc trạng thái (Ảnh 11).

#### R-17 — Chuyển trang

- Đường cong `LuxeMotion.enter` (`Cubic(0.16, 1, 0.3, 1)`) đi 49% quãng đường ở 10% thời gian và 75% ở 20%. Với trang 460 ms, ba phần tư chuyển động xong sau 92 ms.
- Đúng lúc đó máy rớt khung: mở "Xe của tôi" có 4 khung trên 25 ms trong 250 ms đầu (41, 33, 25, 25 ms); mở Sức khỏe pin có 41 và 26 ms (Ảnh 17).
- Hiệu ứng "trang mọc ra từ ô" ở Tiện ích vì vậy không kịp đọc: chỉ thấy vài khung chữ hai trang chồng nhau.
- **Đề xuất:** dùng đường cong ít dồn đầu hơn (ví dụ `easeOutCubic`, 27% ở 10% thời gian) và rút còn khoảng 300 ms.

#### R-18 — Thành tựu theo từng máy

- **Thấy:** cùng tài khoản, cùng huy hiệu "Mạch năng lượng": OnePlus ghi "Mở khóa ngày 22/11/2026", Xiaomi ghi "10/11/2026". Trên OnePlus màn chúc mừng tự bật ngay sau khi cập nhật app, dù mốc đã đạt từ trước.
- **Căn cứ:** mọi huy hiệu "mới với máy này" được gán thời điểm hiện tại (`features/achievements/controllers/achievements_controller.dart:321–331`).
- **Giả thuyết chưa kiểm:** bản tóm tắt trên máy chủ được ghi bằng `set` cả bản đồ ngày của một máy (`achievement_store.dart:139–154`), nên có thể đè ngày của máy khác.
- **Đề xuất:** ghi gộp và giữ ngày sớm nhất; huy hiệu đã có trên máy chủ thì không chúc mừng lại.

#### R-19 — Khảo sát

- Chọn "VinFast Feliz S" xong, Bot nói "lựa chọn tuyệt vời"; vài giây sau câu chờ đổi lại thành "Hãy chọn một mẫu xe để tiếp tục." (`features/auth/onboarding_chat_screen.dart:209–219, 1217`).
- "Để sau" ở bước ổ Shelly đi tiếp luôn; "Để sau" ở bước thông báo thì không, phải bấm thêm "Tiếp tục".
- Danh sách mẫu xe xếp theo ABC: 9 mẫu Dat Bike đứng trước VinFast, phải cuộn ba màn; không có ô tìm hay lọc hãng (Ảnh 06).
- Bước cuối không sửa nhanh được từng dòng, phải lùi từng bước.

#### R-20 — Cấu trúc Cài đặt

- Trong tab Cài đặt có mục "Cài đặt hệ thống"; Giao diện, Thông báo đẩy và Ngôn ngữ nằm trong đó, tức Giao diện sâu ba tầng.
- Hai mục về Bot ở hai nơi; "Trung tâm thông báo" vừa ở chuông vừa ở nhóm Hỗ trợ.
- Sheet "Ngôn ngữ" chỉ có một lựa chọn và mở đầu bằng một câu về Giao diện.
- Màn Giao diện là lý do tốt để mua Pro nhưng người dùng Free khó tìm thấy.
- **Đề xuất:** đưa Giao diện và Thông báo lên tầng đầu; gộp hai mục Bot; bỏ mục Ngôn ngữ tới khi có ngôn ngữ thứ hai.

### Ghi chú cho R-21 đến R-40

- **R-21:** tấm nền chỉ đục 94% (`features/premium/plan_transition_overlay.dart:217`); chữ PINOVA của splash, giá "449.000đ" hay thanh tab lộ ngay dưới tên gói. Đặt đục hoàn toàn. Lặp lại ở màn chúc mừng Pro trên Xiaomi: giá "249.000đ" lộ phía sau suốt màn (Ảnh 41).
- **R-22:** `vehicle_picker_sheet.dart:66` thêm `LuxeSheetHandle` trong khi `showLuxeSheet` đã vẽ (`luxe_kit.dart:407`).
- **R-23:** (mục 1 và 3 chỉ thấy ở màn rộng 360 dp, ở 400 dp thì vừa) (1) tên "VinFast Feliz S" rớt chữ "S" vì viên biển số; (2) "— %" lệch hàng; (3) nhãn "SỨC KHỎE PIN · ƯỚC TÍNH" ngắt hai dòng; (4) hàng có viên PRO/ULTRA nằm ngoài nên co hẹp (Bài kiểm tra pin, Màu Aurora); (5) nhãn trục thời gian đè nhau ("250m" chồng "253m"); (6) gợi ý ô ODO bị cắt; (7) cột giá trị canh lệch trong các thẻ nhãn–giá trị (Giám sát sạc, sheet xác nhận sạc, sheet thanh toán); (8) hai ô cùng hàng ở Giao diện cao 179 và 160 dp; (9) tấm hướng dẫn đổi chiều cao giữa các bước.
- **R-24:** câu sai thực tế ở `dashboard_preferences_service.dart:69` (liệt kê nút không còn tồn tại), `vehicle_picker_sheet.dart:77–78` ("xe đang kết nối", "garage"), `edit_current_battery_sheet.dart:161` ("xe chưa đồng bộ với ứng dụng"), `session_soc_summary.dart:65, 201` ("SOC"), `smart_charge_history_screen.dart:1821, 1927–1929` ("telemetry", "Cần xác nhận"). Thuật ngữ lộ ra: SOC, telemetry, LFP, CSV, Cloud, Mã Admin, model, Luxe, dial, LCD. Một thứ nhiều tên: Bảo dưỡng xe / Lịch bảo dưỡng; Theo giờ / Hẹn giờ; Dừng sớm / Gián đoạn; gara / garage; Sạc thông minh Shelly / ổ Shelly. Đơn vị: 2.4 kWh, 2 400 Wh, 3 500 Wh; "m" cho phút trên trục biểu đồ; kWh có nơi 0, 1 hoặc 2 số lẻ.
- **R-25:** ở tab Sạc pin và ô Cài đặt, "đã kết nối" có chấm xanh ngọc; ở trang chi tiết viên "ĐÃ KẾT NỐI" lại màu gói. Nút "Ngắt kết nối thiết bị" cùng cỡ, nằm ngay dưới nút chính.
- **R-26:** mọi mục đang hiện icon "i" của loại Hệ thống dù mã có icon riêng cho từng loại; nhiều khả năng máy chủ ghi các mục với cùng một loại (chưa kiểm). `inboxBody` chỉ bỏ phần lặp khi nội dung bắt đầu bằng "<tiêu đề>. ", nên "Pin đã đầy: …" vẫn lặp (`notification_center_screen.dart:881–891`).
- **R-27:** `battery_health_screen.dart:1133–1140` đặt mục tiêu 100% rồi nhảy sang tab Sạc, không giải thích các bước và không cho biết đang ở bước nào.
- **R-28:** một đoạn như "26.5 Wh cho 1% · sạc khoảng 444 W · sai số khoảng ±4.6% · AI nâng cao cần 30 lần sạc, đã có 10…" hiện khi Chế độ develop đang tắt; vòng "0 trên 3" nổi nhất thẻ nhưng chỉ đếm số mẫu chờ.
- **R-29:** gõ quãng đường ở đầu trang rồi phải cuộn hơn một màn mới thấy kết quả; đổi một điều kiện thì kết quả nằm ngoài màn hình. Đưa kết quả lên trên, điều kiện xuống dưới.
- **R-30:** "Chưa đủ lần sạc để biết mức bình thường. Cần ít nhất 3 lần sạc qua ổ Shelly." trên tài khoản đã sạc qua ổ nhiều lần; nên ghi "tính từ ngày bật giám sát". Biểu đồ điểm không có trục, nhãn hay chú thích cho cột màu vàng.
- **R-31:** vòng hai núm (Sạc AI), sheet "Chỉnh mức pin hiện tại" (tab Sạc), sheet "% pin và ODO hiện tại" (Tổng quan), thanh trượt (Sạc đêm).
- **R-32:** sheet xác nhận ghi "100% → 100%", "6 giờ 51 phút". Tab Sạc AI thì khóa hẳn khi pin đầy. Nên có một câu hỏi lại.
- **R-33:** "Ổ Shelly chưa liên kết" và "Camera chưa cho phép" bị tính là mục cần xem dù cả hai là tùy chọn.
- **R-34:** Xiaomi đã đăng nhập: khoảng 4,7 giây từ lúc cửa sổ app hiện tới lúc Tổng quan bắt đầu hiện. OnePlus cài mới: khoảng 7,4 giây từ lúc chạm icon tới nội dung đầu tiên, trong đó hơn 1 giây là màn đen.
- **R-35:** đo trên ảnh thật, chữ `dim #858990` đạt 4,30:1 ở phần sáng nhất của thẻ xe (Free và Pro), 4,50–4,65:1 ở các vùng khác; `muted` đạt 5,6–6,1:1. Màu `dim` được dùng 58 lần trong `app/lib`.
- **R-36:** màu vàng thấy ở dòng "tiết kiệm 24%" của trang Premium, thẻ "thuộc gói Pro" ở Giao diện, cột cuối biểu đồ điểm (theo ảnh, chưa đối chiếu hằng màu). "Chưa đủ dữ liệu" là thẻ vàng ở Sức khỏe pin và thẻ xanh thép ở Thói quen sạc. Ba kiểu "đang chọn": viên gradient đặc (tab Sạc), viên trắng đặc ("Xe này", chip "Tất cả"), viên màu gói mờ có viền (các thanh chọn khác).
- **R-37:** "Học từ cuộc trò chuyện" và "Học từ điều bạn kể" là một công tắc; "Lượt AI hôm nay 0/100 tin" (đã dùng) và "Hôm nay còn 100/100 tin" (còn lại). Hàng chọn giọng trả lời vừa có nút tròn vừa có mũi tên ">".
- **R-39:** chạm "Hoàn thành" thì "Tất cả" vẫn sáng cùng lúc; chạm "Sạc AI" thì "Tất cả" tắt; "Sạc AI" và "Hẹn giờ" loại trừ nhau; chạm "Tất cả" thì xóa mọi bộ lọc. Tức có hai chiều lọc (kiểu sạc chọn một, kết quả bật tắt riêng) nằm chung một dãy, và "Tất cả" vừa là một lựa chọn vừa là nút xóa lọc. Nên tách thành hai nhóm có nhãn. Chip có trạng thái "đang chọn" trong cây trợ năng, đây là điểm tốt. Khi đang lọc, trang ghi "Đang lọc: Sạc AI. Các phiên khác đang bị ẩn." kèm nút "Bỏ lọc", cũng là điểm tốt. Chip "Sạc AI" trùng nhãn với đoạn "Sạc AI" ở đầu tab.
- **R-40:** ở máy quét, viên "Ngoại tuyến" che nút "Chụp ảnh" (Ảnh 35). Thẻ mất kết nối viết "Có mạng là mình tự kết nối lại." rồi ngay dưới "App tự kết nối lại khi có mạng."; thẻ cũng che hàng thao tác nhanh và nút nguồn cho tới khi thu gọn (Ảnh 34). Khi mất mạng Pinova Bot trả lời bằng chế độ cơ bản, nhưng trong sheet không thấy dòng nào cho người dùng biết điều đó (Ảnh 36).

### Chi tiết R-41 đến R-46

#### R-41 — Đang sạc mà mất mạng: thẻ báo mất mạng che kín nút "Dừng sạc"

- **Người dùng thấy:** phiên sạc đang chạy, điện thoại mất mạng. Thẻ "Mất kết nối Internet" hiện ngay trên thanh tab, đúng chỗ dãy số đo và nút "Dừng sạc"; nút Dừng không còn nhìn thấy (Ảnh 38, so với Ảnh 37).
- **Đã xảy ra trên máy:** lệnh chạm vào tâm nút "Dừng sạc" (vị trí đọc từ cây trợ năng) rơi vào nút "Cài đặt mạng" của thẻ và mở app Cài đặt của máy. Phiên sạc tiếp tục chạy.
- **Số đo (điểm ảnh trên màn 1200×2608):** nút "Dừng sạc" ở (106, 2194)–(1094, 2338); nút "Cài đặt mạng" ở (327, 2134)–(750, 2278); nút "Thử lại" ở (774, 2134)–(1122, 2278).
- **Căn cứ trong mã:** thẻ được neo cách thanh tab 10 dp ở mọi màn, không xét có phiên sạc đang chạy hay không (`core/widgets/offline_dock.dart:137–169`).
- **Mức ảnh hưởng:** người cần dừng sạc gấp đúng lúc mạng chập chờn sẽ không thấy nút. Lối thoát đã kiểm là bấm X để thu gọn thẻ; tôi chưa thử xem cuộn trang có đưa được nút ra khỏi vùng bị che không. Hẹn giờ trong ổ vẫn là trần an toàn: ổ tự tắt đúng giờ dù app không làm gì.
- **Chưa kiểm:** khi bấm được nút Dừng lúc mất mạng thì app xử lý thế nào (vì nút bị che).
- **Đề xuất:** khi có phiên đang chạy, thẻ tự thu về viên nhỏ, hoặc neo phía trên nút Dừng, hoặc thẻ có sẵn nút "Dừng sạc". Thêm test bố cục: mất mạng và đang sạc thì nút Dừng không bị phủ.

#### R-42 — Tổng quan lúc đang sạc vẫn mời "Sạc ngay"

- **Thấy:** phiên đang chạy, viên ở đáy ghi "ĐANG SẠC · 00:17 → 100%", nhưng thẻ xe vẫn ghi "Pin · cập nhật 5 ngày trước", "Ổ Shelly đã kết nối" và nút chính "Sạc ngay" (Ảnh 39).
- **Căn cứ:** thẻ xe chỉ đổi sang "Đang sạc" và "Xem phiên sạc" khi có số % ước tính trực tiếp (`features/home/home_screen.dart:217–221`), không phải khi có phiên đang chạy. Phiên thử không nối xe nên không có số này.
- **Chưa kiểm:** phiên có xe nối vào; nhiều khả năng lúc đó thẻ đổi đúng.
- **Đề xuất:** dùng trạng thái phiên cho nút và dòng trạng thái; số % ước tính chỉ dùng cho con số.

#### Ghi chú cho R-43 đến R-46

- **R-43:** bấm − nhiều lần đưa giờ ngắt về sát hiện tại, lúc đó trang mới báo "Giờ ngắt phải sau bây giờ ít nhất 5 phút" và khóa nút nguồn; nên chặn nút − ở mốc tối thiểu. Mở tab khi pin 100%, thời lượng mặc định là 6 giờ 43 phút.
- **R-44:** (1) thẻ tiến độ lúc bật ghi "Đọc lại: relay bật, hẹn giờ chạy", "relay" là thuật ngữ; nhãn cho trình đọc màn hình của thẻ này ghép thành "…rồi đọc lại.. 6 giây" (trên màn hình thì không có hai dấu chấm); (2) ô số ghi "0.0 A" trong khi thẻ ổ ghi "0.04 A"; (3) viên ở Tổng quan ghi "ĐANG SẠC · 00:17 → 100%", "00:17" là 17 phút nhưng dễ đọc thành 17 giây; (4) thẻ ghi "ĐANG SẠC" và "100%" khi ổ chỉ kéo 4 W, trong khi thông báo trên máy nói đúng hơn ("Xe chưa nhận điện"); (5) khi mất mạng, dải trên ghi "cập nhật lúc 15:35" trong khi số đo đang hiện là của 15:55; (6) sheet Dừng ghi "chỉ dùng để học phần sạc thực tế", khó hiểu với người mới.
- **R-45:** xem mục "Nội dung và lượng chữ".
- **R-46:** đo trên clip 120 khung/giây lúc kích hoạt Pro (Xiaomi, bản profile, một lần đo). Màn chúc mừng dài khoảng 4,7 giây. Đúng lúc vòng sáng và tia lửa bung ra, trong một giây máy chỉ vẽ được 14 khung: 11 khung liền dài 25 đến 59 ms, rồi bốn khung dài 83 đến 134 ms. Đây là khoảnh khắc chỉ phát một lần cho mỗi lần đổi gói, nên lần giật này là lần duy nhất người dùng thấy. Sau đó màn chúc mừng và trang Premium chạy đều ở 60 khung/giây trên màn 120 Hz, trong khi các lần đo có chạm (đổi tab, cuộn) đạt 116–120; nhiều khả năng máy tự hạ tần số quét khi không có chạm. Chưa đo trên máy khác và chưa tìm nguyên nhân trong mã. Hướng thử: dựng sẵn các lớp nặng của màn chúc mừng trước khi phát, và giảm số tia lửa ở khung đầu.

### Chi tiết R-47 đến R-71 (rà mã từng tính năng và kiểm trên OnePlus, tối 23/11)

Đợt này tôi đọc mã app và máy chủ của chín tiện ích, Tổng quan, Sạc pin, Lịch sử, Pinova Bot, Premium và Cài đặt, chạy bộ test sẵn có, rồi kiểm trên OnePlus (tài khoản test đầu, gói Ultra, không ổ Shelly) những mục tài khoản test làm được. Mục ghi "Mã" là chưa thấy trên máy.

#### R-47 — Lưu cài đặt Giám sát sạc (hoặc lần sạc đầu) làm tắt quyền học của AI

- **Thấy trên OnePlus:** ở tài khoản test đầu, chiều 23/11 công tắc "Tự huấn luyện" còn bấm được, tức quyền học đang bật (công tắc này chỉ mở khi quyền học bật). Tối 23/11 tôi đổi hai cài đặt ở Giám sát sạc (Độ nhạy sang "Nhạy", tắt "Sạc chập chờn"); mở AI cá nhân thì "Cho phép AI học từ dữ liệu xe" đã tắt và "Tự huấn luyện" bị khóa. Tôi không chạm công tắc nào ở AI cá nhân (Ảnh 48).
- **Căn cứ:** cài đặt Giám sát sạc và mốc "mức bình thường" được ghi gộp vào cùng tài liệu với hồ sơ AI (`web/shelly/repositories.py:2228–2240`). Khi xe chưa có hồ sơ, tài liệu mới chỉ có `chargeMonitor` hoặc `chargeReference`; lần đọc sau coi thiếu `consentEnabled` là tắt (`repositories.py:2185–2205, 2946`), trong khi chưa có tài liệu thì mặc định là bật (`web/shelly/service.py:1527–1539`).
- **Tái hiện cục bộ** (kho Firestore giả, `%TEMP%\pinova_review\repro_consent_reset.py`): xe chưa có hồ sơ, lưu cài đặt Giám sát sạc thì quyền học đọc lại là tắt; phiên sạc đầu lưu mốc thì cũng tắt; xe đã có hồ sơ bật sẵn thì vẫn bật.
- **Ai bị:** mọi xe chưa có hồ sơ AI, tức người dùng mới. Khi một phiên sạc kết thúc, mốc được lưu trước (`service.py:1352, 2281–2285`) rồi mới tới bước xếp mẫu học; bước này thấy quyền học tắt và bỏ qua (`web/shelly/learning.py:127–129`). Theo mã, người mới sạc lần đầu qua ổ sẽ không có dữ liệu cho AI cá nhân và Sức khỏe pin, trừ khi tự vào bật lại công tắc. Tài khoản chủ app không bị vì hồ sơ có từ trước.
- **Chưa kiểm:** phiên sạc thật đầu tiên của một tài khoản mới (tài khoản test không có ổ). Đường "lần sạc đầu" mới có căn cứ trong mã và bản tái hiện.
- **Đề xuất:** khi đọc hồ sơ, thiếu `consentEnabled` thì coi là bật; thêm test dùng kho giả gộp tài liệu như Firestore; rà các hồ sơ đang thiếu trường này trên máy chủ.

#### R-48 — Xóa dữ liệu AI xóa nhiều hơn điều hộp xác nhận nói

- **Thấy trên OnePlus:** sau khi bấm "Xóa dữ liệu", Giám sát sạc về mặc định: Độ nhạy "Cân bằng", "Sạc chập chờn" bật lại (Ảnh 49).
- **Căn cứ:** lệnh xóa bỏ cả tài liệu (`repositories.py:2251–2271`). Tài liệu này chứa mô hình sạc, sổ các lần sạc và mốc theo dõi của Sức khỏe pin (`learning.py:473–481`), mốc "mức bình thường" và cài đặt cảnh báo của Giám sát sạc. Hộp xác nhận chỉ ghi "Mô hình và toàn bộ mẫu học của xe này".
- **Hệ quả:** người đã theo dõi pin nhiều tháng mất mốc "so với lúc đầu" và không lấy lại được; người đã tắt cảnh báo hoặc đặt giờ yên lặng bị bật lại.
- **Ghi chú:** kho giả dùng trong test không xóa cài đặt Giám sát sạc, nên test hiện có không thấy khác biệt này.
- **Đề xuất:** hộp xác nhận liệt kê đúng những gì mất; giữ lại cài đặt cảnh báo; cân nhắc tách "xóa mô hình" khỏi "xóa lịch sử sức khỏe pin".

#### Ghi chú cho R-49 đến R-71

- **R-49:** cùng tuyến và pin 50%, dòng "Vòng sáng: đi được khoảng" ghi 80 km ở Khô ráo, 80 km ở Nóng, 75 km ở Mưa, 73 km ở Lạnh (Ảnh 46). Hệ số của "Nóng" là 1,0 ở cả app và máy chủ (`data/services/trip_energy_model.dart:36–41`, `web/assistant/trip_model.py:53`). Bỏ lựa chọn này, hoặc cho nó một hệ số có căn cứ.
- **R-50:** máy chủ loại chuyến khi % lúc đến bằng hoặc cao hơn lúc đi, quãng dưới 0,3 km hoặc trên 300 km, hoặc mức hao ngoài 0,1–4% mỗi km (`trip_model.py:317–344`). App chỉ xem số chuyến được thêm: bằng 0 thì báo "Chuyến này đã được lưu trước đó", vẫn ghi "AI sẽ học từ chuyến này", có thể hiện "Thực tế dùng -3%", và xóa chuyến đang ghi (`features/trip_planner/trip_planner_screen.dart:349–425`). Nên đọc số chuyến bị loại và nói rõ lý do.
- **R-51:** gói Free chỉ được trả 30 ngày lịch sử (`web/shelly/routes.py:108–118`). Mỗi 24 giờ app đồng bộ đầy đủ và bỏ khỏi sổ mọi phiên máy chủ không còn liệt kê (`features/achievements/controllers/achievements_controller.dart:249–281`). Với gói Free, phiên cũ hơn 30 ngày vì vậy rời sổ: số phiên, kWh, chuỗi tuần và số tháng hoạt động lùi lại, các huy hiệu cộng dồn dài không tới được. App không đọc cờ `limitedByPlan` máy chủ gửi kèm. Nên không xóa sổ khi danh sách bị giới hạn theo gói. Chủ app xác nhận đây là ngoài ý muốn. Chưa thấy trên máy vì tài khoản test không có phiên sạc.
- **R-52:** (1) tab Sạc gợi ý sạc đầy sau hai lần sạc lưng chừng (`features/ai/widgets/full_charge_nudge.dart:12`), tức ba lần thì một lần đầy; (2) Mẹo nhỏ ghi "Cứ 3–4 lần sạc, hãy sạc đầy một lần", và ở mẹo khác "Chỉ sạc 100% khi sắp đi xa" (`app/assets/tips/tips_vi.json:45, 53`); (3) Thói quen sạc trừ 8 điểm và ghi "được, nhưng nên ít hơn" khi hơn 25% số lần sạc lên từ 95%, trừ 25 điểm khi hơn 50% (`web/shelly/habits.py:135–145`); (4) Sức khỏe pin tin nhất lần sạc ngay sau một lần sạc đầy, và bài kiểm tra pin cần hai lần sạc đầy. Người làm theo gợi ý (1) có 33% lần sạc đầy và bị (3) trừ điểm.
  - **Số thật trên tài khoản chủ app (OnePlus, tối 23/11, Ảnh 52):** 14 lần sạc trong 60 ngày, điểm 75. Chỉ 14% số lần sạc lên gần đầy và được khen "Ít khi sạc tới 100%, tốt cho tuổi thọ pin"; 64% số lần cắm khi pin dưới 15% và bị trừ 25 điểm ("Xả sâu thường xuyên hại pin").
  - **Logic đo đang cần điều ngược lại.** Máy chủ xếp độ tin của mỗi lần sạc theo số lần sạc kể từ lần sạc đầy gần nhất: 0 đến 1 lần là cao, 2 đến 3 lần là vừa, từ 4 lần là thấp (`web/shelly/charge_model.py:80–86, 1838–1851`). Khi học Wh cho 1%, ba mức này có trọng số 1,0, 0,35 và 0,1; Sức khỏe pin tính sai số đồng hồ là 0,5, 3,8 và 6,8 điểm %. Ghi chú trong mã (đo trên chính xe của chủ app): hai lần sạc sau một lần sạc đầy lệch khoảng 0,5–1%, từ lần thứ ba đồng hồ đã trôi khoảng 5%. Với 14% lần sạc đầy, phần lớn lần sạc của chủ app rơi vào mức tin thấp. Bài kiểm tra pin còn yêu cầu đi xuống từ 30% trở xuống, "đi tới khi xe tự ngắt cũng được", tức đúng việc bị trừ 25 điểm.
  - **Đề xuất một quy tắc cho cả app** (chủ app giao tôi đề xuất theo hướng dự đoán và dung lượng pin chính xác nhất): hằng ngày sạc tới 80–90% và nhập % sau khi sạc; sau hai lần sạc lưng chừng thì lần thứ ba sạc đầy; mỗi một đến hai tháng làm bài kiểm tra pin. Nhịp "hai lưng chừng, một đầy" giữ mọi lần sạc lưng chừng ở mức tin cao; sạc đầy thưa hơn (mỗi 4 lần) đẩy một phần ba số lần lưng chừng xuống mức vừa. Đây cũng là nhịp tab Sạc đang gợi ý, nên chỉ cần ba nơi còn lại theo:
    - Thói quen sạc: không trừ điểm khi tỉ lệ sạc đầy từ 40% trở xuống và ghi "đúng nhịp để đồng hồ chính xác"; nhắc khi dưới 20% ("lâu chưa sạc đầy, dự đoán kém chính xác"); không tính là "xả sâu" lần cắm sạc thuộc bài kiểm tra pin.
    - Mẹo nhỏ: sửa "Cứ 3–4 lần sạc" và "Chỉ sạc 100% khi sắp đi xa" theo quy tắc trên.
    - Sạc đêm: hiện chỉ cho 80–90%; nên nhắc ở lượt cần sạc đầy, hoặc cho chọn 100% ở lượt đó (sạc đầy xong ngay trước giờ đi là cách ít giữ pin ở mức cao nhất).
  - Quy tắc này ưu tiên độ chính xác của phép đo. Mức ảnh hưởng của việc sạc đầy mỗi ba lần tới tuổi thọ pin thì tôi không có số đo; lịch gợi ý vẫn nên giữ mức dừng 80–90% cho các lần còn lại.
- **R-53:** nút "Nhắc tôi lúc … hằng ngày" đặt một thông báo lặp không hạn (`data/services/notification_service.dart:400–462`). Ngoài việc bấm lại để thay bằng lịch nhắc mới, trong `app/lib` không có chỗ nào hủy nhóm thông báo này; màn Thói quen sạc không cho biết nhắc đang bật và không có nút tắt. Nhắc không gắn với xe. Hàm đăng xuất không hủy thông báo đã hẹn trên máy (`core/services/auth_service.dart:382–426`; `cancelAll` có nhưng không nơi nào gọi), nên nhắc sạc và nhắc bảo dưỡng theo ngày vẫn nổ sau khi đăng xuất hoặc khi tài khoản khác đăng nhập. Chưa thấy trên máy (nút nhắc chỉ hiện khi có từ 3 phiên sạc).
- **R-54:** dòng "Ước tính bật khoảng …" lấy giờ thức trừ 20 phút trừ thời gian sạc, không so với giờ hiện tại (`features/smart_charging/night_charging_screen.dart:180–195`). Khi không còn đủ giờ, dòng này ghi một giờ đã qua và không có cảnh báo; máy chủ lúc đó đặt giờ bật là ngay bây giờ và bật ổ luôn (`web/shelly/night.py:42–52, 234–235`), sau đó thẻ mới ghi "Đêm nay không đủ giờ". Nhãn vuốt vẫn là "Vuốt để hẹn sạc". Nên báo trước khi vuốt: "Không đủ giờ, sẽ bật ngay và xong khoảng …". Công tắc "Gợi ý vào buổi tối" ghi "Nhắc lúc 21 giờ khi pin thấp" (Ảnh 49), nhưng không có thông báo nào: đó là một thẻ ở Tổng quan, chỉ hiện khi mở app từ 21 giờ đến 2 giờ và pin từ 75% trở xuống (`night_nudge.dart:25–53`). **Đã thấy trên OnePlus, tài khoản chủ app (Ảnh 51):** lúc 21:45, pin nháp 40%, mục tiêu 85%, giờ thức 22:30 thì trang ghi "Ước tính bật khoảng 19:28, đạt 85% khoảng 22:10" và vẫn hiện thanh "Vuốt để hẹn sạc 85%"; với giờ thức 06:30 thì ghi "bật khoảng 03:28". Tôi không vuốt, nên việc ổ bật ngay mới có căn cứ trong mã.
- **R-55:** cảnh báo chỉ được gửi khi máy chủ bật cờ `CHARGE_ANOMALY_WARNINGS` và xe đã có 10 phiên được đánh giá (`service.py:75–78`, `web/shelly/charge_anomaly.py:246–247`). Chủ app xác nhận cờ đã bật trên production, nên cài đặt có tác dụng khi xe đủ 10 phiên. Trước mốc đó người dùng vẫn chỉnh và lưu được công tắc, độ nhạy, sáu loại cảnh báo và giờ yên lặng mà chưa có cảnh báo nào được gửi. Xe của chủ app tối 23/11 vẫn ghi "Đang học mức sạc của xe (0/10 lần sạc)" và "Chưa đủ lần sạc để biết mức bình thường", trong khi thẻ điểm ngay dưới đã có điểm trung bình 86 từ các lần sạc cũ (Ảnh 52; xem thêm R-30). Nên ghi trên thẻ cài đặt rằng cảnh báo bắt đầu gửi sau 10 lần sạc. "Tôi đã đổi bộ sạc" và "Tôi đã thêm pin" chỉ đặt lại mốc của Giám sát sạc (`service.py:2400–2407`); mức Wh cho 1% mà Sạc AI dùng để tự ngắt không đổi theo. Chưa kiểm: sau khi thêm pin thứ hai, Sạc AI đến % có ngắt sớm cho tới khi học lại không.
- **R-56:** khi tắt "Cho phép AI học", máy chủ ngừng xếp mẫu và Giám sát sạc ngừng học (`learning.py:127–129`, `service.py:2198–2211, 2281`). Máy chủ có gửi `consentEnabled` và `learningAllowed` nhưng app không đọc: Sức khỏe pin vẫn ghi "Chưa đủ dữ liệu. Sạc qua ổ Shelly…", Giám sát sạc vẫn ghi "Đang học (0/10)". Công tắc cũng không nói hệ quả. Kết hợp với R-47, người mới gặp đúng tình trạng này mà không biết.
- **R-57:** lịch chuẩn lấy từ "sổ hướng dẫn sử dụng VinFast Feliz S, mục 6.1.2" (`features/maintenance/vinfast_service_catalog.dart:54–64`), và trong `features/maintenance` không có chỗ nào xét hãng hay dòng xe. Xe Dat Bike (đã có trong danh mục) hay dòng VinFast khác vẫn thấy nút "Tạo lịch chuẩn VinFast", sheet "Sổ tay VinFast" và câu "theo sổ tay, lần tới ở mốc…". Câu "Dòng xe khác có thể khác đôi chút" chỉ hiện ở Chế độ develop. Nên chỉ đề xuất lịch này cho đúng dòng xe; với xe khác, ghi là lịch tham khảo. Chưa thấy trên máy (chưa thêm xe hãng khác).
- **R-58:** thứ tự và ẩn hiện các khối Tổng quan đồng bộ theo kiểu "bản mới hơn thắng", so bằng giờ của máy. Máy vừa cài hoặc vừa đăng nhập chưa có bản lưu nên lấy giờ hiện tại làm mốc (`core/services/dashboard_preferences_service.dart:115, 156, 214–217`), thấy bản trên máy chủ cũ hơn và đẩy bố cục mặc định lên (`:489–490, 509–517`). Lần mở sau, máy cũ thấy bản máy chủ mới hơn và nhận bố cục mặc định (`:465–486`). Tức đăng nhập máy thứ hai hoặc cài lại sẽ xóa tùy chỉnh trên mọi máy. Kiểu giao diện ở màn Giao diện thì đồng bộ đúng: có bản máy chủ là dùng. Chưa thử hai máy.
- **R-59:** `flutter test` trên mã hiện tại: 1 610 đạt, 216 bỏ qua, 2 lỗi. (1) `test/widget/qa140_plan_colors_test.dart`: viền màu xe đang chọn dùng xanh ngọc (`features/settings/vehicle_spec_detail_screen.dart:105`), trái quy tắc "xanh ngọc chỉ cho trạng thái đã xác minh". (2) `test/widget/vehicle_showroom_test.dart`, "a Feliz always shows the bundled photo": nhận ảnh từ mạng thay cho ảnh đóng gói. Cả hai thuộc phần ảnh và màu xe mới thêm. `flutter analyze` có 1 ghi chú ở cùng file; `pytest` 1 088 đạt, 15 bỏ qua. Bản 2.2.7+250 đang cài được build từ mã này.
- **R-60:** ô ODO của xe chưa có ODO hiện "0" (`vehicle_spec_detail_screen.dart:183–184`); bấm Sửa rồi Lưu, dù chỉ đổi tên hay biển số, luôn ghi ODO bằng số trong ô và đánh dấu là đã có (`:242–249`). Năm xe thiếu thì hiện 2024 (`:151`).
- **R-61:** trên OnePlus (Ảnh 50), "Đồng hồ xe" và "Gọn" không có nút Sạc; với trình đọc màn hình, cả thẻ "Đồng hồ xe" là một mục đọc duy nhất. Theo mã, chỉ kiểu Luxe báo đang sạc, đổi nút thành "Xem phiên sạc" và mở Xe của tôi (`features/home/home_screen.dart:238–271`). "SOH" và "Sức khỏe pin" ở hai kiểu này là số người dùng tự nhập (`features/home/widgets/dashboard_style_heroes.dart:30, 193–197, 296`), còn thẻ Sức khỏe pin ngay dưới là số đo; với xe có cả hai, một màn hiện hai con số khác nguồn cùng tên. Cả ba kiểu hiện "—" đúng khi chưa có số.
- **R-62:** khi đã lâu không có lần sạc tính được, máy chủ đánh dấu số là cũ; dòng "đây là số tháng …" chỉ hiện ở Chế độ develop (`features/battery_monitor/battery_health_screen.dart:407–412, 921–931`), thẻ ở Tổng quan cũng không báo (`features/home/widgets/luxe_dashboard_cards.dart:452–487`). "Làm bài kiểm tra pin" đặt mục tiêu 100% rồi sang tab Sạc mà không xét pin đang ở mức nào; bài kiểm tra chỉ được tính khi bắt đầu từ 30% trở xuống (`battery_health_screen.dart:1133–1177`), nên bấm lúc pin 80% là một lần sạc đầy không được tính. Bổ sung cho R-27.
- **R-63:** tuyến 0,9 km hiện "HAO KHOẢNG 0%", "0–0% tùy đường", "Pin từ 50% xuống 50%" (Ảnh 47); nên ghi "dưới 1%". "Hủy ghi" xóa ngay chuyến đang ghi (`trip_planner_screen.dart:478–485`). Đã có tuyến thì ô nhập km biến mất và không có nút bỏ điểm đến (`:1011–1045`). Nhập trên 1 000 km chỉ hiện lại gợi ý chung (`:112–117`). Bản đồ mở ở Hà Nội khi chưa có điểm (`:718`). Sheet nhập % pin mở ở 100% dù chưa có số (Ảnh 47), cùng gốc với R-02.
- **R-64:** nút "Áp dụng vào Sạc đêm" làm tròn phút lên bội số 5 nhưng không tăng giờ khi tròn thành 60: 23:57 thành 23:00 (`features/battery_monitor/charge_habits_screen.dart:760–779`). Sạc hơn 7 lần mỗi tuần bị trừ 5 điểm trong khi câu nhận xét ghi "nhiều lần ngắn vẫn ổn" (`habits.py:157–160`). "Đêm" là 22 đến 6 giờ ở ô số liệu, 18 đến 5 giờ ở nút Sạc đêm, 21 đến 2 giờ ở gợi ý buổi tối. Ô chưa có số hiện "—%".
- **R-65:** sheet "đã làm" bắt nhập ODO và từ chối số lớn hơn ODO xe 50 km ("Hãy cập nhật ODO trước") mà không có nút cập nhật; ODO nhập ở đây cũng không ghi vào xe (`features/maintenance/widgets/maintenance_complete_sheet.dart:100–141`). Mốc bắt buộc có ODO, không tạo được mốc chỉ theo ngày (`features/maintenance/maintenance_screen.dart:1687–1698`). Danh sách lấy tối đa 300 mốc của cả tài khoản, không sắp xếp, rồi mới lọc theo xe (`data/repositories/maintenance_repository.dart:113–127`). Cờ "đã nhắc" lưu theo máy nên máy thứ hai nhắc lại. Chưa kiểm trên máy: popup "Hoàn tác" có bị hộp "Tạo mốc kế tiếp?" che không.
- **R-66:** mỗi lần chạm một công tắc là một lần gửi lên máy chủ; trong lúc chờ, mọi công tắc con bị khóa và mờ (`features/charge_monitor/charge_monitor_screen.dart:707, 737–740`). Chọn giờ bắt đầu trùng giờ kết thúc thì không lưu và không báo (`:296`). Hai nút "Tôi đã đổi bộ sạc" và "Tôi đã thêm pin" hiện cả khi trang ghi "Chưa đủ lần sạc" (thấy trên OnePlus).
- **R-67:** quãng đường là kWh nhân 35, CO₂ là kWh nhân 0,4 cho mọi xe (`features/achievements/services/achievement_engine.dart:144–148`), không dùng mức km cho 1% đã học; mô tả "Giảm 5 kg CO₂ so với xe xăng" không ghi là ước tính. Đồng bộ dừng ở 10 trang, tức 500 phiên.
- **R-68:** lưu theo máy, không theo tài khoản hay xe: công tắc "Gợi ý vào buổi tối", "Mẹo mỗi ngày", "Chào buổi sáng", mẹo đã xem và đã lưu, thời lượng Theo giờ lần trước (nguồn của con số 6 giờ 43 phút ở R-43), chuyến đang ghi, kế hoạch gần đây, và "Âm thanh khi sạc". Công tắc cuối nằm ngay trong màn Giao diện, dưới dòng "Lưu theo tài khoản, mọi điện thoại giống nhau" (`core/services/luxe_feedback.dart:23–42`). Hai tài khoản trên một máy dùng chung các lựa chọn này; đổi máy thì mất.
- **R-69:** trang Sạc đêm chỉ tải kế hoạch lúc mở, không kéo để tải lại, không tự chuyển từ "đã hẹn" sang "đang sạc" (`night_charging_screen.dart:205–245`). Lỗi tải không kèm lời nhắn làm trang hiện mẫu hẹn mới như chưa có kế hoạch. Kế hoạch dùng số % lúc hẹn và thẻ "ĐÃ HẸN" không ghi số đó. Ở máy chủ, vòng chạy các kế hoạch tới giờ không bọc lỗi cho từng kế hoạch (`night.py:246–303`, `web/smart_charge_worker.py:162–166`): một kế hoạch lỗi kiểu lạ có thể làm các kế hoạch sau nó trễ tới mức bị bỏ. Phần máy chủ chưa chạy thử.
- **R-70:** màn "Giám sát pin" (`features/battery_monitor/battery_monitor_screen.dart`) không còn lối vào nào trong app ngoài lệnh mở "Theo dõi pin" của Pinova Bot (`features/ai/services/app_assistant_host.dart:230`); tên gần trùng "Giám sát sạc" và tên dự phòng là "Xe điện VinFast".
- **R-71:** khi bật sạc Theo giờ gặp lỗi không rõ loại, app hiện "Charging start failed. Check connection and retry." (`features/ai/controllers/smart_charging_controller.dart:2020–2031`). Đây là câu tiếng Anh duy nhất tôi tìm thấy trong các thông báo cho người dùng; nhánh tương ứng của Sạc AI ghi tiếng Việt và đọc lại ổ ngay (`:1784–1798`), còn nhánh này thì không đọc lại. Phần còn lại của bộ điều khiển sạc (bật, dừng, đổi mục tiêu, đổi giờ ngắt, xác nhận % sau sạc) xử lý lỗi cẩn thận: không gửi lại lệnh tắt khi đang chờ đọc lại, giữ giá trị cũ khi đổi không thành.
- **Đã kiểm và không phải lỗi:** sheet tìm địa điểm ở Lộ trình không bị bàn phím che; tìm không dấu ("Cho Ben Thanh") vẫn ra kết quả.

## Ba gói màu

| | Free | Pro | Ultra |
|---|---|---|---|
| Màu nhấn | bạch kim `#F7F7F5` | thép `#B4C6E6` | tím `#B98BFF` |
| Nút chính | trắng sang xám ấm, dọc | trắng sang xanh thép, chéo | hồng, tím, xanh |
| Nền và kính | đen trung tính, viền gần chìm | ngả xanh lạnh, viền rõ hơn | tím than, viền tím sáng |
| Công tắc bật | xám sáng, không màu | xám xanh | tím |
| Cảm nhận trên máy | sang, đơn sắc | bản lạnh hơn của Free | khác hẳn, có cá tính |

- **Bậc thang không đều:** Free lên Pro gần như không đổi, Pro lên Ultra đổi hẳn (R-16).
- **Lệch kỳ vọng:** màn Bắt đầu rực màu xanh, tím, hồng, rồi người dùng Free rơi vào app đen trắng. Màu đẹp nhất của app không gặp lại nếu không trả tiền.
- **Màu nhấn Pro gần màu "thông tin"** (ΔE 10,5). Trên các màn đã xem ở Pro chưa thấy hai màu này đứng cạnh nhau, nên đây mới là rủi ro. QA 139 đã ghi nhận (UX-16, chưa sửa).
- **Tương phản chữ trên nút chính:** đạt ở cả ba gói (thấp nhất 5,2:1 ở đầu xanh của nút Ultra).
- **Pro có bản sắc riêng ở màn chúc mừng:** huy chương bạc, tia sáng trắng, tên "Pinova Pro" màu bạc (Ảnh 41). Trong app hằng ngày thì bản sắc này chưa có.
- **Gói không đổi trải nghiệm ngày đầu:** tài khoản mới ở gói Pro và Ultra gặp đúng các màn trống, số giả và lời mời như Free; khác biệt chỉ là màu và các ô không còn khóa (Ảnh 42, 43, 44).
- **Đề xuất:** cho Pro một dấu hiệu riêng (đẩy màu thép vào giữa nút, vào icon và viền thẻ); ở Free dùng độ đặc để phân biệt bật và tắt (rãnh trắng đặc, núm tối); thống nhất một kiểu "đang chọn" cho mỗi gói.

## Chuyển động và hiệu năng

Đo trên Xiaomi 120 Hz (một khung chuẩn dài 8,3 ms):

| Thao tác | Trung bình | Khoảng lớn nhất | Nhận xét |
|---|---|---|---|
| Đổi tab (3 lần) | 116–117 khung/giây | 16,8 ms | Mượt |
| Cuộn Tổng quan (4 lần vuốt) | 117–120 | 16,6 ms | Mượt |
| Mở sheet xác nhận sạc | 120 | 15,6 ms | Mượt |
| Đóng sheet xác nhận sạc | 121 | 16,8 ms | Mượt |
| Cuộn Lịch sử sạc (4 lần vuốt) | 104–118 | 25,1 ms | 8% và 15% khung trễ ở hai trong bốn lần vuốt |
| Mở trang Xe của tôi | 108 | 41,3 ms | 4 khung trên 25 ms trong 250 ms đầu |
| Mở Sức khỏe pin từ ô | 108 | 41,3 ms | Hai khung đầu 41 và 26 ms |
| Mở sheet Pinova Bot | 109 | 58,2 ms | Khung đầu chậm |
| Bật sạc (vuốt, chờ, thẻ đang sạc hiện) | 119 | 32,2 ms | 10 khung trễ trong 21,7 giây |
| Dừng sạc (sheet, xác nhận, ổ tắt) | 105 | 21,2 ms | 14% khung trễ |
| Màn chúc mừng Pro, giây đầu | 14 khung trong 1 giây | 134 ms | Giật lúc vòng sáng bung (R-46) |
| Màn chúc mừng Pro, phần còn lại, và trang Premium sau đó | 60 | 51,9 ms | Chạy đều ở 60 khung/giây (R-46) |

- **Điểm yếu chung:** một đến bốn khung đầu của mỗi lần mở trang hoặc sheet lớn. Kết hợp với đường cong dồn đầu thì thành cảm giác nhảy cảnh (R-17).
- **OnePlus ở 60 Hz:** đổi tab 36 khung, 35 khung đúng 16 ms.
- **Giảm chuyển động:** đổi tab hai lần chỉ còn 15 khung (bình thường khoảng 75 khung mỗi lần); mở trang và sheet cắt tức thì.
- **Khởi động:** `am start` 515 ms trên Xiaomi, 1,2 giây trên OnePlus, 2,1 giây khi vừa cài; sau đó là splash (R-34).
- **Chờ máy chủ:** R-04.
- **Những chỗ làm tốt:** màn chúc mừng đổi gói, bốn cảnh màn Bắt đầu (mỗi cảnh một lượt, vuốt lại phát lại), biểu đồ tự vẽ từ trái sang, viên chọn trượt giữa ba đoạn, chuyển bước khảo sát.

## Trợ năng

- **Làm tốt:** nhãn tiếng Việt đầy đủ ở thanh tab, thẻ xe ("VinFast Feliz, Chưa có biển số, pin 100 phần trăm"), vòng chọn % và bộ chọn giờ; nền mờ của sheet đọc là "Đóng"; tôn trọng Giảm chuyển động; chữ lớn không tràn khung.
- **Cần sửa:** R-03 (trang là một khối đọc, nút nguồn không có tiêu điểm riêng, nút không khai hành động bấm), R-06 (vùng chạm), R-08 (chữ ×2), R-35 (tương phản chữ phụ).
- **Ô bị khóa:** khi lưới chỉ còn một ô khóa (gói Pro), nút đọc "Sạc đêm an toàn, cần gói Ultra" có khung 328×492 dp bao cả nhóm thay vì đúng ô.
- **TalkBack thật:** đã thử chiều 23/11 trên tab Sạc pin và trang Thói quen sạc; kết quả ở R-03.
- **Chưa kiểm:** chạm đúp bằng ngón tay thật, Switch Access, Voice Access.

## Luồng sạc thật

Một phiên sạc theo giờ trên Xiaomi, tài khoản chủ app, cuối chiều 23/11. Chủ app cho phép; ổ chỉ cắm bộ sạc, không nối xe, nên ổ chỉ kéo 4 W. Số % pin dùng trong phiên (100%) là số app đang có, chưa đối chiếu với đồng hồ xe.

| Lúc | Việc | App hiện gì |
|---|---|---|
| 15:53 | Chỉnh giờ ngắt | Mặc định 6 giờ 43 phút; lùi quá tay thì báo "Giờ ngắt phải sau bây giờ ít nhất 5 phút" (R-43) |
| 15:54 | Nút nguồn, tích ô, vuốt | Sheet "100% → 100%, 18 phút, tự ngắt 16:13"; sau khi vuốt: thẻ "Đang bật sạc" có ba bước (gửi lệnh, kiểm tra an toàn và bật ổ có hẹn giờ, đọc lại) và dòng "3 giây · thường 10–20 giây" (Ảnh 45) |
| Khoảng 9 giây sau khi vuốt | Ổ được đọc lại | Thẻ ổ "Đang bật · 4 W · 230 V · 0.04 A"; thẻ "ĐANG SẠC" có đồng hồ đếm ngược và "Shelly tự ngắt sau · lúc 16:13" (Ảnh 37) |
| 15:55 | Sang Tổng quan | Viên "ĐANG SẠC · 00:17 → 100%" ở đáy; thẻ xe vẫn "Sạc ngay" (R-42, Ảnh 39) |
| 15:55 | Thông báo trên máy | "Đang sạc khoảng 100%" · "Xe chưa nhận điện · máy chủ tự tắt…" |
| 15:55 | Tắt mạng điện thoại khoảng 70 giây | "Ngoại tuyến · cập nhật lúc 15:35"; thẻ ổ "Đã kết nối · Đang đồng bộ lại"; đồng hồ đếm ngược vẫn chạy; thẻ mất kết nối che nút Dừng (R-41, Ảnh 38) |
| 15:58 | Mạng đã bật lại, mở lại Pinova | Phiên vẫn chạy, thẻ ổ về "Đã kết nối Shelly · Đang bật · 4 W" |
| 15:59 | "Dừng sạc", xác nhận | Sheet "Dừng sạc?" có lý do không bắt buộc (Ảnh 40); thẻ "Đang tắt sạc · thường 3–8 giây"; trong khoảng 6 đến 11 giây ổ về "Đang tắt · 0 W" |
| Sau đó | Lịch sử | Phiên thử không hiện (0 Wh, tự ẩn); tổng kết tháng không đổi. Không có sheet hỏi % sau sạc |

- **Làm tốt:** hai bước xác nhận trước khi bật; thẻ tiến độ nói rõ máy chủ đang làm gì và thường mất bao lâu; ổ được đọc lại sau mỗi lệnh; nút Dừng lớn, dừng xong trong khoảng 6 đến 11 giây; hẹn giờ nằm trong ổ nên mất mạng không ảnh hưởng tới việc tự ngắt; thông báo trên máy nói đúng tình trạng.
- **Cần sửa:** R-41, R-42, R-43, R-44, và R-32 (cho bật sạc khi pin đang 100%).
- **Chưa thấy trong phiên này:** sạc có xe nối vào, Sạc AI đến % tự ngắt, đổi giờ ngắt khi đang sạc, sạc xong và sheet hỏi % sau sạc, thông báo tiến độ trên màn khóa.

## Mất mạng và máy quét đồng hồ

Thử trên Xiaomi chiều 23/11 bằng cách tắt Wi-Fi và dữ liệu di động (đã bật lại).

- **Báo mất mạng:** trong vòng khoảng 16 giây, dưới tiêu đề hiện "Ngoại tuyến · cập nhật lúc 15:17" và một thẻ nổi có mặt Pinova Bot, nút "Cài đặt mạng" và "Thử lại"; thu gọn được thành một viên nhỏ (Ảnh 34).
- **Dữ liệu:** Tổng quan, Sức khỏe pin và thẻ ổ Shelly giữ số liệu cũ; thẻ ổ ghi "Đã kết nối · Đang đồng bộ lại" kèm giờ của lần đọc cuối.
- **Bật sạc:** nút nguồn ở Theo giờ mờ đi, chạm vào không mở sheet xác nhận.
- **Có mạng lại:** thẻ ổ về "Đã kết nối Shelly" trong vòng khoảng 20 giây, không cần thao tác.
- **Pinova Bot:** câu hỏi "Xem pin ở đâu?" được trả lời trong vài giây, đúng dấu tiếng Việt, kèm nút mở Tổng quan (Ảnh 36). Chữ vỡ ở R-01 vì vậy chỉ thuộc đường trả lời từ máy chủ.
- **Máy quét đồng hồ (mở khi không có mạng nên không ảnh nào gửi đi được):** khung ngắm theo hình kính đồng hồ, hai ô "PIN — Đang tìm" và "ODO — Đang tìm", nút đèn; sau khoảng 8 giây chưa đọc được thì có gợi ý nghiêng máy hoặc chụp ảnh; luôn có ba lối "Chụp ảnh", "Chọn ảnh", "Nhập tay" (Ảnh 35). Dưới khung và trong thẻ gợi ý có hai câu nhắc khác nhau hiện cùng lúc.
- **Cần sửa:** R-40; mất mạng giữa lúc đang sạc thì có R-41 (xem mục "Luồng sạc thật").

## Nội dung và lượng chữ

Cách đo: đếm số tiếng (âm tiết) của mọi chữ hiện ở màn đầu của 104 màn, lấy từ cây trợ năng, bỏ thanh tab và nút lùi. Tiếng Việt đếm theo tiếng nên con số cao hơn cách đếm từ của tiếng Anh khoảng một phần ba. Mốc tôi dùng để so: màn thao tác nên dưới khoảng 60 tiếng ở màn đầu và không có khối chữ liền nào quá 25 tiếng; màn để đọc thì được dài.

| Trang | Tiếng ở màn đầu | Khối dài nhất | Nhận xét |
|---|---|---|---|
| AI cá nhân (có dữ liệu) | 212 | 54 | Nhiều chữ nhất app, phần lớn là số kỹ thuật |
| Mẹo nhỏ | 194–200 | 48–56 | Trang để đọc, chấp nhận được |
| Hướng dẫn sử dụng | 162–194 | 38 | Trang để đọc |
| Sạc đêm (tài khoản mới) | 133 | 37 | Bốn thẻ thông báo xếp chồng |
| AI cá nhân (tài khoản mới) | 129–130 | 57 | Chưa có gì để xem vẫn dài |
| Sheet Pinova Bot lần đầu | 129 | 26 | Thẻ chào ba mục trước khi chat được |
| Pinova Bot đang nhớ gì | 99–121 | 37 | Trang để đọc |
| Theo giờ | 111 | 48 | Hướng dẫn và ghi chú an toàn nằm trước nút nguồn |
| Giám sát sạc | 111 | 49 | Đoạn mở đầu bốn dòng |
| Sạc AI | 92–106 | 50–59 | Hướng dẫn hai núm và cảnh báo số cũ |
| Tab Cài đặt, tab Tiện ích | 80–116 | 13–15 | Nhiều mục nhưng câu ngắn, dễ quét |
| Tổng quan (tài khoản mới) | 70 | | Vừa phải |
| Màn trống (Sức khỏe pin, Thông báo) | 30–34 | 15–25 | Gọn, nhưng thiếu lối đi tiếp (R-12) |

- **Nội dung có hợp lý không:** phần lớn là có. Chữ nói đúng việc, trung thực, giọng thân thiện; các trang trợ giúp, mẹo và hướng dẫn viết tốt.
- **Chỗ nhiều chữ sai nơi:** hai tab người dùng mở mỗi ngày (Sạc AI, Theo giờ) bắt đầu bằng khoảng 100 tiếng giải thích, trong đó có một khối 48 đến 59 tiếng, trước khi tới điều khiển chính. Đưa phần giải thích vào nút "i", hoặc chỉ hiện ở vài lần đầu.
- **AI cá nhân:** trang nhiều chữ và nhiều số nhất, kể cả khi chưa có dữ liệu. Tài khoản mới vẫn thấy nút "Huấn luyện lại từ đầu" dù chưa huấn luyện gì.
- **Người mới có hiểu không:** các câu mời hành động thì rõ ("Nhập % pin trên đồng hồ xe", "Có số này app mới ước tính được quãng đường và thời gian sạc"). Chỗ khó hiểu là thuật ngữ (R-24) và các con số điều kiện không thống nhất.
- **Năm con số cho cùng một câu hỏi "sạc bao nhiêu lần thì có kết quả":**
  - Thói quen sạc: "Cần ít nhất 3 lần sạc trong 60 ngày".
  - Giám sát sạc: "Đang học mức sạc của xe (0/10 lần sạc)" và "Cần ít nhất 3 lần sạc qua ổ Shelly".
  - AI cá nhân: "Đang học · 0/5 lần sạc", "0 trên 2 lần sạc mới cần để huấn luyện", "AI nâng cao cần 30 lần sạc".
  - Đề xuất: một thanh tiến độ chung ở Tổng quan ("Đã có 0 trên 3 lần sạc đầu tiên"), các trang khác dẫn về đó.
- **Chữ lặp:** việc nhập % pin được mời ở hai chỗ trên Tổng quan; ổ Shelly được mời thiết lập ở Tổng quan, Theo giờ (hai lần) và Trợ giúp; thẻ mất kết nối nói một ý hai lần (R-40).

## Hành trình người dùng mới

| Bước | Thấy gì | Vấn đề |
|---|---|---|
| Mở app lần đầu | Hơn 1 giây màn đen, khoảng 3 giây logo | R-34 |
| Màn Bắt đầu | 4 cảnh đẹp, nói rõ ổ Shelly mua riêng | Màu rực không gặp lại ở gói Free |
| Đăng ký | 5 ô, độ mạnh mật khẩu, lỗi rõ | Ô đồng ý dài ba dòng |
| Khảo sát | 9 bước, hơn nửa bỏ qua được | R-19; "Hoàn tất" chờ hơn 7 giây (R-04) |
| Hướng dẫn | 4 bước ngay sau khảo sát | R-10 |
| Tổng quan | "— %", ba lời mời | R-11, R-07 |
| Tab Sạc pin | Hướng dẫn 3 bước, rồi vòng 100% bị khóa | R-02 |
| Tiện ích | 9 ô, 2 ô khóa | R-12 |
| Trợ giúp | "Có 1 lỗi cần xử lý" | R-33 |

Sheet nhập % pin ở Tổng quan (quét trước, gõ tay sau, câu quyền riêng tư ngắn) là điểm tốt nhất của hành trình này; nên là việc đầu tiên app dẫn tới.

## Nhận xét theo màn

- **Màn Bắt đầu:** minh họa và nhịp tốt. Cân nhắc dùng lại một phần bảng màu này cho Free.
- **Đăng nhập, Đăng ký:** gọn, lỗi rõ; ở màn rộng 400 dp cả form đăng ký vừa một màn.
- **Khảo sát:** giọng thân thiện, tôn trọng quyền bỏ qua. Sửa R-19, thêm câu hỏi % pin.
- **Tổng quan:** thẻ xe đẹp nhưng cao khoảng 478 dp, hơn nửa màn hình. Sửa R-11, R-07, R-09. Tùy chỉnh khối bị máy mới ghi đè (R-58); ba kiểu khác thiếu chức năng của kiểu Luxe (R-61).
- **Sạc AI:** vòng chiếm hết màn đầu, mức 80/90/100% và nút dự đoán phải cuộn; hai núm trên một vòng phải đọc hướng dẫn mới hiểu. Sửa R-02, R-05.
- **Theo giờ:** giờ lớn, nút − + rõ. Sửa R-14, R-32, R-03, R-43; bớt chữ đầu trang (R-45).
- **Sheet xác nhận sạc:** thiết kế an toàn tốt. Canh phải cột giá trị.
- **Thẻ đang sạc và sheet Dừng:** rõ, đủ số đo, nút Dừng lớn. Sửa R-41, R-44.
- **Lịch sử:** thẻ phiên tốt. Sửa R-06 và R-39.
- **Chi tiết phiên:** giàu thông tin. "Sửa % đã nhập" không nên là nút chính; ô đầu của lưới có viền màu như đang chọn mà không rõ lý do; sửa nhãn trục.
- **Trung tâm thông báo:** màn trống tốt. Sửa R-26; thẻ cao khoảng 125 dp nên mỗi màn chỉ được 4 đến 5 mục.
- **Tiện ích:** 9 ô giống nhau, chỉ 2 ô có số sống; ô Lộ trình lẻ hàng. Cho mỗi ô một con số.
- **Sức khỏe pin:** biểu đồ theo tháng tốt; cách tính có khoảng sai số và nhiều test. Sửa R-27, R-62, R-56; nửa dưới màn trống.
- **Thói quen sạc:** bản đồ giờ cắm sạc hay. 8 ô số cùng trọng lượng, số đáng lo không được nhấn; sửa R-03, R-52, R-53, R-64.
- **Giám sát sạc:** đầy đủ. Sửa R-47 trước, rồi R-55, R-66, R-30, R-23 (cột lệch).
- **Sạc đêm:** gọn; khi không hẹn được thì giải thích thay cho nút, làm tốt. Sửa R-54, R-69; mỗi đêm phải hẹn lại, chưa có lặp lại.
- **Lộ trình:** điều kiện dễ hiểu, kết quả có khoảng sai số, tìm địa điểm không dấu được. Sửa R-29, R-49, R-50, R-63.
- **AI cá nhân:** trung thực. Sửa R-48, R-56, R-28 và R-45; nút xóa dữ liệu cùng cỡ với nút chính, nằm cuối trang, nhãn dùng chữ "model".
- **Bảo dưỡng:** ô số ODO đẹp, màu trạng thái đúng; sổ ghi chi phí, có Hoàn tác, đề xuất mốc kế tiếp. Sửa R-57, R-65. Nút nổi "Thêm mốc" trùng việc với nút trong thẻ trống; chip thứ tư bị cắt ở mép.
- **Thành tựu:** giàu hình ảnh, tiến độ rõ. Sửa R-18, R-51, R-67, R-03.
- **Mẹo nhỏ:** nội dung cụ thể, hữu ích. Thẻ lồng trong thẻ ở "Mẹo hôm nay"; hai mẹo về sạc đầy nói khác nhau (R-52).
- **Cài đặt:** sửa R-20, R-13.
- **Hồ sơ:** đủ thông tin. Dòng "Mã tài khoản" hiện mã thô; email dài ngắt giữa chữ.
- **Xe của tôi:** ba nút tròn chỉ có icon; nhãn "Sức khỏe pin · ODO" gộp hai giá trị. Trang thông số xe: sửa R-59 (viền xanh ngọc), R-60.
- **Sạc thông minh Shelly:** sửa R-25, R-12; thêm "đọc lần cuối lúc nào" và tên xe gắn với ổ.
- **Giao diện:** nội dung tốt nhất của phần cài đặt. Sửa R-23 (ô cao không bằng nhau), đưa lên tầng trên.
- **Cài đặt Pinova Bot, bộ nhớ:** câu ví dụ cho từng giọng là điểm hay. Sửa R-37.
- **Trợ giúp:** giữ nguyên cách làm. Sửa R-33.
- **Premium:** rõ, có thứ bậc. Sửa R-15.
- **Pinova Bot:** bố cục chat tốt, có ô gợi ý và hàng thao tác dưới câu trả lời. Sửa R-01 trước mọi thứ khác; người mới phải qua hướng dẫn 2 bước và thẻ chào mới chat được.

## Đề xuất theo thứ tự ưu tiên

1. **Sửa bốn lỗi nặng:** R-01 (một dòng mã và một test), R-41 (nút Dừng không bị che khi mất mạng), R-47 (thiếu trường quyền học thì coi là bật, kèm một test) và R-02 cùng R-07 (một quy tắc "chưa có số thì hiện —"). Làm cho hai test đang lỗi xanh lại (R-59).
2. **Một lượt trợ năng:** R-03, R-06, R-13, R-14, rồi thử lại bằng TalkBack (chạm đúp thật) và Switch Access.
3. **Đường vào của người mới:** khảo sát còn mẫu xe (có tìm kiếm), % pin và ODO bằng quét, có ổ Shelly hay chưa; thay 14 bước hướng dẫn bằng một thẻ "Việc tiếp theo"; chế độ "chưa có ổ Shelly" (R-10, R-11, R-12, R-19, R-33).
4. **Chờ và khởi động:** chữ tiến độ sau 2 giây, tra log máy chủ, rút splash khi đã đăng nhập (R-04, R-34).
5. **Màu theo gói:** dấu hiệu riêng cho Pro, trạng thái bật có độ đặc ở Free, một kiểu "đang chọn", giữ màu vàng cho cảnh báo (R-16, R-25, R-36).
6. **Chuyển động:** đường cong và thời lượng chuyển trang, nền màn chúc mừng, giây đầu bị giật của màn chúc mừng (R-17, R-21, R-46).
7. **Cấu trúc và nhất quán:** Cài đặt phẳng hơn, một sheet nhập % pin, một nút chính mỗi màn, kết quả Lộ trình lên trên (R-20, R-27, R-29, R-31).
8. **Câu chữ:** một bảng thuật ngữ cho tên gọi và đơn vị; rà các câu ở R-24, R-28, R-30, R-37, R-44; bớt chữ ở hai tab sạc và AI cá nhân, thống nhất các con số điều kiện (R-45).
9. **Chữ lớn và bố cục nhỏ:** R-08, R-09, R-22, R-23, R-39, R-40, R-42, R-43.
10. **Dữ liệu và đồng bộ giữa các máy:** hộp xóa dữ liệu AI nói đủ và giữ cài đặt cảnh báo (R-48); Thành tựu không xóa sổ theo giới hạn gói và ghi gộp ngày mở khóa (R-51, R-18); tùy chỉnh Tổng quan không để máy mới ghi đè (R-58); chọn rõ thứ gì lưu theo tài khoản (R-68); đăng xuất hủy nhắc đã hẹn (R-53).
11. **Một quy tắc cho mỗi việc:** sạc đầy bao lâu một lần (R-52); "đêm" là mấy giờ (R-64); số nào là "Sức khỏe pin" (R-61); lịch bảo dưỡng theo đúng dòng xe (R-57).
12. **Tùy chọn phải có tác dụng, lời báo phải đúng:** thời tiết "Nóng" (R-49); thẻ Cài đặt cảnh báo khi cảnh báo chưa gửi (R-55); "Nhắc lúc 21 giờ" và giờ bật đã qua ở Sạc đêm (R-54); chuyến bị loại (R-50); tắt quyền học (R-56); số cũ ở Sức khỏe pin (R-62).
13. **Việc nhỏ từ đợt rà mã:** R-60, R-63, R-65, R-66, R-67, R-69, R-70.

## Đính chính so với bản tóm tắt gửi sáng 23/11

- **Chip lọc ở Lịch sử sạc đạt 48 dp.** Con số 40 dp trước đó lấy từ một chip bị cắt ở mép vùng cuộn. Chỉ chip lọc ở Bảo dưỡng là 40 dp.
- **Chip lọc Lịch sử "trong một nhóm chọn một":** sai. Đã thử chiều 23/11: có hai chiều lọc, một chiều chọn một và một chiều bật tắt riêng (R-39).
- **Công tắc ở gói Free:** không phải "chỉ khác vị trí núm"; bật và tắt còn khác độ sáng của rãnh và núm, nhưng không có màu.
- **Chữ phụ trên thẻ:** số ước tính 4,1:1 nay đã đo trên ảnh là 4,30:1 ở phần sáng nhất, từ 4,5:1 trở lên ở các vùng khác.
- **Splash trên Xiaomi:** đo được khoảng 4,7 giây, không phải 4,2 giây.
- **Trợ năng:** "một khối đọc" đã thấy trên máy bằng TalkBack ở Thói quen sạc và có căn cứ trong mã cho hai trang còn lại. Phát hiện 17 chỗ nút không khai hành động bấm vẫn đúng về mã, nhưng dự đoán "TalkBack không bấm được" là sai với các nút đã thử; R-03 hạ từ Cao xuống Trung bình (bản trưa 23/11 của file này còn ghi mức Cao).
- **Giờ thử TalkBack và mất mạng:** là chiều 23/11 (khoảng 15:10–15:30 theo đồng hồ máy); bản trước của file này ghi nhầm là tối.
- **Ô email (R-38):** đã loại. Mã khai đúng kiểu bàn phím email và tắt tự sửa (`features/auth/login_screen.dart:164, 178`, `features/auth/register_screen.dart:198, 200`); "ex" thành "ẽ" chỉ do cách gõ qua adb.
- **Thẻ hồ sơ (R-13):** không phải lúc nào chạm giữa thẻ cũng mở Premium; chỉ khi viên gói nằm giữa thẻ.
- **Mất mạng "xử lý tốt":** vẫn đúng khi không sạc; khi đang sạc thì có R-41.

## Chưa kiểm được

- **Trợ năng:** chạm đúp bằng ngón tay thật với TalkBack, Switch Access, Voice Access.
- **Máy quét đọc đồng hồ thật:** khóa số, tự zoom, độ chính xác. Sau 2,5 giây chưa khóa được số, app gửi ảnh vùng ngắm lên máy chủ (`features/ai/dashboard_scan_screen.dart:193–198, 538–586`), nên tôi chỉ mở máy quét khi đã tắt mạng và chỉ xem giao diện; phần đọc số cần chủ xe chĩa máy vào đồng hồ.
- **Sạc có xe nối vào:** phiên thử chỉ cắm bộ sạc (4 W). Chưa thấy: Sạc AI đến % tự ngắt, đổi mục tiêu hay giờ ngắt khi đang sạc, sạc xong và sheet hỏi % sau sạc, thông báo tiến độ trên màn khóa, và bấm Dừng khi mất mạng (nút bị che, R-41).
- **Mất mạng trên trang chưa từng tải dữ liệu.**
- **Pro và Ultra khi đã có dữ liệu sạc trên tài khoản mới:** hai tài khoản test không có ổ Shelly nên chỉ xem được các màn ở trạng thái chưa có dữ liệu; các màn có dữ liệu mới thấy ở gói Ultra của chủ app.
- **Free trên Xiaomi (400 dp):** gói Free chỉ xem trên OnePlus (360 dp).
- **iOS, máy cấu hình thấp, màn nhỏ 320 dp.**
- **OnePlus:** chuyển động chỉ soi được khoảng 5 khung/giây.
- **Các mục R-47 đến R-70 mới có căn cứ trong mã, chưa thấy trên máy:**
  - Cần tài khoản có ổ Shelly và dữ liệu sạc (tài khoản chủ app trên Xiaomi): lần sạc đầu của tài khoản mới (đường thứ hai của R-47), nhắc "Đến giờ sạc xe" (R-53), ổ bật ngay khi vuốt hẹn lúc không đủ giờ (R-54; dòng ước tính đã thấy, còn việc bật ổ cần chủ app đồng ý), hai số Sức khỏe pin ở kiểu "Đồng hồ xe" (R-61), số cũ (R-62), "Tôi đã thêm pin" (R-55).
  - Cần hai máy cùng một tài khoản: tùy chỉnh Tổng quan bị ghi đè (R-58).
  - Tài khoản test làm được nhưng chưa làm: chuyến bị loại (R-50), thêm xe Dat Bike rồi mở Bảo dưỡng (R-57), Sửa rồi Lưu ở thông số xe (R-60), "Hoàn tác" sau khi ghi đã làm (R-65), nhắc còn sau khi đăng xuất (R-53).
  - Cần tài khoản Free có phiên sạc cũ hơn 30 ngày: tiến độ Thành tựu lùi (R-51).
  - Vòng chạy kế hoạch Sạc đêm trên worker (R-69) chưa được chạy thử. Cờ `CHARGE_ANOMALY_WARNINGS` là theo lời chủ app, tôi không đọc cấu hình production.
- **Phạm vi đọc mã:** đọc kỹ phần logic của chín tiện ích, các mô hình tính (quãng đường, thời gian sạc, hao pin theo lộ trình), tùy chỉnh Tổng quan, Giao diện, gói, thông số xe và các điểm nối với máy chủ. Đêm 23/11 đọc thêm bộ điều khiển sạc (`smart_charging_controller.dart`: bật, dừng, bật và tắt theo giờ, đổi mục tiêu, đổi giờ ngắt, xác nhận % sau sạc), kết quả ở R-71. Vẫn chưa đọc: phần tạo dự đoán của bộ điều khiển sạc, phần lớn màn Lịch sử (mới đọc cách tải và lọc), sheet Pinova Bot và máy chủ của Bot, luồng thanh toán, thiết lập Shelly và khảo sát; các phần này mới được kiểm trên máy ở những đợt trước.

## Việc đã làm trên máy và tài khoản

- **Tài khoản test** `pinova.qa.20261122@example.com` (trên Firebase thật; mật khẩu đã gửi cho chủ app trong phiên làm việc, không ghi vào repo): một xe VinFast Feliz S; đã dùng mã `PINOVA2` rồi `PINOVA1`, đang là Ultra tới 23/11/2027; đã gửi 1 tin cho Pinova Bot. Cờ `plan_seen_v1` lưu trên OnePlus bị sửa một lần để phát lại màn chúc mừng.
- **OnePlus:** app được gỡ và cài lại (chủ app cho phép), tài khoản chính đã đăng xuất trên máy này, máy đang ở tài khoản test.
- **Hai lần chạm nhầm trên OnePlus khi còn ở tài khoản chính (22/11):** vài lệnh chạm rơi vào app Cài đặt của máy (đã kiểm, không cài đặt nào đổi); một lệnh mở hộp "Xóa dữ liệu AI cá nhân?" (đã đóng, không xóa; kiểm lại trên Xiaomi ngày 23/11 vẫn 12 lần sạc và 77 chuyến đã học).
- **Thành tựu của tài khoản chính:** OnePlus đã mở khóa "Mạch năng lượng" với ngày 22/11 và theo mã đã ghi bản tóm tắt lên máy chủ (R-18); chưa kiểm Firestore.
- **Xiaomi (tài khoản chính), ngày 23/11:**
  - Gửi 1 tin thử cho Pinova Bot; đoạn chat này còn trong lịch sử chat trên máy.
  - Mở sheet xác nhận sạc và bộ chọn giờ rồi bấm Hủy; ổ vẫn "Đang tắt · 0 W" trước và sau.
  - Gõ 20 km ở Lộ trình để xem kết quả, không lưu.
  - Đổi tạm cỡ chữ hệ thống (1,3 và 2,0) và thang chuyển cảnh (0) rồi trả về 1.0; đã đọc lại để xác nhận.
  - Gửi phím đánh thức định kỳ để màn hình không tắt.
  - Trạng thái kiểm lần cuối: Pinova ở tab Tổng quan, ổ "Đang tắt · 0 W", cỡ chữ và ba thang chuyển cảnh đều 1.0, không còn file tạm trên máy. Vài phút sau máy rời adb nên không kiểm lại được lần nữa.
- **Xiaomi (tài khoản chính), chiều 23/11:**
  - Bật TalkBack tạm qua adb vài lượt rồi tắt; lần bật đầu màn hướng dẫn của TalkBack tự mở và đã được đóng. Tạo bàn phím và màn cảm ứng ảo để gửi thao tác; chúng tự mất khi lệnh kết thúc.
  - Tắt Wi-Fi và dữ liệu di động hai lượt (mỗi lượt vài phút) rồi bật lại.
  - Khi thử nút: giờ ngắt nháp ở Theo giờ và tháng đang xem ở Lịch sử đổi vài lần; bộ lọc Lịch sử được chạm rồi đặt lại "Tất cả". Không lưu, không gửi lệnh nào tới ổ.
  - Hỏi Pinova Bot 1 câu khi mất mạng (trả lời trên máy, còn trong lịch sử chat). Tổng cộng 3 tin trong cả đợt, đúng mức đã thỏa thuận.
  - Mở máy quét đồng hồ khoảng 11 giây khi không có mạng; không chụp, không lưu.
  - Mở trang Hồ sơ để xem (chạm mép phải thẻ hồ sơ thì vào đúng trang); không sửa.
  - **Sự cố lúc 15:21:** một phím Back gửi nhầm khi app đang ở gốc tab Tổng quan làm Pinova thoát ra, Chrome (app mở trước đó) hiện lên. Các lệnh kế tiếp có chốt kiểm tra đều bị chặn; một lệnh ẩn bàn phím không có chốt có thể đã gửi thêm một phím Back vào Chrome nếu bàn phím đang mở (không kiểm lại được). Theo log hệ thống, vài giây sau Pinova được mở lại từ màn hình chính; tôi không gửi lệnh mở nào ở bước đó, nên nhiều khả năng do người cầm máy. Không cài đặt nào đổi.
  - Trạng thái kiểm lần cuối: Pinova ở tab Tổng quan, ổ "Đang tắt · 0 W", TalkBack tắt, Wi-Fi và dữ liệu bật, cỡ chữ và thang chuyển cảnh 1.0, không còn file tạm hay thiết bị ảo.
- **Xiaomi, cuối chiều 23/11 (15:50–17:20):**
  - **Phiên sạc thử trên tài khoản chính** (chủ app cho phép; ổ chỉ cắm bộ sạc): bật 15:54, dừng 15:59, ổ "Đang tắt · 0 W" đã đọc lại nhiều lần. Phiên không hiện trong Lịch sử nên không cần ẩn. Số % xác nhận lúc bật (100%) là số app đang có, chưa đối chiếu đồng hồ xe.
  - Tắt Wi-Fi và dữ liệu khoảng 70 giây giữa phiên rồi bật lại. Một lệnh chạm vào chỗ nút "Dừng sạc" lúc mất mạng đã mở app Cài đặt mạng của máy (R-41); tôi không đổi gì trong đó và đưa Pinova về trước.
  - **Đăng xuất tài khoản chính trên Xiaomi** (chủ app cho phép) và đăng nhập tài khoản test đầu (Ultra) để chụp. Sau đó đăng xuất và **tạo tài khoản test thứ hai** `pinova.qa.pro.20261123@example.com` (cùng mật khẩu với tài khoản test đầu): một xe VinFast Feliz S, đã dùng mã `PINOVA2`, đang là Pro. Xiaomi đang ở tài khoản này; chủ app cần tự đăng nhập lại tài khoản chính.
  - **Thông báo Messenger:** hai lần lệnh chạm vào đoạn "Lịch sử" rơi vào một thông báo nổi của Messenger vừa hiện ra và mở đoạn chat đó. Không gõ, không gửi gì; tin trong đoạn chat có thể đã bị đánh dấu đã xem. Vài ảnh chụp tạm (các ảnh `u_night` trong thư mục tạm) dính nội dung thông báo; chủ app chọn giữ nguyên, các ảnh này không nằm trong thư mục bằng chứng.
  - Tạm tắt thông báo nổi (`heads_up_notifications_enabled`) trong phần Pro rồi bật lại; đã đọc lại là 1.
  - Trên tài khoản test đầu, bộ lọc Lịch sử bị chạm nhầm một lần ("Sạc AI") và đã về "Tất cả".
  - Trạng thái kiểm lần cuối: Pinova ở Tổng quan (tài khoản test thứ hai, gói Pro), TalkBack tắt, Wi-Fi và dữ liệu bật, cỡ chữ và thang chuyển cảnh 1.0.
- **OnePlus, tối 23/11 (20:25–20:55 theo đồng hồ máy), tài khoản test đầu (Ultra):**
  - Lộ trình: tìm và chọn Dinh Độc Lập đến Chợ Bến Thành, nhập 50% pin (chỉ là số nháp trong màn, không lưu), đổi thời tiết qua lại. Không ghi chuyến.
  - Giám sát sạc: đổi Độ nhạy sang "Nhạy" và tắt "Sạc chập chờn" (đã lưu lên máy chủ). Hệ quả là quyền học của xe test bị tắt (R-47).
  - AI cá nhân: bấm "Xóa model & dữ liệu cá nhân" trên tài khoản test (xe này chưa có dữ liệu học). Sau đó quyền học bật lại và Giám sát sạc về mặc định (R-48), nên không còn gì phải trả lại.
  - Giao diện: đổi kiểu Tổng quan sang "Đồng hồ xe", "Gọn", "Tối giản" để chụp, rồi trả về "Luxe".
  - Hướng dẫn hai bước của tab Tiện ích tự hiện lần đầu và đã được bấm "Hoàn tất". Sheet Pinova Bot còn mở từ đợt trước và đã được đóng.
  - Bật giữ màn hình sáng khi cắm USB trong lúc kiểm, đã tắt lại. Lệnh tắt thông báo nổi bị máy từ chối nên không đổi gì.
  - Trạng thái cuối: Pinova ở Tổng quan, kiểu Luxe, tài khoản test đầu.
- **OnePlus, tối 23/11 (21:30–21:50 theo đồng hồ máy), tài khoản chủ app** (chủ app tự đăng nhập lại trên máy này): chỉ xem Thói quen sạc, Giám sát sạc và Sạc đêm. Ở Sạc đêm tôi kéo thanh pin về 40% và đổi giờ thức sang 22:30 để đọc dòng ước tính; đó là số nháp trên màn, tôi không vuốt hẹn và đã thoát ra. Không lưu, không đổi cài đặt nào, không bật hay tắt sạc. Trạng thái cuối: Pinova ở Tổng quan, đã tắt giữ màn hình sáng.
- **Máy tính, tối 23/11:** chạy `flutter analyze`, `flutter test` và `pytest` trên mã hiện tại (log ở `%TEMP%\pinova_review\baseline\`); chạy `repro_consent_reset.py` với kho dữ liệu giả, không gọi mạng.
- **Repo:** thêm file này, cập nhật mục 170 của `PROJECT_STATUS.md` và một ghi chú QA 170 trong `AGENTS.md`. Không đổi mã nguồn. Bản build ở `app/build/app/outputs/flutter-apk/app-profile.apk`.
- **Dữ liệu tạm:** `%TEMP%\pinova_review` (hơn 1 GB ảnh gốc, clip, ghi chú, `repro_sse_encoding.py` và `repro_consent_reset.py`), xóa được.

## Phụ lục: ảnh bằng chứng

Các ảnh nằm ở `app/qa-evidence/qa170/` (đường dẫn tính từ gốc repo).

| Ảnh | File | Nội dung |
|---|---|---|
| 01 | `01-ba-goi-tong-quan.jpg` | Tổng quan ở Free, Pro, Ultra |
| 02 | `02-bot-vo-chu.jpg` | Pinova Bot trả lời vỡ chữ |
| 03 | `03-sac-ai-100-gia.jpg` | Sạc AI, tài khoản mới: 100% và các nút bị khóa |
| 04 | `04-vong-chon-vet-noi.jpg` | Vệt nối màu trên vòng chọn % |
| 05 | `05-tong-quan-free-lan-dau.jpg` | Tổng quan Free lần đầu |
| 06 | `06-khao-sat-chon-xe.jpg` | Khảo sát: bước đầu và danh sách mẫu xe |
| 07 | `07-man-bat-dau.jpg` | Ba trong bốn cảnh màn Bắt đầu |
| 08 | `08-huong-dan-che-noi-dung.jpg` | Hướng dẫn tab Sạc pin |
| 09 | `09-theo-gio-free.jpg` | Theo giờ, tài khoản mới |
| 10 | `10-lich-su-trong.jpg` | Lịch sử trống |
| 11 | `11-giam-sat-free.jpg` | Giám sát sạc ở Free |
| 12 | `12-bao-duong-free.jpg` | Bảo dưỡng khi chưa có ODO |
| 13 | `13-tro-giup-free.jpg` | Trợ giúp trên app vừa cài |
| 14 | `14-premium-free.jpg` | Trang Premium với người dùng Free |
| 15 | `15-chuc-mung-doi-goi.jpg` | Màn chúc mừng đổi gói, lộ nền phía sau |
| 16 | `16-mo-app-lan-dau.jpg` | Chuỗi khung mở app lần đầu |
| 17 | `17-chuyen-trang-120hz.jpg` | Chuỗi khung chuyển trang |
| 18 | `18-xac-nhan-sac.jpg` | Sheet xác nhận bắt đầu sạc |
| 19 | `19-dang-bat-sac-som.jpg` | "Đang bật sạc…" khi sheet vừa mở |
| 20 | `20-chu-x2-tong-quan.jpg` | Tổng quan ở cỡ chữ ×2 |
| 21 | `21-chu-x2-sac-pin.jpg` | Sạc pin ở cỡ chữ ×2 |
| 22 | `22-chu-x2-lich-su-tien-ich.jpg` | Lịch sử và Tiện ích ở cỡ chữ ×2 |
| 23 | `23-giao-dien-ultra.jpg` | Màn Giao diện ở Ultra |
| 24 | `24-shelly-da-ket-noi.jpg` | Ổ Shelly đã kết nối |
| 25 | `25-ai-ca-nhan.jpg` | AI cá nhân |
| 26 | `26-lo-trinh-ket-qua.jpg` | Lộ trình và thẻ kết quả |
| 27 | `27-giam-sat-ultra.jpg` | Giám sát sạc ở Ultra |
| 28 | `28-chi-tiet-phien.jpg` | Chi tiết phiên sạc |
| 29 | `29-sheet-chon-xe.jpg` | Sheet chọn xe, hai thanh nắm |
| 30 | `30-giao-dien-pro.jpg` | Màn Giao diện ở Pro |
| 31 | `31-the-ho-so-cham-giua.jpg` | Thẻ hồ sơ, điểm chạm mở Premium |
| 32 | `32-premium-goi-dang-dung.jpg` | Trang Premium khi Ultra đang dùng |
| 33 | `33-chu-x2-cai-dat.jpg` | Tiện ích và Cài đặt ở cỡ chữ ×2 |
| 34 | `34-mat-mang.jpg` | Mất mạng: Tổng quan, Theo giờ, Sức khỏe pin |
| 35 | `35-may-quet-mat-mang.jpg` | Máy quét đồng hồ (mở khi không có mạng) |
| 36 | `36-bot-che-do-co-ban.jpg` | Pinova Bot trả lời ở chế độ cơ bản |
| 37 | `37-dang-sac.jpg` | Thẻ đang sạc (Theo giờ) |
| 38 | `38-nut-dung-bi-che.jpg` | Đang sạc, mất mạng: thẻ mất kết nối che nút Dừng |
| 39 | `39-tong-quan-luc-sac.jpg` | Tổng quan lúc đang sạc |
| 40 | `40-sheet-dung-sac.jpg` | Sheet "Dừng sạc?" |
| 41 | `41-chuc-mung-pro.jpg` | Chuỗi khung kích hoạt và màn chúc mừng Pro |
| 42 | `42-ultra-tai-khoan-moi.jpg` | Tổng quan gói Ultra trên tài khoản mới |
| 43 | `43-ultra-moi-sac-ai.jpg` | Sạc AI gói Ultra trên tài khoản mới: vẫn 100% |
| 44 | `44-pro-cac-man.jpg` | Tám màn gói Pro trên tài khoản mới |
| 45 | `45-the-tien-do-bat-tat.jpg` | Thẻ tiến độ lúc bật sạc và lúc tắt sạc |
| 46 | `46-lo-trinh-thoi-tiet.jpg` | Lộ trình: Khô ráo 80 km, Nóng 80 km, Lạnh 73 km |
| 47 | `47-lo-trinh-quang-ngan.jpg` | Lộ trình: "0% · 0–0% tùy đường"; sheet nhập % pin mở ở 100% |
| 48 | `48-quyen-hoc-bi-tat.jpg` | Giám sát sạc sau khi đổi cài đặt; AI cá nhân: quyền học tắt, rồi bật lại sau khi xóa |
| 49 | `49-xoa-du-lieu-ai.jpg` | Hộp xóa dữ liệu AI; Giám sát sạc về mặc định; Sạc đêm "Nhắc lúc 21 giờ" |
| 50 | `50-ba-kieu-tong-quan.jpg` | Tổng quan kiểu Đồng hồ xe, Gọn, Tối giản |
| 51 | `51-sac-dem-gio-bat-da-qua.jpg` | Sạc đêm, tài khoản chủ app: dòng ước tính với giờ thức 06:30 và 22:30 (lúc 21:45) |
| 52 | `52-thoi-quen-giam-sat-tai-khoan-chinh.jpg` | Thói quen sạc (điểm 75, số 60 ngày) và Giám sát sạc (0/10, điểm 86) của tài khoản chủ app |
