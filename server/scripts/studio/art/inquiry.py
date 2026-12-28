"""Reconciliation of fixed simulation rows and an articulated folded-paper witness."""
from math import cos, sin, tau

from .canvas import Canvas, GOLD, INK, IVORY, MINT, RED, bezier, clamp, ease, money


BLUE = "#2346B5"
PAPER = "#FFFAEC"
DARK_GREEN = "#086454"
BRICK = "#B43229"


def audit(plan, frame, width, text):
    c = Canvas(width, text, "#C6D8E0", "#F6F4EA")
    f = plan["facts"]
    reveal = plan["reveal"]
    check = frame >= reveal
    answer_at = (plan["hits"][-1]+reveal)//2
    locked = frame >= answer_at
    pulse = frame/plan["frames"]
    for i in range(-1, 25):
        x = i*22
        c.path([(x, 0), (x, 960)], "#C7DADD")
    for i in range(44):
        y = i*22
        c.path([(0, y), (540, y)], "#C7DADD")
    c.box(125, 45, 290, 40, BLUE, 20)
    c.label(270, 65, "СИМУЛЯЦИЯ   /   ATLAS", 16)
    c.label(270, 132, "ИИ заметит подмену?", 37, INK)
    c.label(270, 182, "Значение одной строки изменили", 21, INK, bold=False)
    c.box(52, 235, 447, 390, "#97ADB7", 9)
    c.box(42, 225, 447, 390, PAPER, 9)
    c.box(42, 225, 447, 59, INK, 9)
    c.box(42, 269, 447, 15, INK)
    c.label(88, 253, "№", 19, IVORY)
    c.label(241, 253, "В таблице", 19, IVORY)
    c.label(396, 253, "Было", 19, IVORY)
    for i, hit in enumerate(plan["hits"]):
        y = 310+52*i
        if i%2 == 0:
            c.box(43, y-25, 445, 51, "#E4ECE6")
        if check and i+1 == f["changed"]:
            c.box(43, y-25, 445, 51, "#FFD386")
            c.box(42, y-25, 8, 51, BRICK)
        c.label(88, y, f"{i+1:02d}", 18, "#445769")
        t = ease((frame-hit+20)/20)
        if t:
            c.label(241-(1-t)*80, y, money(f["rows"][i]), 23, INK, 143)
        if check:
            c.label(396, y, money(f["original"][i]), 22, INK, 136)
        else:
            for j in range(5):
                c.oval(374+11*j, y, 3, 3, "#879CA9")
        if locked and i+1 == f["answer"]:
            c.poly([(118, y-11), (135, y), (118, y+11)], BLUE)
    c.path([(60, 546), (470, 546)], "#9DAEB4", 2)
    c.label(103, 579, "Итого", 18, INK)
    if frame >= plan["hits"][-1]:
        c.label(241, 579, money(f["total_minor"]), 22, BLUE, 143)
    c.label(396, 579, money(f["expected_minor"]), 22, INK, 136)

    if not locked:
        y = 302+(230*(.5-.5*cos(pulse*tau*2.7)))
        c.path([(54, y), (474, y)], BLUE, 2)
        c.oval(469, y, 6, 6, BLUE)
        c.label(270, 701, "Найдёте раньше ИИ?", 30, BLUE)
        c.label(270, 758, "Сравните суммы", 23, INK, bold=False)
    else:
        c.box(82, 655, 376, 60, BLUE, 30)
        c.label(270, 685, f"Ответ ИИ   /   строка {f['answer']}", 24)
        if check:
            matched = f["answer"] == f["changed"]
            status = "Точно!" if matched else "Промах!"
            c.label(270, 762, f"{status} Подмена в строке {f['changed']}", 28,
                    DARK_GREEN if matched else BRICK)
            c.burst(437, 682, frame-reveal, BLUE)
        else:
            c.label(270, 762, "Сверяем с оригиналом", 24, INK, bold=False)
    return c.image


def mascot(c, x, y, scale, frame, attention, surprise):
    """Local articulated skeleton. Paper folds move with the face, gaze and wrists."""
    bounce = 6*sin(frame*.13) - 13*surprise
    lean = attention*.1

    def joint(u, v):
        return (x+scale*(u*cos(lean)-v*sin(lean)), y+scale*(u*sin(lean)+v*cos(lean)+bounce))

    def patch(points, color):
        c.poly([joint(u, v) for u, v in points], color)

    def link(points, color, size):
        c.path([joint(u, v) for u, v in points], color, size*scale)

    c.oval(x, y+91*scale, 68*scale, 9*scale, "#0C1E2A")
    for sign in (-1, 1):
        hip = joint(29*sign, 37)
        knee = joint(36*sign-3*surprise, 59)
        foot = (x+sign*36*scale, y+83*scale)
        c.path([hip, knee, foot], "#17262E", 13*scale)
        c.path([hip, knee, foot], MINT, 7*scale)
        c.oval(foot[0]+sign*6*scale, foot[1], 19*scale, 9*scale, IVORY)

        elbow = (sign*(98+5*surprise), 26-44*surprise)
        palm = (sign*(104+10*surprise), 2-55*surprise + 8*sin(frame*.12+sign))
        arm = [(sign*58, 0), elbow, palm]
        link(arm, "#102839", 17)
        link(arm, MINT, 10)
        for i in range(3):
            finger = joint(palm[0]+(i-1)*8, palm[1]-10+abs(i-1)*3)
            c.oval(*finger, 6*scale, 9*scale, IVORY)
        c.oval(*joint(*palm), 14*scale, 13*scale, IVORY)

    edge = [(-83, -51), (-52, -44), (-18, -61), (16, -45), (54, -57),
            (87, -44), (74, -3), (82, 39), (46, 34), (11, 51),
            (-18, 38), (-60, 47), (-82, 35), (-73, -6)]
    link(edge+[edge[0]], "#0C3234", 10)
    patch(edge, "#4DC99B")
    for a, b, color in [(0, 1, "#24946F"), (1, 2, "#72E5AD"), (2, 3, "#C1F9B8"),
                        (3, 4, "#85ECBE"), (4, 5, "#47B989"), (5, 6, "#B2F6AE"),
                        (6, 7, "#5DDE9E"), (7, 8, "#188575"), (8, 9, "#3C9976"),
                        (9, 10, "#BAF4AE"), (10, 11, "#89DC9B"), (11, 12, "#1D9070"),
                        (12, 13, "#76DA96"), (13, 0, "#ADF5A3")]:
        patch([edge[a], edge[b], (3, -5)], color)
    link(edge+[edge[0]], "#B8FFD6", 3)
    for sign in (-1, 1):
        link([(sign*69, -25), (sign*63, 0), (sign*68, 23), (sign*53, 23)], "#228067", 3)
    blink = .14 if frame%97 in range(93, 96) else 1.
    for sign in (-1, 1):
        ex, ey = joint(sign*23, -10)
        size = scale*(1+.11*surprise)
        c.oval(ex, ey, 22*size, 28*size*blink, INK)
        c.oval(ex, ey, 19*size, 24*size*blink, IVORY)
        pupil = (ex+5*size*attention, ey+(3-8*surprise)*size*blink)
        c.oval(*pupil, 10*size, 14*size*blink, INK)
        c.oval(pupil[0]+3*size, pupil[1]-6*size*blink, 3*size, 4*size*blink, IVORY)
        link([(sign*11, -34-10*surprise), (sign*35, -40-7*surprise)], INK, 5)
        c.oval(*joint(sign*46, 12), 9*size, 4*size, RED)
    if surprise > .35:
        c.oval(*joint(0, 25), 8*scale, 10*scale, INK)
    else:
        link(bezier((-13, 20), (-6, 32), (6, 32), (13, 20)), INK, 4)


def receipt(plan, frame, width, text):
    c = Canvas(width, text, "#111825", "#34455C")
    rows = plan["facts"]["rows"]
    pair = plan["facts"]["duplicate"]
    last = plan["hits"][-1]
    reveal = plan["reveal"]
    arrived = frame >= reveal
    c.slug("УЧЕБНЫЙ ПРИМЕР   /   ЧЕКОВАЯ ЛЕНТА")
    c.label(270, 123, "Какой платёж", 38)
    c.label(270, 169, "прошёл дважды?", 38)
    # Feed the strip from the printer. Both matching IDs are readable throughout
    # the fixed observation interval before the reveal.
    advance = min(1., (frame-plan["hits"][0])/(last-plan["hits"][0]))
    start = 268+(1-advance)*235
    c.box(88, 531, 364, 33, "#071421", 12)
    c.box(99, 548, 342, 6, "#638092", 2)
    c.box(106, start-28, 329, 566-start, "#102132", 4)
    c.box(105, start-31, 326, 569-start, PAPER)
    for i in range(23):
        x = 105+14*i
        c.poly([(x, start-31), (x+7, start-39), (x+14, start-31)], PAPER)
    for i, row in enumerate(rows):
        y = start+i*47
        if y > 509:
            continue
        active = arrived and i+1 in pair
        color = INK
        if active:
            c.box(111, y-20, 314, 40, GOLD, 5)
            c.oval(117, y, 6, 6, BRICK)
            c.burst(121, y, frame-reveal, GOLD, 28)
        c.label(145, y, f"{i+1:02d}", 18, "#49596F", 46, bold=False)
        c.label(218, y, row["id"], 24, BRICK if active else color, 73)
        c.label(395, y, money(-row["amount_minor"]), 23, color, 134, align="right")
        for k in range(25):
            c.box(122+12*k, y+22, 6, 1, "#B0B9BC")
    if arrived:
        a, b = [start+(i-1)*47 for i in pair]
        c.path([(434, a), (453, a), (453, b), (434, b)], GOLD, 4)
        c.oval(453, (a+b)/2, 5, 5, GOLD)
    reaction = ease((frame-reveal+3)/10)
    if plan["mascot"]:
        mascot(c, 137+15*sin(frame*.05), 668, .95, frame, .8*sin(frame*.047)+.2, reaction)
    x = 377 if plan["mascot"] else 270
    if arrived:
        row = rows[pair[0]-1]
        c.label(x, 618, row["id"]+" × 2", 34, GOLD, 199)
        c.label(x, 668, f"Строки {pair[0]} и {pair[1]}", 22, IVORY, 217)
        c.label(x, 707, money(-row["amount_minor"]), 27, RED, 212)
    else:
        c.label(x, 624, "Сверьте код", 23, IVORY, 210)
        c.label(x, 660, "операции", 23, IVORY, 210)
        for i in range(3):
            c.oval(x-24+24*i, 703+6*sin(frame*.12-i), 5, 5, MINT)
    return c.image
