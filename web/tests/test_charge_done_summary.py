"""29/11/2026: the "charge ended" notification says what the charge did."""
from shelly.push_notifications import charge_summary, terminal_message, terminal_title


def test_summary_line():
    assert (charge_summary(start_soc=11.2, end_soc=100, energy_wh=2140, duration_seconds=19800)
            == "11% → 100% · 2.14 kWh · 5 giờ 30 phút")
    assert charge_summary(energy_wh=500, duration_seconds=45 * 60 - 10) == "0.50 kWh · 45 phút"
    # A plug test without the scooter (History hides it too): no summary.
    assert charge_summary(start_soc=50, end_soc=50, energy_wh=12, duration_seconds=60) == ""


def test_short_text_with_a_summary():
    summary = "11% → 80% · 1.20 kWh · 3 giờ 5 phút"
    assert (terminal_message("completed", stop_reason="target_reached", estimated_soc=80, summary=summary)
            == f"{summary}. Chạm để nhập % trên đồng hồ xe.")
    assert terminal_message("completed", stop_reason="battery_full", summary=summary).endswith(
        "Bộ sạc đã báo đầy, ổ tự ngắt.")
    assert terminal_message("cancelled", stop_reason="manual", summary=summary).endswith(
        "Ổ đã xác nhận tắt.")
    assert terminal_title("completed", stop_reason="target_reached", estimated_soc=79.6) == (
        "Đã sạc đến khoảng 80%")


def test_safety_outcomes_keep_their_explanation():
    summary = "11% → 40% · 0.70 kWh · 1 giờ"
    text = terminal_message("interrupted", stop_reason="safety_cutoff", summary=summary)
    assert text == "Đã ngắt sạc vì vượt ngưỡng an toàn. Mở app để xem chi tiết."
    text = terminal_message("interrupted", stop_reason="ceiling_timer", summary=summary)
    assert "giới hạn thời gian an toàn" in text


def test_plug_on_without_the_scooter_is_not_called_a_full_battery():
    # 29/11/2026: Theo giờ switched on, scooter not plugged in, 3 W for 10 min.
    title = terminal_title("completed", stop_reason="charger_idle", energy_wh=0.4)
    body = terminal_message("completed", stop_reason="charger_idle", energy_wh=0.4)
    assert title == "Xe chưa nhận điện"
    assert "đầy" not in body and "dây sạc" in body
    # A real charge that stopped drawing keeps the old wording.
    assert terminal_title("completed", stop_reason="charger_idle", energy_wh=900) == "Xe đã ngừng nhận điện"
    assert "có thể pin đã đầy" in terminal_message("completed", stop_reason="charger_idle")
    # The end texts say "Ổ", not "Shelly".
    for state in ("completed", "cancelled"):
        assert "Shelly" not in terminal_message(state)
