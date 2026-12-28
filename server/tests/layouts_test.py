"""Check PDF and chart rendering, including invalid data and layout boundaries."""
import base64
from decimal import Decimal
from io import BytesIO
import subprocess
import sys

from PIL import Image

sys.path.insert(0, "scripts")
from lessons import Page, render
from layouts import change_24h
from materials import command, process


def rejected(function, *args):
    try:
        function(*args)
    except ValueError:
        return
    raise AssertionError("invalid layout accepted")


figures = dict(buy="10000,00", sell="10200,00", rate="0,10", first="10,00", second="10,20",
               gross="200,00", fees="20,20", net="179,80")
lesson = dict(format="pdf", style="blue", language="ru", level="advanced", page=0, limit=5,
              data={"sections": [{"title": "Sample", "body": "Example", "figures": figures}]})
for number in range(1, 6):
    lesson.update(limit=number, language="en" if number % 2 == 0 else "ru")
    pdf = base64.b64decode(render(lesson, command)["material"]["data"])
    text = subprocess.check_output(["pdftotext", "-", "-"], input=pdf).decode()
    assert text.count("\f") == number and text.count("?") == 3
    assert "179,80" in text.replace(".", ",")
figures["net"] = "190,00"
assert "material" not in render(lesson, command)

page = Page("blue")
page.label("Title", 20, 40, 50, "#111111")
rejected(page.label, "Body", 20, 45, 50, "#111111")
rejected(page.label, "Clipped", 20, 499, 80, "#111111")
rejected(page.compose, ("Heading", "Note", "0", [], [1]), 0, 1, lesson, [], [])
page.height = 200
buf = BytesIO()
Image.new("RGB", (1080, 400), "white").save(buf, "PNG")
rejected(page.verify, buf.getvalue())
print("layouts: validated 1–5 pages, incorrect total, clipping, overlap, orphan heading and blank page")


def signal_fixture(interval="1h", short=False):
    width = {"15m": 900_000, "1h": 3_600_000, "4h": 14_400_000}[interval]
    closes = [1330, 1334, 1332, 1338, 1320, 1317, 1321, 1324, 1332, 1335, 1333, 1341,
              1343, 1348, 1358, 1361, 1357, 1344, 1349, 1353, 1350, 1356, 1352, 1347, 1351]
    closes = [1300]*76 + closes
    if short:
        closes = [2702-value for value in closes]
    end = 1_798_156_800_000
    bars = [[end-(100-i)*width, a, max(a, b)+3+i % 3, min(a, b)-2-i % 4, b, 100+i]
            for i, (a, b) in enumerate(zip(closes, closes[1:]))]
    instrument = dict(venue="Binance Spot", base="ENA", currency="USDT", contract="ENAUSDT",
                      step_units=10_000, scale=8, mode="fixture")
    snapshot = dict(instrument=instrument, parameters=dict(interval=interval, width_ms=width),
                    observed_ms=end+60000, closed_ms=end-1, candles=bars)
    levels = dict(side="short" if short else "long", entry=1351, target=1301 if short else 1401,
                  stop=1376 if short else 1326, reward_ticks=45, risk_ticks=30, cost_ticks=5)
    indicators = dict(ema12=1330 if short else 1360, ema26=1340, support=1300, resistance=1390,
                      rsi_bps=3800 if short else 6200)
    decision = dict(status="candidate", compact=True, levels=levels, indicators=indicators,
                    rules=dict(fee_bps=10, slippage_bps=2))
    return dict(market=snapshot, decision=decision, op="signal")


def check_signal():
    request = signal_fixture()
    result = process(request)
    text = result["text"]
    assert text == result["material"]["caption"]
    assert all(value in text for value in ("Синтетические данные", "0.1351 USDT", "+1.58% за сутки",
                                           "Только сильные сигналы", "Присылай сигналы реже", "Отключи сигналы",
                                           "Лонг ENA", "EMA 12 выше EMA 26", "RSI 14 — 62.0"))
    image = Image.open(BytesIO(base64.b64decode(result["material"]["data"])))
    assert image.size == (1200, 736)
    pixels = image.convert("RGB")
    assert pixels.getpixel((1159, 301)) == (0, 137, 100)
    assert any(pixels.getpixel((1159, y)) == (207, 48, 39) for y in range(500, 645))

    snapshot = request["market"]
    bars = snapshot["candles"]
    bars[-4][2] += 11
    assert process(request)["material"]["data"] != result["material"]["data"]
    assert change_24h(bars, 3_600_000) == Decimal("1.58")
    bars[-25][0] -= 1
    assert change_24h(bars, 3_600_000) is None
    snapshot["candles"] = bars[-24:]
    missing = process(request)
    assert "за сутки" not in missing["text"] and "material" in missing
    snapshot["instrument"]["mode"] = "direct"
    live = process(request)
    assert "ДЕМО" not in live["text"] and "Синтетические" not in live["text"]
    assert missing["material"]["data"] != live["material"]["data"]

    short = signal_fixture("15m", short=True)
    result = process(short)
    assert "Шорт ENA" in result["text"] and "−3.64% за сутки" in result["text"]
    tags = Image.open(BytesIO(base64.b64decode(result["material"]["data"])))
    assert tags.getpixel((1159, 615)) == (0, 137, 100)
    assert "+0.15% за сутки" in process(signal_fixture("4h"))["text"]

    precise = signal_fixture()
    precise["market"]["instrument"].update(step_units=1, base="LONGTOKEN1234567")
    precise["market"]["candles"][-12][2] = 9000
    precise["market"]["candles"][-25][2] = 1354
    precise["market"]["candles"][-25][4] = 1351
    neutral = process(precise)
    assert "material" in neutral and "0.00001351 USDT · 0.00% за сутки" in neutral["text"]

    defaults = signal_fixture()
    del defaults["decision"]["compact"]
    assert "Цель TP" in process(defaults)["text"]
    defaults["decision"].update(status="no_signal", reason="weak_trend", compact=True)
    assert "material" not in process(defaults)


check_signal()
print("layouts: compact OHLC, exact 24-hour closes, incomplete history, both directions, fixture badge and legacy card")

for short, direction, relation, threshold in ((False, "лонг", "выше", 60), (True, "шорт", "ниже", 40)):
    wallet = signal_fixture(short=short)
    wallet["market"]["instrument"].update(venue="Wallet MCP · Walt", currency="USDC", contract="ENA-USDC")
    wallet["decision"]["indicators"]["rsi_bps"] = threshold*100
    result = process(wallet)
    caption = result["text"]
    assert result["material"]["caption"] == caption
    assert f"Сильный {direction} ENA-USDC" in caption and "Синтетические данные" in caption
    assert "0.1351 USDC" in caption and "за сутки" in caption
    assert f"EMA 12 {relation} EMA 26 · RSI 14 {threshold}.00" in caption
    assert "Риск до стопа ≈ 2.22% цены входа с издержками" in caption
    assert all(caption.count(part) == 1 for part in ("ENA-USDC", "Wallet MCP", "RSI", "UTC", "Риск до стопа"))
    assert len(caption.splitlines()) == 5

    wallet["market"]["instrument"]["mode"] = "direct"
    wallet["decision"]["indicators"]["rsi_bps"] += 1 if short else -1
    text = process(wallet)["text"]
    assert "Сильный" not in text and "Синтетические" not in text
    assert "Риск до стопа" in text
print("layouts: compact Wallet caption with verified close, direction, RSI and risk")
