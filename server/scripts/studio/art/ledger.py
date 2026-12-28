"""Equal arms, first-person paper transfers and reverse inspection of a ledger."""
from bisect import bisect_right
from functools import lru_cache
from math import cos, gcd, pi, sin, tanh

from .canvas import Canvas, GOLD, INK, IVORY, MINT, MUTED, RED, SOFT
from .canvas import blend, clamp, ease, ink, lerp, money


ARM = 126
AXLE = 324
CHAIN = 244


@lru_cache(maxsize=24)
def bake_beam(entries, hits, frames):
    """Fixed 120 Hz torsion spring. Negative angle lowers the left (gain) pan."""
    angle = speed = 0.
    track = []
    mass_unit = max(1, min(map(abs, entries)))
    total = 0
    for frame in range(frames):
        i = bisect_right(hits, frame)
        if i and frame == hits[i-1]:
            delta = entries[i-1]
            total += delta
            speed -= 1.8*tanh(delta/mass_unit)
        target = -.385*tanh(total/(mass_unit*1.6))
        for _ in range(4):
            torque = 106*(target-angle)-12*speed
            speed += torque/120
            angle += speed/120
        track.append(angle)
    return tuple(track)


def pivots(angle):
    return [(270+side*ARM*cos(angle), AXLE+side*ARM*sin(angle)) for side in (-1, 1)]


def weight(c, x, y, h, color, value, show_text):
    dark = blend(color, INK, .55)
    light = blend(color, IVORY, .3)
    c.oval(x, y, 52, 7, INK)
    c.box(x-52, y-h, 104, h, dark)
    c.oval(x, y-2, 52, 7, dark)
    c.box(x-41, y-h, 68, h, color)
    c.oval(x, y-h, 52, 7, light)
    c.oval(x, y-h, 40, 4, color)
    c.path([(x-32, y-h+5), (x-32, y-1)], IVORY, 2)
    if h >= 14 and show_text:
        c.label(x+2, y-h*.45+2, money(abs(value)), min(16, .7*h), INK, 58)


def scales(plan, frame, width, text):
    c = Canvas(width, text, "#0B1520", "#1C4850")
    facts, hits = plan["facts"], plan["hits"]
    entries = facts["entries"]
    count = bisect_right(hits, frame)
    track = bake_beam(tuple(entries), tuple(hits), plan["frames"])
    angle = track[frame]
    joints = pivots(angle)
    saving = plan.get("topic") == "savings"
    labels = ("Экономия", "Комиссии") if saving else ("Прибыль", "Убыток")
    totals = [0, 0]
    pitch = 164 / max(facts["positive_minor"], abs(facts["negative_minor"]), 1)
    for i in range(-10, 11):
        a = i*.063
        r = 99 if i%5 else 90
        c.path([(270+sin(a)*d, AXLE-cos(a)*d) for d in (r, 107)],
               GOLD if i == 0 else "#68808A", 2)
    c.poly([(257, AXLE), (270, 233), (283, AXLE)],
           "#496572")
    c.path([(270, AXLE), (270+sin(angle)*93, AXLE-cos(angle)*93)], GOLD, 5)
    c.oval(270, 663, 137, 12, "#0A1A26")
    c.poly([(259, AXLE), (281, AXLE), (304, 655), (236, 655)], "#6C5738")
    c.poly([(259, AXLE), (270, AXLE), (270, 655), (236, 655)], "#C88947")
    c.poly([(259, AXLE), (264, AXLE), (250, 655), (236, 655)], GOLD)
    c.box(169, 642, 202, 20, "#A87540", 7)
    c.box(179, 641, 182, 7, GOLD, 3)
    c.path(joints, "#714628", 20)
    c.path([(x, y-3) for x, y in joints], GOLD, 9)
    for radius, color in [(26, "#64442F"), (22, GOLD), (17, "#9E653B"), (10, IVORY)]:
        c.oval(270, AXLE, radius, radius, color)

    for side, (x, y) in enumerate(joints):
        color = MINT if side == 0 else RED
        floor = y+CHAIN
        c.oval(x, y, 11, 11, GOLD)
        c.oval(x, y, 5, 5, INK)
        for sign in (-1, 1):
            c.path([(x, y+7), (x+sign*86, floor)], "#CBA466", 3)
        c.oval(x, floor, 83, 12, "#7D5335")
        for i, amount in enumerate(entries[:count+1]):
            if (amount < 0) != bool(side):
                continue
            h = pitch*abs(amount)
            bottom = floor-totals[side]*pitch
            if i == count:
                previous = hits[i-1] if i else -1
                gap = min(23, hits[i]-previous) if i else hits[0]+5
                u = (frame-hits[i]+gap)/max(1, gap)
                if u >= 0:
                    drop = lerp(216+h, bottom, u*u)
                    for j in (-1, 0, 1):
                        c.path([(x+j*25, drop-h-10), (x+j*25, drop-h-10-24*u)], color, 2)
                    weight(c, x, drop, h, color, amount, True)
            else:
                totals[side] += abs(amount)
                weight(c, x, bottom, h, color, amount, i == count-1)
                c.burst(x, bottom, frame-hits[i], color, 58)
        c.poly([(x-90, floor), (x+90, floor), (x+72, floor+22), (x-72, floor+22)], "#946537")
        c.box(x-91, floor-3, 182, 8, GOLD, 4)
        c.box(x-75, floor+8, 150, 43, INK, 15)
        c.label(x, floor+29, money(totals[side]), 24, color, 141)

    c.slug("УЧЕБНЫЙ ПРИМЕР" if saving else "УЧЕБНЫЙ ПРИМЕР   /   БЕЗ КОМИССИЙ")
    c.label(270, 122, "Что перевесит?", 41)
    for i, x in enumerate((144, 396)):
        c.label(x, 183, labels[i], 21, (MINT, RED)[i])
    balance = totals[0] - totals[1]
    if frame >= plan["reveal"]:
        c.closing(money(balance, True), f"{money(totals[0])} − {money(totals[1])}", ink(balance))
    else:
        detail = f"{count} из {len(entries)} операций" if saving else f"Сделок завершено   {count} / {len(entries)}"
        c.closing(money(balance, True), detail, ink(balance))
    return c.image


def note(c, x, y, amount, tone=MINT):
    dark = blend(tone, INK, .68)
    c.box(x-72, y-33, 146, 76, "#0C222A", 5)
    c.box(x-72, y-38, 144, 76, tone, 5)
    c.box(x-67, y-33, 134, 66, dark, 3)
    c.box(x-65, y-31, 130, 62, tone, 2)
    for dx in (-54, 54):
        for j in range(8):
            c.path([(x+dx-5, y-24+6*j), (x+dx+5, y-15+6*j)], dark)
    c.oval(x, y, 39, 28, dark)
    c.oval(x, y, 37, 26, tone)
    c.label(x, y, money(amount), 19, dark, 64)


def hand(c, x, y, action, grip, value, unit, from_pocket):
    """Palm and index behind the paper plane, thumb occluding the top edge."""
    skin = "#EEAB78"
    shade = "#B66649"
    light = "#FFD0A0"
    wrist = [(x+106, y+38), (x+160, y+15), (655, 674), (545, 740)]
    c.poly(wrist, "#143747")
    c.path([wrist[0], wrist[-1]], "#295166", 6)
    c.poly([(x+88, y-8), (x+145, y-5), (x+179, y+77), (x+123, y+101),
            (x+83, y+61), (x+48, y+43), (x+36, y-9)], shade)
    c.poly([(x+96, y-10), (x+137, y), (x+173, y+73), (x+127, y+91),
            (x+85, y+55), (x+45, y+32), (x+50, y-10)], skin)
    for i in range(4):
        length = (0, -6, 3, 21)[i]
        fy = y-32+i*20
        finger = [(x+97+i*5, fy+7), (x+68, fy-1), (x+33+length, fy+2)]
        for color, thickness in ((shade, 23), (skin, 19)):
            c.path(finger, color, thickness)
            c.oval(*finger[-1], thickness/2, thickness/2, color)
    c.poly([(x+116, y+91), (x+171, y+63), (x+188, y+87), (x+133, y+115)], IVORY)
    c.path([(x+137, y+109), (x+188, y+84)], "#AEC4C3", 3)
    c.oval(x+162, y+88, 5, 5, "#294B5A")
    if action:
        bills = value//unit if 1 <= value//unit <= 6 else 1
        for i in reversed(range(bills)):
            note(c, x-i*11, y-i*11, unit if value == bills*unit else value,
                 GOLD if i and from_pocket else MINT)
    # A two-bone thumb closes onto the near corner, never through the sheet.
    joint = (x+78, y+28-18*grip)
    tip = (x+47, y+28-30*grip)
    bend = [(x+118, y+37), joint, tip]
    for color, thickness in ((shade, 27), (skin, 23)):
        c.path(bend, color, thickness)
        c.oval(*joint, thickness/2, thickness/2, color)
        c.oval(*tip, thickness/2, thickness/2, color)
    c.oval(tip[0]+1, tip[1]-2, 8, 5, light)


def reconcile(c, facts, age, unit):
    """Reconstruct both cash flows side by side after the hand leaves the counter."""
    incoming = facts["positive_minor"]
    outgoing = -facts["negative_minor"]
    shortfall = max(0, outgoing-incoming)
    for x, amount, title, color in [(143, incoming, "Получил", MINT), (397, outgoing, "Отдал", RED)]:
        bills = amount//unit
        bundled = bills > 10
        depth = 1 if bundled else bills
        c.label(x, 292, title, 22)
        c.label(x, 337, money(amount), 29, color, 212)
        for i in range(depth):
            progress = ease((age-1.6*i)/12)
            if not progress:
                continue
            y = 521-14*i-118*(1-progress)
            tone = GOLD if not bundled and color == RED and i*unit >= incoming else color
            note(c, x+(i%2)*4, y, amount if bundled else unit, tone)
    if shortfall:
        missing = shortfall//unit
        calls = 1 if missing > 3 else missing
        for i in range(calls):
            progress = ease((age-3*i)/16)
            if progress:
                note(c, 129+(133+13*i)*progress, 617-13*i,
                     shortfall if missing > 3 else unit, GOLD)
        c.label(414, 602, "Из кармана", 17, IVORY, 132)
        c.label(414, 643, money(shortfall), 23, GOLD, 130)
    else:
        c.label(361, 622, "Хватило своих купюр", 22, MINT, 265)


def hands(plan, frame, width, text):
    c = Canvas(width, text, "#071D24", "#136255")
    entries = plan["facts"]["entries"]
    hits = plan["hits"]
    balances = plan["facts"]["balances"]
    count = bisect_right(hits, frame)
    balance = balances[count]
    unit = gcd(*entries)
    for i in range(-1, 18):
        c.path([(0, 147+i*53), (540, i*53)], "#184943")
    c.box(32, 222, 476, 34, "#071614", 12)
    c.box(42, 226, 456, 5, "#408678", 2)
    c.box(37, 252, 465, 2, "#5C9784")
    c.box(47, 568, 167, 107, "#06202E", 12)
    c.box(54, 574, 153, 94, "#415D73", 9)
    c.box(58, 582, 145, 44, "#071926", 8)
    c.path([(54+i*11, 646) for i in range(15)], "#BBA16F", 2)
    c.label(131, 657, "КАРМАН", 14)

    table = (268, 456)
    pos = (310, 260)
    due = 0
    carrying = False
    grip = 0
    pocket = False
    amount = 0
    if count < len(entries):
        entry = entries[count]
        previous = hits[count-1] if count else -4
        t = clamp((frame-previous)/(hits[count]-previous))
        credit = entry > 0
        amount = abs(entry)
        due = max(0, -entry-max(0, balance))
        if due:
            pocket = t >= .38
            if t < .38:
                pos = (lerp(268, 127, ease(t/.38)), lerp(456, 583, ease(t/.38)))
                carrying = balance > 0
                amount = max(unit, balance)
            else:
                s = ease((t-.38)/.62)
                pos = (lerp(127, 270, s), lerp(583, 274, s))
                carrying = True
        else:
            origin = (270, 274)
            start, end = (origin, table) if credit else (table, origin)
            if count and (entries[count-1] > 0) == credit:
                if t < .32:
                    start, end, t = end, start, t/.32
                else:
                    carrying = True
                    t = (t-.32)/.68
            else:
                carrying = True
            pos = (lerp(start[0], end[0], ease(t))+42*sin(t*pi), lerp(start[1], end[1], ease(t)))
        grip = .95 if carrying else .1
    else:
        pos = (lerp(270, 683, ease((frame-hits[-1])/24)), 274)

    on_table = max(balance, 0) if frame < plan["reveal"] else 0
    if count < len(entries) and entries[count] < 0 and carrying:
        on_table = max(0, on_table-amount)
    bundle = on_table//unit
    for i in range(bundle if bundle <= 9 else 1):
        note(c, 268+(i%2)*4, 456-i*11, unit if bundle <= 9 else on_table)
    if pos[0] < 620:
        hand(c, *pos, carrying, grip, amount, unit, pocket)
    if count:
        c.burst(*table if entries[count-1] > 0 else (270, 274), frame-hits[count-1], GOLD)
    c.slug("УЧЕБНЫЙ ПРИМЕР   /   БЕЗ КОМИССИЙ")
    c.label(270, 125, "Хватит ли купюр?", 39)
    status = (f"Сделка {count+1}     {money(entries[count], True)}"
              if count < len(entries) else "Все сделки закрыты")
    c.label(270, 184, status, 26)
    if frame >= plan["reveal"]:
        if frame >= plan["reveal"]+7:
            reconcile(c, plan["facts"], frame-plan["reveal"]-7, unit)
        c.closing(money(balance, True),
                  money(plan["facts"]["positive_minor"])+" − "+money(-plan["facts"]["negative_minor"]),
                  ink(balance))
    elif due and pocket:
        c.closing(money(due), "пришлось достать из кармана", GOLD)
    else:
        c.closing(money(balance, True), "Остаток после закрытых сделок", ink(balance))
    return c.image


def rewind(plan, frame, width, text):
    c = Canvas(width, text, "#0F1124", "#302E4D")
    facts = plan["facts"]
    entries, balances = facts["entries"], facts["balances"]
    n = len(entries)
    reveal = plan["reveal"]
    progress = frame/reveal
    reverse = progress < .43
    if reverse:
        index = n-1 - ease((progress-.065)/.365)*(n-1)
    elif progress < .86:
        index = max(0, n-2)*ease((progress-.43)/.43)
    else:
        index = max(0, n-2)+ease((progress-.95)/.05)
    active = min(n-1, round(index))

    c.slug("ЖУРНАЛ   /   УЧЕБНЫЙ ПРИМЕР")
    if frame < 36:
        c.label(270, 127, f"В плюсе {facts['wins']} из {n}", 34)
    else:
        c.label(270, 127, "Где сменился знак?" if any(a*b < 0 for a, b in zip(balances, balances[1:]))
                else "Как вышла эта сумма?", 33)
    amount = balances[active+1]
    c.label(270, 212, money(amount, True), 57, ink(amount))
    c.box(41, 287, 458, 340, "#151B2F", 21)
    current = 457+(active-index)*77
    c.box(32, current-33, 476, 66, "#F7F1DC", 16)
    for j in range(n):
        y = 457+(j-index)*77
        if not 312 <= y <= 601:
            continue
        selected = j == active
        color = INK if selected else MUTED
        delta = entries[j]
        tone = ("#007356" if delta > 0 else "#BF4431") if selected else ink(delta)
        c.poly([(113, y-6), (126, y-6), (119, y+6)] if delta < 0 else
               [(113, y+6), (126, y+6), (119, y-6)], tone)
        c.label(88, y, f"{j+1:02d}", 21, color, 43)
        c.label(204, y, money(delta, True), 23, tone, 141)
        c.label(455, y, money(balances[j+1], True), 25, color, 163, align="right")
    c.path([(55, 663), (486, 663)], "#55607B", 3)
    for i in range(n):
        x = 55+i * 431/max(1, n-1)
        c.oval(x, 663, 5, 5, ink(entries[i]))
    x = 55+index*431/max(1, n-1)
    c.oval(x, 663, 12, 12, IVORY)
    c.oval(x, 663, 6, 6, INK)
    if frame < reveal:
        c.label(270, 729, "Перемотка" if reverse else "Смотрим по шагам", 27)
        sign = -1 if reverse else 1
        for i in range(3):
            x = 234+36*i
            c.poly([(x-10*sign, 762), (x+10*sign, 775), (x-10*sign, 788)],
                   GOLD if int(frame/5*sign)%3 == i else "#62688C")
    else:
        c.closing(f"{money(balances[-2], True)}  →  {money(balances[-1], True)}",
                  f"{money(facts['positive_minor'])} − {money(-facts['negative_minor'])} без комиссий")
    return c.image
