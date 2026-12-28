"""A portrait camera, using 540 by 960 logical units at every resolution."""
from functools import lru_cache
from math import cos, sin, tau

import numpy as np
from PIL import Image, ImageColor, ImageDraw, ImageFont


INK = "#0A1C28"
MUTED = "#A6BDCA"
IVORY = "#FFF9EC"
MINT = "#5DEABD"
RED = "#FF7868"
GOLD = "#FFD67B"
SOFT = "#D6E6EC"


def clamp(x):
    return max(0., min(x, 1.))


def ease(x):
    x = clamp(x)
    return x * x * (3 - 2*x)


def lerp(a, b, t):
    return a + (b-a)*t


def blend(a, b, t):
    left = ImageColor.getrgb(a)
    right = ImageColor.getrgb(b)
    return tuple(round(lerp(x, y, clamp(t))) for x, y in zip(left, right))


def number(n):
    return f"{abs(n):,}".replace(",", " ")


def money(minor, signed=False):
    whole, cents = divmod(abs(minor), 100)
    prefix = "−" if minor < 0 else "+" if signed and minor else ""
    return prefix + number(whole) + (f",{cents:02d}" if cents else "") + " ₽"


def ink(value):
    return RED if value < 0 else MINT if value > 0 else IVORY


@lru_cache(maxsize=80)
def font(px, bold=True):
    return ImageFont.truetype("DejaVuSans" + ("-Bold" if bold else "") + ".ttf", max(1, px))


@lru_cache(maxsize=192)
def lettering(value, px, limit, bold):
    # Pre-rasterise monochrome masks. The same text can be moved or lit differently.
    while True:
        face = font(px, bold)
        left, top, right, bottom = face.getbbox(value)
        if right-left <= limit or px <= 1:
            break
        px = max(1, min(px-1, int(px*limit/(right-left))))
    mask = Image.new("L", (max(1, right-left), max(1, bottom-top)))
    ImageDraw.Draw(mask).text((-left, -top), value, font=face, fill=255)
    return mask


@lru_cache(maxsize=4)
def backdrop(width, height, edge, light):
    # A single area light and fine fixed grain keep the shadow gradients intact at 8 bits.
    y, x = np.mgrid[0:240, 0:135].astype(np.float32)
    weight = np.exp(-((x - 57)**2 / 4800 + (y - 105)**2 / 7500))[:, :, None]
    rgb = np.array(ImageColor.getrgb(edge)) * (1-weight) + np.array(ImageColor.getrgb(light))*weight
    result = Image.fromarray(rgb.astype(np.uint8)).resize((width, height), Image.Resampling.BICUBIC)
    grain = np.random.default_rng(42).integers(-2, 3, (height, width, 1), dtype=np.int16)
    return Image.fromarray((np.asarray(result)+grain).clip(0, 255).astype(np.uint8))


class Canvas:
    def __init__(self, width, text, edge="#07131E", light="#193847"):
        self.scale = width / 540
        self.text = text
        self.image = backdrop(width, round(width * 16/9), edge, light).copy()
        self.pen = ImageDraw.Draw(self.image)

    def pt(self, x, y):
        return round(x*self.scale), round(y*self.scale)

    def path(self, points, color, width=1):
        self.pen.line([self.pt(*p) for p in points], color, max(1, round(width*self.scale)), joint="curve")

    def poly(self, points, color):
        self.pen.polygon([self.pt(*p) for p in points], color)

    def box(self, x, y, w, h, color, radius=0):
        if w <= 0 or h <= 0:
            return
        rect = self.pt(x, y) + self.pt(x+w, y+h)
        if radius:
            self.pen.rounded_rectangle(rect, round(radius*self.scale), color)
        else:
            self.pen.rectangle(rect, color)

    def oval(self, x, y, rx, ry, color):
        if rx > 0 and ry > 0:
            self.pen.ellipse(self.pt(x-rx, y-ry) + self.pt(x+rx, y+ry), color)

    def label(self, x, y, value, size, color=IVORY, limit=460, *, bold=True, align="center"):
        if not self.text or not value:
            return
        px, available = self.pt(size, limit)
        mask = lettering(str(value), px, max(1, available), bold)
        offset = {"left": 0, "center": mask.width//2, "right": mask.width}[align]
        a, b = self.pt(x, y)
        left, top = a-offset, b-mask.height//2
        if min(left, top) < 0 or left+mask.width > self.image.width or top+mask.height > self.image.height:
            raise ValueError("Text outside portrait camera")
        self.image.paste(color, (left, top, left+mask.width, top+mask.height), mask)

    def burst(self, x, y, age, color, length=38):
        if 0 <= age < 12:
            t = age/12
            for i in range(10):
                a = tau*i/10 + .2
                start = length*(.1+1.3*t)
                end = start+length*.55*(1-t)
                self.path([(x+r*cos(a), y+r*sin(a)) for r in (start, end)], color, 3*(1-t))

    def slug(self, label, color=MUTED):
        self.label(270, 69, label, 15, color)

    def closing(self, title, detail, color=IVORY):
        self.label(270, 728, title, 44, color, 436)
        self.label(270, 781, detail, 21, SOFT, 440, bold=False)


def bezier(a, b, c, d, steps=16):
    points = []
    for i in range(steps+1):
        t = i/steps
        points.append(tuple((1-t)**3*x + 3*t*(1-t)**2*y + 3*t*t*(1-t)*z + t**3*w
                            for x, y, z, w in zip(a, b, c, d)))
    return points
