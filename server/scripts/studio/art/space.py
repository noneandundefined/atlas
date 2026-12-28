"""Causally masked line chart, perspective city fly-through and a two-way flow."""
from bisect import bisect_right
from math import cos, sin

from .canvas import Canvas, GOLD, INK, IVORY, MINT, MUTED, RED, bezier, blend, clamp, ease, ink, lerp, money
from .inquiry import mascot


def chart(plan, frame, width, text):
    c = Canvas(width, text, "#09131D", "#123444")
    f = plan["facts"]
    prices, cut = f["prices"], f["cut"]
    hits = plan["hits"]
    ledger = "entries" in f
    opened = frame >= plan["reveal"]
    # Neither the scale nor the smoothing samples may depend on hidden values.
    limit = len(prices) if opened else cut
    visible = prices[:limit]
    low, high = min(visible), max(visible)
    span = max(1, high-low)
    prefix = min(limit, max(1, bisect_right(hits, frame)))

    def point(i):
        x = 56+428*i/(len(prices)-1)
        return x, 568 - (prices[i]-low)*260/span

    c.slug("УЧЕБНЫЙ ПРИМЕР   /   БАЛАНС" if ledger else "УЧЕБНЫЙ РЯД   /   БЕЗ ПРОГНОЗА")
    c.label(270, 132, "Куда пойдёт линия?", 38)
    c.label(270, 195, "Баланс в рублях" if ledger else "Изменение в пунктах", 21, MUTED, bold=False)
    c.box(31, 253, 478, 377, "#0B222F", 22)
    for i in range(7):
        c.path([(56, 283+52*i), (484, 283+52*i)], "#244351")
    for i in range(9):
        x = 56+53.5*i
        c.path([(x, 284), (x, 596)], "#244351")
    i = min(prefix, limit-1)
    fraction = clamp((frame-hits[i-1])/(hits[i]-hits[i-1]))
    cursor = tuple(lerp(x, y, fraction) for x, y in zip(point(i-1), point(i)))
    x, y = cursor
    c.box(x-13, 274, 26, 331, "#174157", 10)
    c.path([(x, 274), (x, 605)], "#51AAC0", 2)
    c.path([(47, y), (492, y)], "#4C8193", 3)
    c.box(x-17, 586, 34, 24, "#4DCFB0", 8)
    c.label(x, 598, str(prefix), 15, INK, 30)
    for i in range(1, min(prefix+1, limit)):
        a = point(i-1)
        b = point(i)
        fraction = clamp((frame-hits[i-1])/(hits[i]-hits[i-1]))
        tip = tuple(lerp(x, y, fraction) for x, y in zip(a, b))
        color = MINT if i < cut else GOLD
        c.path([a, tip], color, 5)
        c.oval(*a, 4, 4, color)
    x, y = cursor
    size = 16+5*sin(frame*.22)
    c.oval(x, y, size, size, "#356B74")
    c.oval(x, y, 11, 11, INK)
    c.oval(x, y, 7, 7, IVORY)
    if not opened:
        stop, _ = point(cut-1)
        c.box(stop+22, 264, 479-stop, 354, "#243E4C", 11)
        c.label((stop+523)/2, 441, "?", 58, GOLD, max(12, 471-stop))
        c.label(270, 713, "Вверх или вниз?", 31)
        if frame >= hits[cut-1]:
            t = clamp((plan["reveal"]-frame)/(plan["reveal"]-hits[cut-1]))
            c.box(95, 763, 350*t, 5, MINT, 2)
    elif prefix == len(prices):
        delta = prices[-1]-prices[cut-1]
        result = money(prices[-1]*100, True) if ledger else f"{delta:+d}".replace("-", "−")
        detail = "Итог сделок без комиссий" if ledger else f"Было {prices[cut-1]}   →   стало {prices[-1]}"
        c.closing(result, detail, ink(delta))
    else:
        c.label(270, 715, "Смотрим продолжение", 29)
    return c.image


def city(c, x, z, height, color, camera):
    cx, cz, cy, horizon = camera
    radius = .31
    if z-cz < radius+.13:
        return

    def project(x, y, z):
        factor = 500/(z-cz)
        return 270+(x-cx)*factor, horizon+(cy-y)*factor

    left = x-radius
    right = x+radius
    near, far = z-radius, z+radius
    for a, b, light in [((left, far), (left, near), .24),
                        ((right, near), (right, far), .63),
                        ((left, near), (right, near), .41)]:
        if a[0] == b[0] and (a[0]-x)*(cx-a[0]) <= 0:
            continue
        ax, az = a
        bx, bz = b
        corners = [project(ax, 0, az), project(ax, height, az),
                   project(bx, height, bz), project(bx, 0, bz)]
        c.poly(corners, blend(color, INK, light))
        c.path(corners[1:3], color, 3)
        c.path(corners[:2], blend(color, IVORY, .35), 2)
        for i in range(1, int(height/.11)+1):
            y = i*.11
            c.path([project(ax, y, az), project(bx, y, bz)], blend(color, INK, light+.22), 2)
        for i in range(1, 7):
            u, v = lerp(ax, bx, i/7), lerp(az, bz, i/7)
            c.path([project(u, 0, v), project(u, height, v)], blend(color, INK, .28))
    if cy > height:
        c.poly([project(x, height, z) for x, z in
                [(left, near), (right, near), (right, far), (left, far)]], blend(color, IVORY, .3))


def towers(plan, frame, width, text):
    c = Canvas(width, text, "#111A35", "#733D5C")
    f = plan["facts"]
    ledger = "entries" in f
    heights = f["heights"]
    maximum = max(heights)
    t = clamp(frame/plan["reveal"])
    approach = ease(t/.58)
    retreat = ease((t-.58)/.42)
    cx = (.34 + .43*sin(frame*.024))*(1-retreat)
    cz = -6.5+5.23*approach-2.37*retreat
    cy = 1.27+.54*retreat
    horizon = 395-41*retreat
    camera = (cx, cz, cy, horizon)
    c.oval(362-70*approach, horizon-32, 84, 84, "#FFAB76")
    for i in range(23):
        x = 28*i-42-cx*21
        h = 30+(i*137)%92
        c.box(x, horizon-h, 27, h, "#353054")
    c.box(0, horizon, 540, 960-horizon, "#111D32")
    for i in range(-10, 11):
        c.path([(270, horizon), (270+(i-cx)*120, 860)], "#39405A")
    for i in range(-8, 24):
        if i-cz > 0:
            y = horizon+cy*500/(i-cz)
            c.path([(0, y), (540, y)], "#303C5D")

    colors = (MINT, RED, GOLD)
    for i in range(3):
        city(c, i-1., 0, 2.22*heights[i]/maximum, colors[i], camera)
    # Foreground towers create moving occlusions during the inbound pass only.
    if t < .58:
        for i in range(3):
            for side in (-1, 1):
                city(c, side*1.41, -2.4-i*1.28, 1.9+(i%2)*.75, "#415681", camera)
    c.box(0, 0, 540, 191, "#101C33")
    c.slug("УЧЕБНЫЙ ПРИМЕР   /   ОБЩАЯ ШКАЛА")
    c.label(270, 129, "Что выше?", 40)
    if frame >= plan["reveal"]:
        for i, size in enumerate(heights):
            x = 270+(i-1)*150
            value = size
            if ledger and i == 2:
                value = f["net_minor"]//100
            c.label(x, 687, f["labels"][i], 20, IVORY, 133)
            data = money(value*100) if ledger else str(size)
            c.label(x, 733, data, 28, colors[i], 136)
        c.label(270, 791, "Суммы по модулю, ₽" if ledger else "Высота в условных единицах", 18, MUTED)
    return c.image


def volumes(facts, count, packets):
    # Floor at cumulative boundaries, not per packet. Last packet absorbs the remainder.
    total = facts["total_minor"]*count//packets
    fee = facts["fee_minor"]*count//packets
    return total-fee, fee


def pipe(plan, frame, width, text):
    c = Canvas(width, text, "#061626", "#153947")
    f, hits = plan["facts"], plan["hits"]
    count = bisect_right(hits, frame)
    net, fee = volumes(f, count, len(hits))
    c.slug("МОДЕЛЬ   /   ДЕНЕЖНЫЙ ПОТОК")
    c.label(270, 124, "Куда уходит комиссия?", 34)
    c.label(270, 187, money(f["total_minor"]), 36, GOLD)
    source = [(270, y) for y in range(228, 329, 5)]
    for x, amount, color in [(128, net, MINT), (412, fee, RED)]:
        curve = bezier((270, 328), (270, 385), (x, 349), (x, 431), 36)
        for path in (source, curve):
            for thickness, shade in [(30, "#678A97"), (25, "#193C4A"), (14, "#0D2331")]:
                c.path(path, shade, thickness)
        c.box(x-87, 430, 174, 193, "#7DA1AD", 18)
        c.box(x-82, 435, 164, 183, INK, 14)
        fill = amount*169/f["total_minor"]
        if fill:
            c.box(x-78, 613-fill, 156, fill, color, 9)
            c.oval(x, 613-fill, 77, min(6, fill*.5), blend(color, IVORY, .43))
        for i in range(1, 5):
            y = 613-33.8*i
            c.path([(x-74, y), (x-51, y)], IVORY, 2)
        c.path([(x+64, 459), (x+64, 576)], "#91BBC7", 3)
        for i, hit in enumerate(hits):
            start = hits[i-1] if i else -10
            if start <= frame < hit:
                points = source+curve
                u, v = points[int((frame-start)/(hit-start)*len(points))]
                c.oval(u, v, 9, 9, color if v > 328 else GOLD)
                c.oval(u-3, v-3, 3, 3, IVORY)
        c.label(x, 663, "Осталось" if x < 270 else "Комиссия", 21)
        c.label(x, 711, money(amount), 25, color, 180)
    if plan["mascot"]:
        reaction = ease((frame-plan["reveal"]+5)/12)
        mascot(c, 270, 538, .44, frame, sin(frame*.06), reaction)
    if frame >= plan["reveal"]:
        c.label(270, 784, f"{money(net)} + {money(fee)} = {money(net+fee)}", 22, GOLD)
    return c.image
