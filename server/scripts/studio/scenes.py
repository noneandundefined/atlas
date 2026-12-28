"""Re-entrant CPU renderer. A frame depends on its compiled plan and index only."""
from PIL import Image, ImageDraw

from .art.canvas import ease, INK
from .art.explainer import explainer
from .art.inquiry import audit, receipt
from .art.ledger import scales, hands, rewind
from .art.mint import coins
from .art.space import chart, towers, pipe


SCENES = {"coins": coins, "scales": scales, "hands": hands, "rewind": rewind,
          "audit": audit, "receipt": receipt, "chart": chart, "towers": towers, "pipe": pipe,
          "explainer": explainer}


def opening_camera(image, frame, opening):
    if not opening or frame >= 42:
        return image
    amount = 1-ease(frame/42)
    w, h = image.size
    if opening == 1:
        px, py = round(w*.24*amount), round(h*.24*amount)
        focus = image.crop((px, py, w-px, h-py))
        return focus.resize(image.size, Image.Resampling.BICUBIC)
    elif opening == 2:
        offset = round(w*.38*amount)
        image.paste(image.crop((offset, 0, w, h)), (0, 0))
        ImageDraw.Draw(image).rectangle((w-offset, 0, w, h), INK)
    return image


def draw(plan, frame, width, text=True):
    """Return one new RGB image. `text=False` removes all typography for motion tests."""
    if not 0 <= frame < plan["frames"] or not 54 <= width <= 1080:
        raise ValueError("Invalid frame or camera width")
    scene = SCENES[plan["mechanic"]]
    opening = plan.get("opening", 0)
    if not opening or frame >= 60:
        return scene(plan, frame, width, text)

    # No type on a moving crop. Bring back all labels only after the camera settles.
    action = scene(plan, frame, width, False)
    if frame < 42 or not text:
        return opening_camera(action, frame, opening)
    return Image.blend(action, scene(plan, frame, width, True), ease((frame-42)/17))
