"""Local Telegram graphics. All prices passed to the chart are integer ticks."""
import base64
from decimal import Decimal
from datetime import datetime, timezone
import io

from PIL import Image, ImageDraw, ImageFont

FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans"
INK = "#16202B"
MUTED = "#586575"
PAPER = "#F6F8FA"
RED = "#CF3027"
GREEN = "#008964"
GRID = "#DEE4EA"
GUTTER = 40


def font(size, bold=False):
    return ImageFont.truetype(FONT + ("-Bold" if bold else "") + ".ttf", size)


def artifact(caption, data, ext, facts):
    if not data or len(data) > 5 << 20 or len(caption) > 1024:
        raise ValueError("Invalid media size")
    return {"text": caption, "material": {
        "facts": facts, "caption": caption, "kind": "photo" if ext == "png" else "document",
        "name": "atlas." + ext, "data": base64.b64encode(data).decode("ascii")}}


def amount(ticks):
    return f"{Decimal(ticks) / 100:,.2f}"


def draw_signal(bars, stop, target, instrument, change, date, *, labels=None, formatter=amount,
                demo=True, frame=None, currency="USD"):
    """Last 24 complete candles and three price levels in integer ticks."""
    entry = bars[-1][-1]
    short = stop > entry > target
    if len(bars) != 24 or not (short or stop < entry < target):
        raise ValueError("Bad levels")
    canvas = Image.new("RGB", (1200, 736), PAPER)
    draw = ImageDraw.Draw(canvas)
    direction = "ШОРТ" if short else "ЛОНГ"
    bias = RED if short else GREEN
    left, right, low_y, high_y = GUTTER, 865, 638, 294
    lo = min(stop, target, min(c[2] for c in bars))
    hi = max(stop, target, max(c[1] for c in bars))

    def y(value):
        return low_y - (value-lo)*(low_y-high_y)//(hi-lo)

    def label(x, top, value, size, color, bold=False, anchor="lt"):
        face = font(size, bold)
        box = draw.textbbox((x, top), value, font=face, anchor=anchor)
        if box[0] < left-4 or box[2] > 1164 or box[1] < 20 or box[3] > 716:
            raise ValueError("Label outside chart")
        draw.text((x, top), value, font=face, fill=color, anchor=anchor)
        return box[2]

    label(left, 36, "Рыночные сигналы", 34, MUTED, True)
    draw.rounded_rectangle((1018, 29, 1160, 81), 13, fill="#E4EAF0")
    label(1089, 44, "ДЕМО" if demo else "SPOT", 28, MUTED, True, "mt")
    end = label(left, 92, change, 96, RED if change.startswith("−") else GREEN, True)
    label(end+40, 134, instrument+" "+direction, 42 if frame else 47, INK, True)
    subtitle = f"Цена закрытия {formatter(entry)} {currency}" if frame else f"{instrument} сейчас  ${amount(entry)}"
    label(left, 198, subtitle, 32, MUTED)
    for i, tick in enumerate(labels or (date, "06:00", "12:00", "18:00")):
        x = 145 + i*186
        draw.line((x, 259, x, 667), fill=GRID, width=3)
        label(x, 680, tick, 30, MUTED, anchor="mt")
    label(right, 680, "UTC", 28, MUTED, anchor="rt")
    label(1160, 218, "Trend v1" if frame else instrument+"  ·  "+direction, 34, bias, True, "rt")

    levels = [(stop, RED, "Стоп"), (entry, bias, "Вход"), (target, GREEN, "Цель")]
    positions = sorted((y(value), value, color, name) for value, color, name in levels)
    middle = max(354, min(positions[1][0], 570))
    tags = (min(positions[0][0], middle-78), middle, max(positions[2][0], middle+78))
    for (line, value, color, name), tag in zip(positions, tags):
        for x in range(left, 865, 26):
            draw.line((x, line, x+13, line), fill=color, width=3)
        draw.line((864, line, 892, tag), fill=color, width=3)
        draw.rounded_rectangle((892, tag-33, 1160, tag+33), 13, width=4, outline=color,
                               fill=color if value == entry else "white")
        value_text = formatter(value)
        size = min(40, 365//len(value_text))
        label(1026, tag, value_text, size, "white" if value == entry else color, True, "mm")
        label(left+6, tag-32, name, 29, MUTED if value == entry else color, True)

    for i, (start, high, low, close) in enumerate(bars):
        if not low <= min(start, close) <= max(start, close) <= high:
            raise ValueError("Invalid candle")
        x = 145 + i*31
        color = RED if close < start else GREEN
        draw.line((x, y(high), x, y(low)), fill=color, width=4)
        top = y(max(start, close))
        draw.rectangle((x-10, top, x+10, max(top+4, y(min(start, close)))), fill=color)

    buf = io.BytesIO()
    canvas.save(buf, "PNG")
    return buf.getvalue()


def signal_demo(index):
    # Synthetic hourly closes in cents. No connection to a quote source or an account.
    ticks = [361345, 360880, 359962, 359321, 359846, 359480, 360238, 360545,
             361412, 361090, 361775, 360740, 361050, 360235, 359220, 359896,
             361511, 361994, 361431, 361720, 361022, 360512, 359065, 358610, 358816]
    if index:
        ticks = [717632 - t for t in ticks]
    bars = [(a, max(a, b)+225+i%4*101, min(a, b)-198-i%3*147, b)
            for i, (a, b) in enumerate(zip(ticks, ticks[1:]))]
    change = f"{Decimal(ticks[-1]-ticks[0])*100/ticks[0]:+.1f}%".replace("-", "−")
    stop, target = (348032, 362432) if index else (369600, 355200)
    direction = "🟢 XAU · ЛОНГ" if index else "🔴 XAU · ШОРТ"
    caption = (f"⚡ Рыночные сигналы · ДЕМО\n\n{direction}   ${amount(ticks[-1])}  {change} за сутки\n"
               f"Стоп ${amount(stop)}  ·  Цель ${amount(target)}\n"
               "Синтетические данные. Заявки недоступны.")
    return artifact(caption, draw_signal(bars, stop, target, "XAU", change, "23 дек."), "png", [])


def market_chart(snapshot):
    """Last 36 complete intervals. Convert ticks to prices only for display."""
    meta, metrics, params = (snapshot[key] for key in ("instrument", "metrics", "parameters"))
    series = snapshot["candles"]
    frame, symbol = params["interval"], meta["contract"]
    demo = meta["mode"] == "fixture"
    mode = "ДЕМО · синтетические данные" if demo else "Публичные данные"
    source = f"{meta['venue']} · {symbol} · {frame}"
    unit = Decimal(meta["step_units"]).scaleb(-meta["scale"]).normalize()

    def stamp(ms, pattern):
        return datetime.fromtimestamp(ms//1000, tz=timezone.utc).strftime(pattern)

    def price(value):
        return f"{unit*value:,.{max(-unit.as_tuple().exponent, 0)}f}"

    status = "открыта" if meta["open"] else "закрыта"
    volume = "есть" if metrics["volume"] else "нет данных"
    book = metrics["liquidity"]
    liquidity = f"спред в тиках — {book['spread_ticks']}" if book else "нет данных"
    details = (f"{mode}\n{source}\nОбновлено {stamp(snapshot['observed_ms'], '%d.%m.%Y %H:%M:%S')} UTC\n"
               f"Сессия непрерывная · {status} · шаг {unit:f} {meta['currency']}\n"
               f"Закрытых свечей — {len(series)} · прогрев {params['warmup']}\n"
               f"Объём — {volume} · лучшие цены — {liquidity}\nОткрытый интерес и фандинг — нет данных.")
    if snapshot["reason"] != "ready":
        problem = {"session_closed": "Торги приостановлены.", "clock_skew": "Часы источника расходятся с локальными.",
                   "gap": "В ряду есть пропуск.", "stale": "Нет последней закрытой свечи.",
                   "warmup": "Недостаточно свечей для прогрева."}[snapshot["reason"]]
        return {"text": details+"\n\n"+problem+" Расчёт остановлен."}

    bars = series[-36:]
    last = bars[-1][4]
    delta = (Decimal(last-bars[0][1])*100/bars[0][1]).quantize(Decimal("0.01"))
    pct = f"{delta:+.2f}%".replace("-", "−") if delta else "0.00%"
    hue = RED if delta < 0 else GREEN if delta else MUTED
    canvas = Image.new("RGB", (1200, 736), PAPER)
    draw = ImageDraw.Draw(canvas)

    def label(x, y, text, size, color, width, bold=False, anchor="lt"):
        face = font(size, bold)
        if draw.textlength(text, font=face) > width:
            raise ValueError("Text exceeds panel")
        draw.text((x, y), text, font=face, fill=color, anchor=anchor)

    label(GUTTER, 34, "Рынок  /  "+meta["venue"], 34, MUTED, 850, True)
    draw.rounded_rectangle((985, 25, 1160, 84), 14, fill="#E4EAF0")
    label(1072, 42, "ДЕМО" if demo else "SPOT", 29, MUTED, 160, True, "mt")
    label(GUTTER, 105, symbol+"  ·  "+frame, 54, INK, 785, True)
    label(1160, 104, pct, 52, hue, 350, True, "rt")
    label(GUTTER, 191, price(last)+" "+meta["currency"], 37, INK, 700)
    label(1160, 196, f"за {len(bars)} свечей", 30, MUTED, 397, anchor="rt")
    low = min(row[3] for row in bars)
    high = max(row[2] for row in bars)
    span = max(high-low, 1)
    left, right = GUTTER, 864

    def y(value):
        return 455 if high == low else 637 - (value-low)*358//span

    for level in range(5):
        row = 277+level*90
        draw.line((left, row, right, row), fill=GRID, width=2)
    for i, (start, opening, top, bottom, close, _) in enumerate(bars):
        x = left+12+i*23
        if i % 9 == 0:
            draw.line((x, 273, x, 653), fill=GRID, width=2)
            use_date = frame == "4h" or start % 86400000 == 0
            label(x, 679, stamp(start, "%d.%m" if use_date else "%H:%M"), 28, MUTED, 170)
        color = RED if close < opening else GREEN if close > opening else MUTED
        draw.line((x, y(top), x, y(bottom)), fill=color, width=3)
        upper = y(max(opening, close))
        draw.rectangle((x-7, upper, x+7, max(upper+3, y(min(opening, close)))), fill=color)

    line = y(last)
    for x in range(left, 885, 25):
        draw.line((x, line, x+11, line), fill=hue, width=2)
    draw.rounded_rectangle((885, line-31, 1160, line+31), 10, fill=hue)
    label(1022, line-15, price(last), 35, "white", 265, True, "mt")
    for value, name in [(high, "Макс."), (low, "Мин.")]:
        level = y(value)
        if abs(level-line) > 85:
            label(1160, level-14, name+" "+price(value), 27, MUTED, 288, anchor="rt")
    label(1160, 679, "UTC", 28, MUTED, 115, anchor="rt")
    buf = io.BytesIO()
    canvas.save(buf, "PNG")
    caption = (details+f"\n\nЦена последней сделки на закрытии — {price(last)} {meta['currency']}\n"
               f"{stamp(snapshot['closed_ms'], '%d.%m.%Y %H:%M:%S')} UTC · {pct} за {len(bars)} свечей.")
    return artifact(caption, buf.getvalue(), "png", [])


def signal_card(snapshot, decision, op, explanation=None, replay=None):
    """Render a decision without inferring new levels from the picture."""
    meta, params = snapshot["instrument"], snapshot["parameters"]
    bars = snapshot["candles"]
    demo = meta["mode"] == "fixture"
    symbol, frame, currency = meta["contract"], params["interval"], meta["currency"]
    unit = Decimal(meta["step_units"]).scaleb(-meta["scale"]).normalize()
    mode = "ДЕМО · синтетические данные" if demo else "Публичные данные"
    a, rules = decision["indicators"], decision["rules"]

    def stamp(ms, pattern="%d.%m.%Y %H:%M"):
        return datetime.fromtimestamp(ms//1000, tz=timezone.utc).strftime(pattern)

    def price(value):
        return f"{unit*value:,.{max(-unit.as_tuple().exponent, 0)}f}"

    source = f"{meta['venue']} · {symbol} · {frame} · {stamp(snapshot['observed_ms'])} UTC"
    if op != "backtest":
        source = f"{meta['venue']} · {symbol} · данные на {stamp(snapshot['observed_ms'])} UTC"
    header = f"{mode}\n{source}"
    fees = f"Комиссия {rules['fee_bps']} б.п. + проскальзывание {rules['slippage_bps']} б.п. на сторону."
    if op == "backtest":
        if not replay:
            return {"text": header+"\nДля истории нужно не менее 60 непрерывных закрытых свечей и доступные цены."}
        split = replay["split"]
        dates = f"{stamp(bars[split][0])} — {stamp(snapshot['closed_ms'])} UTC"
        m = replay["metrics"]
        total = replay["closed"]
        win = f"{Decimal(replay['wins'])*100/total:.2f}%" if total else "—"
        mean = f"{unit*replay['net_ticks']/total:.8f}".rstrip("0").rstrip(".") if total else "—"
        reference = "Без позиции" if m["benchmark"] == "cash" else "Удержание единицы"
        benchmark = price(m["benchmark_ticks"]) if m["benchmark_ticks"] is not None else "нет данных"
        return {"text": (f"📊 Историческая проверка · Trend v1\n{header}\n{dates}\n"
                         f"Прогрев отдельно — {split} · проверка — {len(bars)-split} свечей\n"
                         f"Закрыто — {replay['closed']} · прибыльных — {replay['wins']} · открыто — {replay['open']}\n"
                         f"Доля прибыльных {win} · убыточных сделок {m['losses']} · серия убытков {m['loss_streak']}\n"
                         f"Итог закрытых после затрат {price(replay['net_ticks'])} {currency} · среднее {mean}\n"
                         f"Просадка по закрытиям {price(m['drawdown'])} · {reference} {benchmark} {currency}\n"
                         f"Частичных входов {m['partial']} · пропусков кандидатов {m['rejected']}\n"
                         f"{fees}\nЗадержка после сигнала — {m['delay']} полных свечей до открытия. "
                         "Объём до 5% предыдущей свечи, максимум одна единица. При спорном порядке первым считаем стоп. "
                         "Исторического стакана нет. Шорт только расчётный. Результат не относится к реальному счёту.")}

    title = "📝 Paper · виртуальное наблюдение" if op == "paper" else "⚡ Рыночные сигналы"
    if decision["status"] != "candidate":
        reasons = {"weak_trend": "EMA и RSI не подтверждают выраженное направление.",
                   "volume": "На последней свече нет объёма.", "spread": "Слишком широкий спред.",
                   "funding": "Фандинг вне допуска.", "event": "Активен событийный риск.",
                   "interest": "Недостаточно открытого интереса.", "costs": "Нет корректных уровней после издержек.",
                   "unavailable": "Нет объёма или данных книги заявок.", "precision": "Недостаточная точность расчёта.",
                   "session_closed": "Торги остановлены.", "gap": "Пропуск в свечах.",
                   "clock_skew": "Часы источника расходятся с локальными.",
                   "warmup": "Не завершён прогрев.", "stale": "Котировки устарели."}
        state = "Подходящих условий нет." if decision["status"] == "no_signal" else "Недостаточно данных."
        return {"text": f"{title}\n{header}\n\n{state} {reasons[decision['reason']]}\nМожно попросить «Покажи график {symbol}»."}

    levels = decision["levels"]
    entry, stop, target = levels["entry"], levels["stop"], levels["target"]
    short = levels["side"] == "short"
    direction = "🔴 ШОРТ · расчётное направление" if short else "🟢 ЛОНГ"
    rsi = Decimal(a["rsi_bps"])/100
    rr = Decimal(levels["reward_ticks"])/levels["risk_ticks"]
    band = price(a["support"])+"–"+price(a["resistance"])
    if op == "explain":
        def scaled(name):
            return f"{Decimal(a[name])*unit/a['precision']:.8f}".rstrip("0").rstrip(".") or "0"

        relation = "ниже" if short else "выше"
        selected = "ИИ выделил риск" if explanation["selected"] else "Стандартное пояснение"
        return {"text": (f"💡 Trend v1 · {header}\n"
                         f"EMA 12 ({scaled('ema12')}) {relation} EMA 26 ({scaled('ema26')}). "
                         f"Цена закрытия тоже {relation} медленной средней. RSI 14 — {rsi:.2f}.\n"
                         f"MACD {scaled('macd')} · сигнальная линия {scaled('signal')}. "
                         f"ATR 14 — {scaled('atr')} {currency}. Стоп отстоит на два ATR или минимум 0,5%.\n"
                         f"Поддержка и сопротивление за 20 предыдущих свечей — {band} {currency}.\n"
                         f"{selected} — {explanation['risk']}\n{fees}\n"
                         "Фандинг, открытый интерес и календарь событий у этого источника не проверены.")}

    recent = bars[-24:]
    change = f"{Decimal(entry-recent[0][1])*100/recent[0][1]:+.2f}%".replace("-", "−")
    condition = "не ниже" if short else "не выше"
    invalid = "выше" if short else "ниже"
    text = (f"{title} · {direction}\n{header}\n\n"
            f"Последнее закрытие {price(entry)} {currency} · {change} за 24 свечи\n"
            f"Диапазон наблюдения {band} · RSI {rsi:.2f}\n"
            f"Вход {condition} {price(entry)}\n"
            f"Цель TP {price(target)} · стоп SL {price(stop)}\n"
            f"Отмена при касании стопа или движении {invalid} него. Перед входом обнови сигнал.\n"
            f"Затраты до цели ≈ {price(levels['cost_ticks'])} {currency} на единицу. Результат к риску ≈ {rr:.2f}.\n"
            f"{fees}\nЗаявок нет.")
    if op == "paper":
        return {"text": text}

    labels = [stamp(recent[i][0], "%d.%m" if frame == "4h" else "%H:%M") for i in (0, 6, 12, 18)]
    try:
        png = draw_signal([r[1:5] for r in recent], stop, target, symbol, change, None,
                          labels=labels, formatter=price, demo=demo, frame=frame, currency=currency)
    except ValueError:
        return {"text": text}
    return artifact(text, png, "png", [])
