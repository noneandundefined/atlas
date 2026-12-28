"""Short illustrated explainers. Only the approved heading and narration become text."""
from bisect import bisect_right
from functools import lru_cache
from math import cos, exp, pi, sin, tau

from .canvas import Canvas, GOLD, INK, IVORY, MINT, RED, bezier, blend, ease, font, lerp


SKY = "#74CFFF"
PURPLE = "#B7A1FF"
AMBER = "#FFA725"
JADE = "#0CB999"
LIGHT = "#EAFFF9"


@lru_cache(maxsize=256)
def caption(value, heading):
    """Fit at delivery resolution, including very long indivisible words."""
    limit = 844
    words = value.split()
    rows = 2 if heading else 3
    for size in range(49 if heading else 28, 12, -1):
        face = font(2*size)
        lines, current = [], ""
        for word in words:
            trial = (current+" "+word).strip()
            if face.getlength(trial) > limit:
                if current:
                    lines.append(current)
                while face.getlength(word) > limit:
                    split = len(word)-1
                    while split > 1 and face.getlength(word[:split]) > limit:
                        split -= 1
                    lines.append(word[:split])
                    word = word[split:]
                current = word
            else:
                current = trial
        if current:
            lines.append(current)
        if 0 < len(lines) <= rows:
            return size, lines
    raise ValueError("caption_bounds")


def typeset(c, value, heading):
    size, lines = caption(value, heading)
    center = 148 if heading else 739
    leading = 1.16*size if heading else 1.37*size
    for i, line in enumerate(lines):
        y = center + (i-(len(lines)-1)/2)*leading
        c.label(265, y, line, size, IVORY if heading else LIGHT, limit=422)


def glint(c, x, y, r, color=IVORY):
    if r >= 1:
        c.poly([(x, y-r), (x+.17*r, y-.18*r), (x+.75*r, y), (x+.17*r, y+.18*r),
                (x, y+r), (x-.17*r, y+.18*r), (x-.75*r, y), (x-.17*r, y-.18*r)], color)


def ring(x, y, rx, ry, angle=0, sweep=tau, count=64):
    return [(x+rx*cos(angle+sweep*i/count), y+ry*sin(angle+sweep*i/count)) for i in range(count+1)]


def coin(c, x, y, r, tilt):
    """A stamped token with a moving specular stripe and a reeded side wall."""
    rx = r*(.24+.76*abs(cos(tilt)))
    depth = r*.16*sin(tilt)
    x -= depth/2
    for j in reversed(range(1, 7)):
        c.oval(x+depth*j/6, y, rx, r, ("#B0510D", "#FFB838", "#8B4013")[j%3])
    for factor, color in [(1, "#FFF6AC"), (.96, "#FFC138"), (.87, "#BF640E"),
                          (.81, "#FFE270"), (.77, "#F29916")]:
        c.oval(x, y, rx*factor, r*factor, color)
    c.path(ring(x, y, rx*.91, r*.91, tilt-2.7, 1.6, 21), "#FFF9CC", r*.045)
    for shift, color in [(.085, "#A95A10"), (-.022, "#FFF9CC"), (0, "#FFDE6C")]:
        cy = y+r*shift
        c.poly([(x, cy-.57*r), (x+.18*rx, cy-.16*r), (x+.52*rx, cy),
                (x+.18*rx, cy+.16*r), (x, cy+.57*r), (x-.18*rx, cy+.16*r),
                (x-.52*rx, cy), (x-.18*rx, cy-.16*r)], color)


def disc(c, x, y, radius, depth, face, side, ratio=.32):
    c.oval(x, y+depth, radius, radius*ratio, side)
    c.box(x-radius, y, radius*2, depth, side)
    c.oval(x, y, radius, radius*ratio, face)
    c.path(ring(x, y, radius, radius*ratio, .14, 2.85), blend(face, IVORY, .62), 2)


def slab(c, x, y, w, h, depth, color):
    c.box(x, y+depth, w, h, blend(color, INK, .64), 13)
    c.box(x, y, w, h, color, 13)
    c.box(x+8, y+2, w-16, 3, blend(color, IVORY, .57), 2)


def leaf(c, start, end, size, tone):
    x, y = start
    a, b = end
    span = size if a > x else -size
    left = bezier(start, (x-span*.32, y-size*.73), (a-span, b-5), end)
    right = bezier(end, (a+span*.1, b+size*.57), (x+span*.4, y+size*.15), start)
    center = bezier(start, (x, y-size*.27), (a-span*.34, b+size*.22), end)
    c.poly(left+right, tone)
    c.poly(left+center[::-1], blend(tone, LIGHT, .43))
    c.path(center, "#D1FFB7", 2)


def invest(c, t):
    # A token sinks into the soil as the two shoots uncurl in opposite directions.
    disc(c, 265, 581, 152, 15, "#1C7082", "#12435A")
    disc(c, 265, 564, 129, 18, "#3CA5AC", "#116175")
    c.oval(265, 564, 109, 29, "#0E3140")
    settle = ease(t/.47)
    x = 265-48*(1-settle)+6*sin(t*tau)
    y = 390+94*settle-9*sin(t*tau*1.6)
    coin(c, x, y, 101-26*settle, .69*cos(t*tau+.4))
    glint(c, x-55, y-65, 20*(.5+.5*cos(t*tau*3)))
    stem = 506-115*ease((t-.05)/.55)
    tip = 268+14*cos(4.5*t)
    c.path(bezier((258, 552), (221, 467), (tip+21, stem+18), (tip, stem)), "#086253", 15)
    c.path(bezier((256, 549), (219, 467), (tip+19, stem+18), (tip, stem)), MINT, 7)
    for i, sign in enumerate((1, -1, 1)):
        growth = ease((t-.045-i*.12)/.51)
        if not growth:
            continue
        origin = (tip, stem+35-i*20)
        end = (tip+sign*growth*(142-i*20), origin[1]-growth*(53+i*33+12*sin(7*t+i)))
        leaf(c, origin, end, 76*growth, (JADE, "#62E794", "#19D8AC")[i])
    for i, sign in enumerate((-1, 1)):
        a = tau*(t+.43*i)
        coin(c, 266+sign*(152+27*cos(a)), 437+78*sin(a), 23+4*cos(a), a+.3)


def tower(c, x, y, w, h, tone, t):
    # Project the two facades and roof from a single rectangular footprint.
    peak = y-h
    slant = .24*w
    c.poly([(x-w, y-slant), (x-w, peak-slant), (x, peak), (x, y)], tone)
    c.poly([(x, y), (x, peak), (x+w, peak-slant), (x+w, y-slant)], blend(tone, INK, .5))
    c.poly([(x-w, peak-slant), (x, peak-slant*2), (x+w, peak-slant), (x, peak)],
           blend(tone, IVORY, .5))
    for i in range(int((h-8)/22)):
        row = peak+13+22*i
        for sign in (-1, 1):
            a, b = x+sign*w*.13, x+sign*w*.88
            color = GOLD if (i+int(t*9)+sign)%6 == 0 else "#144061" if sign < 0 else "#102D46"
            c.path([(a, row-slant*.13), (b, row-slant*.88)], color, 8)
    c.path([(x, peak), (x, y)], LIGHT, 2)


def company(c, t):
    disc(c, 266, 561, 201, 16, "#225675", "#0A2139")
    for i, (x, h, tone) in enumerate(((144, 145, SKY), (381, 189, PURPLE), (265, 239, MINT))):
        rise = .48+.52*ease((t-i*.075)/.48)
        y = 585 if i == 2 else 544
        x += 16*sin(4*t+i*.3)
        tower(c, x, y, 71 if i == 2 else 55, h*rise, tone, t)
        if i == 2:
            top = y-h*rise-34
            gap = 38+23*cos(t*tau)
            c.path([(x, top), (x, top-gap)], GOLD, 3)
            coin(c, x, top-gap, 42, .94*sin(t*7))
            glint(c, x+30, top-gap-25, 16*(.6+.4*sin(14*t)))


def arrow(c, points, tone):
    (x0, y0), (x, y) = points[-2:]
    length = max(1, ((x-x0)**2+(y-y0)**2)**.5)
    dx, dy = (x-x0)/length, (y-y0)/length
    for depth, color in [(10, blend(tone, INK, .65)), (0, tone)]:
        c.path([(a, b+depth) for a, b in points], color, 17)
        c.poly([(x+dx*18, y+dy*18+depth), (x-20*dx-24*dy, y-20*dy+24*dx+depth),
                (x-20*dx+24*dy, y-20*dy-24*dx+depth)], color)
    c.path([(a-2, b-5) for a, b in points], blend(tone, IVORY, .58), 3)


def market(c, t, loss=False):
    color = RED if loss else MINT
    heights = (170, 239, 157, 213, 106, 52) if loss else (60, 109, 85, 177, 139, 238)
    points = []
    for i, h in enumerate(heights):
        x = 91+68*i
        height = h*(.63+.37*ease((t-i*.065)/.53))+11*sin(t*7+i)
        disc(c, x, 568-height, 26, height, color, blend(color, INK, .61))
        points.append((x, 511-height))
    arrow(c, points, color)
    if loss:
        for i in range(3):
            phase = (t*.95+i/3)%1
            coin(c, 158+i*121+28*sin(t*6+i), 252+341*phase**2, 32, phase*9)
    else:
        at = t*4.99
        a, b = points[int(at):int(at)+2]
        coin(c, lerp(a[0], b[0], at%1), lerp(a[1], b[1], at%1)-28, 33, t*9)


def dividend(c, t):
    for i in range(4):
        disc(c, 104+i*46, 514-38*i, 20, 67+38*i, "#A9FFF1", "#07877E")
    arrow(c, [(80, 454), (125, 389), (166, 411), (244, 301+19*sin(7*t))], MINT)
    x = 365+10*sin(t*tau)
    slab(c, x-84, 433, 171, 126, 14, "#227569")
    for i in range(3):
        u = (t*1.53+i/3)%1
        coin(c, x+31*sin(u*6), 276+224*u*u, 34+7*u, 6*u)
    slab(c, x-86, 467, 176, 113, 12, JADE)
    slab(c, x+17, 501, 81, 39, 5, "#154460")
    c.oval(x+38, 520, 9, 9, GOLD)


def compare(c, t):
    angle = .32*sin(t*tau*1.44+.4)*(.95-.48*t)
    disc(c, 266, 588, 96, 17, "#6792BA", "#20537E")
    c.poly([(226, 589), (266, 342), (305, 589)], "#426F9F")
    c.poly([(226, 589), (266, 342), (266, 589)], SKY)
    for sign, tone in [(-1, MINT), (1, PURPLE)]:
        x, y = 266+sign*136*cos(angle), 349+sign*136*sin(angle)
        c.path([(266, 349), (x, y)], GOLD, 13)
        c.path([(x-65, y+159), (x, y), (x+65, y+159)], GOLD, 3)
        disc(c, x, y+159, 72, 12, GOLD, "#B35918")
        for i in range(3):
            disc(c, x, y+144-i*23, 39, 15, tone, blend(tone, INK, .41))
    c.oval(266, 349, 22, 22, AMBER)
    c.oval(266, 349, 12, 12, IVORY)


def dial(c, t):
    x, y = 265, 431+9*sin(6*t)
    for r, color in [(172, "#125263"), (165, MINT), (156, "#16334A")]:
        c.oval(x, y, r, r, color)
    for i in range(60):
        a = i*tau/60
        c.path([(x+r*cos(a), y+r*sin(a)) for r in (123 if i%5 == 0 else 137, 143)],
               IVORY if i%5 == 0 else SKY, 4 if i%5 == 0 else 2)
    for a, r, tone in [(t*8-2, 117, GOLD), (t*.66+.5, 85, MINT)]:
        c.path([(x, y), (x+r*cos(a), y+r*sin(a))], tone, 11)
    c.oval(x, y, 16, 16, IVORY)
    c.path(ring(x, y, 184, 184, -pi/2, t*tau, 100), GOLD, 6)


def gears(c, t):
    for x, y, r, direction, tone in [(201, 469, 105, 1, SKY), (359, 346, 74, -1, GOLD)]:
        phase = t*direction*2.9*105/r
        teeth = 14 if direction == 1 else 10
        for depth, color in ((14, blend(tone, INK, .55)), (0, tone)):
            path = []
            for i in range(teeth*4):
                a = phase+i*tau/(teeth*4)
                radius = r*(1.105 if i%4 in (1, 2) else .91)
                path.append((x+radius*cos(a), y+depth+radius*sin(a)))
            c.poly(path, color)
        c.oval(x, y, .62*r, .62*r, "#14334A")
        c.oval(x, y+6, .35*r, .35*r, blend(tone, INK, .5))
        c.oval(x, y, .31*r, .31*r, tone)
        for i in range(4):
            a = phase+i*pi/2
            c.oval(x+.78*r*cos(a), y+.78*r*sin(a), 6, 6, IVORY)


def idea(c, t):
    x, y = 265, 404+15*sin(7*t)
    for i in range(11):
        a = pi*.81+i*.138*pi
        r = 164+26*sin(8*t+i)
        c.path([(x+d*cos(a), y+d*sin(a)) for d in (135, r)], GOLD, 7)
    c.poly([(x-91, y+60), (x+91, y+60), (x+52, y+144), (x-52, y+144)], AMBER)
    c.oval(x, y, 111, 111, AMBER)
    for i in range(18):
        c.oval(x-1.6*i, y-i*2, 103-i*4, 103-i*4, blend(AMBER, "#FFFFAE", i/17))
    c.path([(x-24, y+146), (x-43, y-6), (x, y+25), (x+43, y-6), (x+24, y+146)], IVORY, 8)
    for i in range(3):
        disc(c, x, y+134+17*i, 51-6*i, 13, LIGHT, "#497EA3", .16)
    glint(c, x-56, y-56, 23+11*sin(t*9))


def result(c, t):
    x, y = 246, 447
    for i, color in enumerate(("#982F44", RED, IVORY, RED, IVORY, RED)):
        r = (171 if i == 0 else 166-30*(i-1))*(1+.04*sin(t*7))
        c.oval(x+(-14 if not i else 0), y+(9 if not i else 0), .86*r, r, color)
    travel = 1-ease(t/.45)
    shake = max(0, t-.45)
    dx = 71*travel
    tip = (x+dx, y-dx)
    tail = (400+dx*.67, 307-dx*.42+43*sin(shake*47)*exp(-shake*8))
    c.path([tip, tail], GOLD, 13)
    a, b = tail
    c.poly([(a-25, b+18), (a-31, b-20), (a+14, b-57), (a+13, b-15),
            (a+54, b-18), (a+11, b+24)], MINT)
    if t >= .45:
        c.burst(x, y, shake*88, GOLD, 54)


def bond(c, t):
    y = 269+17*sin(6*t)
    slab(c, 112, y, 305, 297, 15, IVORY)
    c.path([(130, y+20), (397, y+20), (397, y+276), (130, y+276), (130, y+20)], "#CF9C49", 3)
    for i in range(6):
        width = (201 if i else 146)*ease(.44+t*3-i*.13)
        c.box(265-width/2, y+52+i*29, width, 9, "#3B6181" if i else "#0BA681", 4)
    mark = y+237-51*(1-ease(t*2.4))
    c.poly([(305, mark), (284, mark+96), (318, mark+78), (346, mark+99), (370, mark)], RED)
    coin(c, 335, mark, 54, .39*sin(t*7))


def portfolio(c, t):
    phase = t*1.8
    for i, color in sorted(enumerate((MINT, GOLD, SKY, PURPLE)),
                           key=lambda pair: sin(phase+pair[0]*pi/2+pi/4)):
        a = phase+i*pi/2
        gap = 18+12*sin(8*t+i)
        x = 265+gap*cos(a+pi/4)
        y = 416+gap*sin(a+pi/4)-33*sin(6*t+i)
        path = [(x, y)]+ring(x, y, 168, 105, a, pi/2)
        for d in range(61, 0, -6):
            c.poly([(u, v+d) for u, v in path], blend(color, INK, .48))
        c.poly(path, color)
        c.path(path+[path[0]], blend(color, IVORY, .4), 2)


VISUALS = {"invest": invest, "company": company, "dividend": dividend, "price": market,
           "risk": lambda c, t: market(c, t, True), "compare": compare, "time": dial,
           "process": gears, "idea": idea, "result": result, "bond": bond, "portfolio": portfolio}


def explainer(plan, frame, width, text):
    shots = plan["facts"]["scenes"]
    hits = plan["hits"]
    i = bisect_right(hits, frame)-1
    end = hits[i+1] if i+1 < len(shots) else plan["frames"]
    shot = shots[i]
    visual = shot["visual"]
    t = (frame-hits[i])/(end-hits[i])
    color = RED if visual == "risk" else MINT
    c = Canvas(width, text, "#060F20", "#452138" if visual == "risk" else "#114A54")
    c.oval(265, 616, 171, 18, "#091B2B")
    for j in range(14):
        a = 2.4*j+t*.32
        glint(c, 265+(199+j%3*14)*cos(a), 430+188*sin(a), 6+5*sin(j+t*8), color if j%2 else GOLD)
    VISUALS[visual](c, t)
    if text:
        for n in range(len(shots)):
            w = 414/len(shots)
            x = 58+w*n
            c.box(x, 66, w-6, 4, "#314451", 2)
            if n <= i:
                c.box(x, 66, (w-6)*(1 if n < i else t), 4, color, 2)
        typeset(c, shot["heading"], True)
        typeset(c, shot["line"], False)
    return c.image
