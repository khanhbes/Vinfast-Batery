import 'package:shared_preferences/shared_preferences.dart';

/// One Pinova Bot release, in the owner's words.
class BotRelease {
  const BotRelease(this.version, this.date, this.changes);
  final String version;
  final String date;
  final List<String> changes;
}

/// QA 163 (owner's choice): Pinova Bot has its own version, shown in Giới
/// thiệu with what changed. Raise [current] and add a release on top of
/// [releases] whenever the bot changes (AGENTS.md).
abstract final class PinovaBotRelease {
  static const current = '3.5.0';

  static const releases = <BotRelease>[
    BotRelease('3.5.0', '02/12/2026', [
      'Hỏi về Giám sát sạc: Bot nói xe đang được học hay đã được theo dõi, các cảnh báo gần đây và cài đặt của xe; điểm từng phiên sạc cho gói Pro, Ultra.',
      'Hỏi về bảo dưỡng: Bot đọc các mốc đã quá hạn hoặc sắp đến hạn theo km và ngày hẹn; lịch chuẩn VinFast cho dòng Feliz.',
      'Bot mở được Tiện ích, Giám sát sạc và AI cá nhân.',
      'Khi mất mạng hay hết lượt tin, chế độ cơ bản trả lời theo cùng hướng dẫn và mẹo nhỏ của Bot, hợp với loại pin của xe.',
      'Bong bóng nhắc việc vừa xảy ra: sạc xong, cảnh báo của Giám sát sạc, mốc bảo dưỡng đến hạn; tối đa một lần mỗi 30 phút, 5 lần mỗi ngày, không hiện ở tab Sạc pin.',
      'Bấm 👍 hay 👎 dưới câu trả lời giờ gửi về Pinova kèm phiên bản Bot, công cụ Bot đã dùng và thời gian trả lời, không kèm chữ.',
      'Khi bấm 👎, bạn chọn có gửi kèm câu hỏi và câu trả lời đó không (mặc định không); đánh giá lưu 90 ngày rồi xóa.',
      'Bot biết thẻ trước đó bạn đã xác nhận, đã hủy hay app chưa làm được, nên không hỏi lại hay báo xong nhầm.',
    ]),
    BotRelease('3.4.0', '01/12/2026', [
      'Bot biết đúng gói bạn đang dùng và không còn mời nâng cấp nhầm.',
      'Hỏi "quên mật khẩu thì làm sao" được trả lời; chỉ tin nhắn có mật khẩu hay mã thật mới bị chặn.',
      'Nhờ hai việc trong một câu (ví dụ cập nhật % pin rồi sạc đến 80%): Bot làm lần lượt từng việc.',
      'Hỏi về xe đặt tên riêng hay xe chưa lưu biển số không còn bị hỏi lại nhầm.',
      'Báo nguy hiểm khi bạn tả ổ cắm nóng hay có mùi khét; "khói bụi" không còn bị coi là cháy.',
      'Bot biết thêm Giám sát sạc, Thói quen sạc, AI cá nhân, Mẹo nhỏ, quên mật khẩu và xóa tài khoản; Sức khỏe pin trả lời cho mọi gói.',
      'Mỗi phiên sạc tối đa 7 giờ, Bot nói rõ khi bạn xin dài hơn; Bot luôn trả lời bằng tiếng Việt.',
    ]),
    BotRelease('3.3.2', '26/11/2026', [
      'Hỏi "theo dõi pin" thì Bot mở Sức khỏe pin; tên các màn khớp với app (Ổ Shelly, Bảo dưỡng).',
    ]),
    BotRelease('3.3.1', '25/11/2026', [
      'Chữ tiếng Việt khi Bot đang viết không còn bị lỗi dấu.',
      'Lộ trình bỏ lựa chọn thời tiết "Nóng" (không làm đổi ước tính).',
    ]),
    BotRelease('3.3.0', '17/11/2026', [
      'Chữ hiện dần ngay khi Pinova Bot đang viết, kèm việc Bot đang làm (ví dụ đang xem ổ Shelly).',
      'Nói để hỏi và nghe Bot đọc câu trả lời (Android).',
      'Gửi ảnh đèn báo, bộ sạc hay ổ Shelly để Bot xem (gói Pro, Ultra).',
      'Lịch sử chat tìm được, chia theo ngày, đổi tên và xóa có hoàn tác; mở lại đoạn cũ thì Bot nhớ đoạn đó.',
      'Sức khỏe pin nói theo mức so với lúc bắt đầu theo dõi; câu hỏi ngoài hướng dẫn vẫn được trả lời theo thông tin chung.',
    ]),
    BotRelease('3.2.0', '16/11/2026', [
      'Cài đặt riêng cho Pinova Bot: giọng trả lời, độ dài, cách gọi bạn và điều Bot nên biết về bạn.',
      'Mỗi ngày một mẹo nhỏ về đi xe, sạc và giữ pin bền; xem đủ ở Tiện ích → Mẹo nhỏ.',
      'Trả lời thẳng vào ý chính, hỏi lại khi câu hỏi chưa rõ, gợi ý câu hỏi tiếp theo.',
      'Thêm nút Hỏi lại và Dừng trả lời; lần đầu mở có phần giới thiệu ngắn.',
    ]),
    BotRelease('3.1.0', '12/11/2026', [
      'Biểu cảm theo việc thật: lo lắng khi có cảnh báo, vui khi sạc xong.',
      'Nhớ đoạn chat gần nhất trong 30 phút.',
    ]),
    BotRelease('3.0.0', '15/10/2026', [
      'Pinova Bot dùng AI qua máy chủ Pinova: trả lời về xe, pin, sạc và ổ Shelly.',
      'Làm giúp: bật sạc theo giờ, sạc đến %, dừng sạc, cập nhật % pin và ODO (luôn hỏi lại trước).',
      'Ghi nhớ điều bạn kể, xem và xóa được.',
    ]),
  ];

  static const _seenKey = 'assistant.bot_version_seen.v1';

  /// The version this phone last showed, or null the first time.
  static Future<String?> seen() async {
    try {
      return (await SharedPreferences.getInstance()).getString(_seenKey);
    } on Object {
      return current; // no storage: never nag
    }
  }

  static Future<void> markSeen() async {
    try {
      await (await SharedPreferences.getInstance()).setString(
        _seenKey,
        current,
      );
    } on Object {
      // Shown again next time; harmless.
    }
  }
}
