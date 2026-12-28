"""Orthographic coin cylinders with procedural relief, reeded edges and stacked LOD."""
from bisect import bisect_right
from functools import lru_cache
from math import cos, exp, pi, sin, sqrt, tau

import numpy as np
from PIL import Image, ImageDraw

from .canvas import Canvas, GOLD, IVORY, MINT, MUTED, RED, clamp, ease, font, lerp, money, number


def coin_state(plan, frame):
    step = bisect_right(plan["hits"], frame)
    return step, plan["facts"]["counts"][step]


@lru_cache(maxsize=64)
def towers(count):
    # Equal-sized hex cells. A short stack fills first, then its outer rings.
    cells = [(x+y*.5, y*sqrt(.75)) for y in range(-4, 5) for x in range(-4, 5)
             if abs(x+y) <= 4]
    cells.sort(key=lambda point: round(point[0]**2+point[1]**2, 4))
    count_cells = next((k for k in (1, 7, 19, 37, 61) if count <= 12*k), 61)
    weights = [6.8-sqrt(x*x+y*y) for x, y in cells[:count_cells]]
    total = sum(weights)
    stack = [int(count*w/total) for w in weights]
    for i in range(count - sum(stack)):
        stack[i] += 1
    return tuple((x, y, n) for (x, y), n in zip(cells, stack) if n)


@lru_cache(maxsize=96)
def face(width, marked):
    # The die is embossed before projection, so the lettering follows the metal surface.
    n = max(72, width)
    image = Image.new("RGBA", (n, n))
    pen = ImageDraw.Draw(image)
    for border, fill in ((0, "#773514"), (.004, "#FFFEBC"), (.017, "#EEA638"),
                         (.032, "#AD5616"), (.044, "#FFE78A"), (.049, "#D8841C"),
                         (.07, "#FFCB55"), (.084, "#F2A834")):
        p = round(n*border)
        pen.ellipse((p, p, n-p-1, n-p-1), fill)
    for k in range(72):
        x, y = cos(k*tau/72), sin(k*tau/72)
        pen.line([(n*(.5+r*x), n*(.5+r*y)) for r in (.432, .45)], "#FFF4A6", max(1, n//190))
    if marked:
        stamp = font(round(.72*n))
        for offset, fill in ((.025, "#A45522"), (-.008, "#FFFCD3"), (.001, "#FFE583")):
            pen.text((n*(.5+offset*.4), n*(.472+offset)), "₽", font=stamp, fill=fill, anchor="mm")
    for sign in (-1, 1):
        for k in range(8):
            angle = -.37 + k*.15
            x = n*(.5+.346*sign*cos(angle))
            y = n*(.5+.346*sin(angle))
            pen.ellipse((x-.012*n, y-.012*n, x+.012*n, y+.012*n), "#FFF5B2")
    # A brushed diagonal highlight is fixed to the key light.
    rgba = np.asarray(image).copy()
    u = np.linspace(-1, 1, n, dtype=np.float32)
    distance = u[:, None]+u[None, :]*1.3+.32
    light = 1+.17*np.exp(-distance**2/.09)-.12*abs(np.sin(distance*2.7))
    rgba[:, :, :3] = np.clip(rgba[:, :, :3]*light[:, :, None], 0, 255)
    return Image.fromarray(rgba).resize((width, max(2, round(.437*width))), Image.Resampling.LANCZOS)


@lru_cache(maxsize=128)
def profile(width):
    # A full cylinder in cross section. Rows follow its projected lower rim.
    x = np.arange(width)
    u = (x+.5)/width
    v = np.maximum(0, 1-(2*u-1)**2)
    edge = np.rint(width*.2185*(1+np.sqrt(v))).astype(np.int32)
    weight = np.interp(u, [0, .08, .28, .36, .44, .6, .76, .9, 1],
                      [.52, .23, .95, .7, .85, .43, .14, .74, .22])
    weight += .075*np.sin(u*180)
    base = np.array([101, 41, 12]) + weight[:, None]*np.array([180, 161, 67])
    return edge, base


def cylinder(canvas, x, floor, diameter, height, count):
    px, py = canvas.pt(x-diameter/2, floor-height-diameter*.2185)
    width = max(3, round(canvas.scale*diameter))
    h = max(1, round(height*canvas.scale))
    top = face(width, canvas.text)
    edge, base = profile(width)
    # At high counts one groove denotes a group. Totals always use the undiscretised count.
    y = np.arange(top.height+h)[:, None]-edge[None, :]
    thickness = max(3., width*.108, h / count)
    bands = (y % thickness)/thickness
    scale = np.where(bands < .16, 1.36, np.where(bands >= .71, .53, 1.))
    rgba = np.zeros((top.height+h, width, 4), dtype=np.uint8)
    rgba[:, :, :3] = np.clip(base[None, :, :]*scale[:, :, None], 0, 255)
    rgba[:, :, 3] = ((y >= -2) & (y < h))*255
    side = Image.fromarray(rgba)
    canvas.image.paste(side, (px, py), side)
    canvas.image.paste(top, (px, py), top)


def coins(plan, frame, width, text):
    c = Canvas(width, text, "#090E1B", "#263846")
    hits, facts = plan["hits"], plan["facts"]
    reveal = plan["reveal"]
    step, count = coin_state(plan, frame)
    next_hit = hits[step] if step < len(hits) else plan["frames"]
    last_hit = hits[step-1] if step else 0
    t = clamp((frame-last_hit)/max(1, next_hit-last_hit))
    phase = step+t
    # The answer occupies [reveal, cut). The last frame meets the original camera.
    cut = plan["frames"]*443//480
    end = ease((frame+1-cut)/(plan["frames"]-cut))
    if end:
        count, step = facts["counts"][0], 0
        phase = -(1-end)
    spin = .06*phase + plan["seed"]%31*.002
    for r in (225, 238, 340):
        ring = [(270+r*cos(a), 511+r*.44*sin(a)) for a in (i*tau/120 for i in range(121))]
        c.path(ring, "#354352")
    for i in range(32):
        a = i*2.39996 + spin*.5
        x, y = 270+(130+i*4)*cos(a), 449+(115+i*4)*sin(a)
        c.oval(x, y, .9, .9, "#926B37")

    rows = towers(count)
    # Pre-commit motion has no associated value. A column's contribution changes
    # only on its contact frame. Animate growth over the compiler's action window.
    grow = 0.
    if not end and step < len(hits):
        grow = ease(1-(next_hit-frame)/min(13, next_hit-last_hit))
    target = towers(count*2) if grow else rows
    current = {(x, y): n for x, y, n in rows}
    old_max = max(n for _, _, n in rows)
    new_max = max(n for _, _, n in target)
    distance = .95 + 6.6 * (1-exp(-max(0, phase)/5.5))**2.25 + .087*phase
    d = 336/distance
    # A cell is separated by one diameter in the ground plane. Small counts are literal.
    def fitted(cells):
        return min(d, 456/(2*max(abs(x*cos(spin)-y*sin(spin)) for x, y, _ in cells)+1))

    diameter = lerp(fitted(rows), fitted(target), grow)
    if end:
        diameter = 660*(1-end)+336/.95*end
    def height(n, peak, step):
        capacity = 104+92*clamp(step/18)
        # A widening field of view compresses tall piles. A fresh doubling
        # raises each occupied cell above the previous settled level.
        pitch = min(diameter*.103, capacity/peak)
        return n*pitch

    peak = lerp(height(old_max, old_max, step), height(new_max, new_max, step+1), grow)
    base = 469 + min(87, peak*.55)
    projected = []
    for x, y, n in target:
        old = current.get((x, y), 0)
        h = lerp(height(old, old_max, step), height(n, new_max, step+1), grow)
        h *= 1+.17*sin(pi*grow)
        if h < .2:
            continue
        projected.append((y*cos(spin)+x*sin(spin), 270+diameter*(x*cos(spin)-y*sin(spin)),
                          max(1, round(lerp(old, n, grow))), h))
    impact = 0 if end else frame-last_hit
    knock = 6*exp(-impact/4)*sin(impact*.63) if step else 0
    for depth, x, n, h in projected:
        y = base+depth*diameter*.437+knock
        c.oval(x, y+5, diameter*.51, diameter*.24, "#0E1824")
    for depth, x, n, h in sorted(projected):
        y = base+depth*diameter*.437+knock
        cylinder(c, x, y, diameter, h, n)
    if step and not end:
        c.burst(270, base-peak, impact, GOLD, diameter*.52)

    initial = f"{money(facts['target_minor'])} или 1 ₽?"
    c.slug("МАТЕМАТИКА   /   УДВОЕНИЕ", GOLD)
    c.label(270, 132, initial, 36)
    c.label(270, 190, f"Шаг {step} из {facts['steps']}", 22, MUTED, bold=False)
    dots = len(hits)
    for i in range(dots):
        c.box(65+i*410/dots, 222, 410/dots-3, 5, GOLD if i < step else "#45576A", 2)
    c.label(270, 723, number(count)+" ₽", 61, GOLD, 450)
    if frame >= reveal and not end:
        delta = facts["advantage_minor"]
        result = "Суммы равны" if not delta else f"Разница {money(delta, True)}"
        c.label(270, 786, result, 26, MINT if delta >= 0 else RED)
    else:
        c.label(270, 786, "Сколько получится?", 22, IVORY, bold=False)
    return c.image
