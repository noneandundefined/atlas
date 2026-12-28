"""Compile a reviewed lesson or a bounded, model-written storyboard into a private video."""
from copy import deepcopy
import re

from .catalog import OPENINGS, digest
from .catalog_facts import fields, normalize, require

VISUALS = frozenset("invest company dividend price risk compare time process idea result bond portfolio".split())
SOURCE = "https://www.investor.gov/introduction-investing/investing-basics/investment-products/"
STOCKS = SOURCE + "stocks"
BONDS = SOURCE + "bonds-or-fixed-income-products"

# Short and long cuts share the same explanation. Never trim away the risk to meet a deadline.
DEFINITION = ("invest", "Инвестиции", "Вкладываешь деньги сейчас, чтобы получить доход в будущем.")
SHARE = ("company", "Покупка акции", "Покупая акцию, ты получаешь долю в компании.")
DIVIDEND = ("dividend", "Дивиденды", "Компания может выплатить акционерам часть прибыли.")
SALE = ("price", "Рост цены", "Если продашь акцию дороже, заработаешь на разнице.")
INCOME = ("dividend", "Два пути к доходу", "Можно получить дивиденды или продать акцию дороже.")
RISK = ("risk", "А если цена упадёт?", "Можно потерять деньги. Дивиденды тоже не гарантированы.")
LOAN = ("bond", "Облигация", "Покупая облигацию, ты даёшь деньги в долг.")
COUPON = ("time", "Купон", "По многим облигациям заёмщик платит проценты.")
MATURITY = ("result", "Погашение", "В конце срока заёмщик должен вернуть номинал.")
DEFAULT = ("risk", "Риск дефолта", "Если заёмщик не заплатит, можно потерять деньги.")
LESSONS = {
    "investments": ("Что такое инвестиции и откуда берётся доход?", STOCKS, {
        2: (DEFINITION, ("risk", "Акции", "Доход дают рост цены и дивиденды. Возможен убыток.")),
        3: (DEFINITION, ("dividend", "Пример с акциями", "Акции могут вырасти в цене и принести дивиденды."), RISK),
        4: (DEFINITION, SHARE, INCOME, RISK),
        5: (DEFINITION, SHARE, DIVIDEND, SALE, RISK),
        6: (DEFINITION, SHARE, DIVIDEND, SALE, ("price", "Пока не продал", "Цена на бирже может измениться в любой момент."), RISK),
    }),
    "shares": ("Как зарабатывают на акциях?", STOCKS, {
        2: (SHARE, ("risk", "Доход и риск", "Возможны дивиденды, рост цены или убыток.")),
        3: (SHARE, INCOME, RISK),
        4: (SHARE, DIVIDEND, SALE, RISK),
        5: (SHARE, DIVIDEND, ("compare", "Без выплат", "Компания может оставить прибыль на развитие."), SALE, RISK),
        6: (SHARE, DIVIDEND, ("compare", "Без выплат", "Компания может оставить прибыль на развитие."), SALE,
            ("price", "Цена меняется", "На рынке цену определяют покупатели и продавцы."), RISK),
    }),
    "bonds": ("Как работают облигации?", BONDS, {
        2: (LOAN, ("risk", "Проценты и риск", "Можно получить проценты, но заёмщик может не заплатить.")),
        3: (LOAN, COUPON, DEFAULT),
        4: (LOAN, COUPON, MATURITY, DEFAULT),
        5: (LOAN, COUPON, MATURITY, ("compare", "До погашения", "На бирже цена облигации может снизиться."), DEFAULT),
        6: (LOAN, ("company", "Кому нужны деньги?", "Компания может занять деньги для нового проекта."),
            COUPON, MATURITY, ("compare", "До погашения", "На бирже цена облигации может снизиться."), DEFAULT),
    }),
}


def readable(line, limit):
    return (isinstance(line, str) and 1 <= len(line) <= limit and line == line.strip()
            and re.fullmatch(r"""[А-Яа-яЁёA-Za-z ,!?…«»"'().—–:;-]+""", line)
            and re.search("[А-Яа-яЁё]", line) and not re.search(r"\w{23}|www\.|[\w-]\.[a-z]", line, re.I)
            and not re.search(r"без риск|гарантирую|гарантированн[а-я]* (?:прибыл|доход)", line, re.I))


def storyboard(inputs, seconds):
    count = min(6, seconds // 4)
    if "subject" in inputs:
        fields(inputs, ("subject",))
        key = inputs["subject"]
        require(isinstance(key, str) and key in LESSONS, "Unknown lesson")
        title, reference, cuts = LESSONS[key]
        return title, [dict(visual=art, heading=label, line=line) for art, label, line in cuts[count]], reference
    fields(inputs, ("title", "scenes"))
    scenes = inputs["scenes"]
    require(readable(inputs["title"], 48) and isinstance(scenes, list) and len(scenes) == count, "Invalid storyboard")
    for item in scenes:
        fields(item, ("visual", "heading", "line"))
        require(isinstance(item["visual"], str) and item["visual"] in VISUALS and readable(item["heading"], 32)
                and readable(item["line"], min(78, seconds*14//count)), "Invalid narration or artwork")
    require(len({item["line"].casefold() for item in scenes}) == count, "Repeated narration")
    return inputs["title"], deepcopy(scenes), None


def choreography(scenes, hits, frames, seed, opening):
    actions, events = [], []
    for i, (scene, start, end) in enumerate(zip(scenes, hits, hits[1:] + [frames])):
        name = f"beat{i}"
        actions.append(dict(id=name, target="subject", trigger=start, complete=end-1, cause="scenes",
                            effect=f"line{i}", cancellable=True))
        events += [dict(id=name, op=scene["visual"], track="action", target="subject", start=start, end=end,
                        fact="scenes", index=i),
                   dict(id=f"line{i}", op="caption", track="text", start=start, end=end, fact="scenes", index=i),
                   dict(id=f"impact{i}", op="play", track="effects", frame=start, sample=start*1600, asset="beat")]
    graph = dict(v=1, actions=actions, camera="front", opening=OPENINGS[opening], light="studio", result="explanation",
                 objects=[dict(id="subject", parent="world", geometry="illustration", material="mixed",
                               motion="animate", anchor="center", visible=[0, frames])])
    timeline = dict(v=1, fps=30, frame_count=frames, seed=seed, events=events,
                    tracks=["action", "camera", "light", "text", "speech", "music", "effects"])
    return graph, timeline


def compile_explainer(raw):
    brief = normalize(deepcopy(raw))
    require(not brief.get("auto") and not brief["mascot"], "Unexpected scene override")
    title, scenes, reference = storyboard(brief["inputs"], brief["seconds"])
    facts = dict(v=1, kind="lesson" if reference else "model_draft", domain="explanation",
                 scope=brief["scope"], source=brief["source"], inputs=brief["inputs"], scenes=scenes,
                 assumptions=["educational"], derived={"count": len(scenes)})
    if reference:
        facts["reference"] = reference
    frames = brief["seconds"] * 30
    hits = [frames*i//len(scenes) for i in range(len(scenes))]
    opening = brief.get("opening", 0)
    graph, timeline = choreography(scenes, hits, frames, brief["seed"], opening)
    concepts = [dict(v=1, id=chr(65+i), mechanic="explainer", opening=i, task="explain", start=OPENINGS[i],
                     proof="explanation", hook=label, reason="Вариант начала", fingerprint=digest([scenes, i]),
                     metrics={}, score=100-i)
                for i, label in enumerate(("Сразу к теме", "От детали к целому", "Появление сбоку"))]
    return dict(v=1, mechanic="explainer", frames=frames, seed=brief["seed"], facts=facts, hits=hits,
                reveal=hits[-1], caption=title+"\n\n"+" ".join(s["line"] for s in scenes), title=title,
                opening=opening, mascot=False, audio=brief["audio"], track=brief["track"],
                topic="explanation", concepts=concepts, choice={"mode":facts["kind"]},
                fingerprint=concepts[opening]["fingerprint"], graph=graph, timeline=timeline)


def validate_explainer(plan):
    facts = plan["facts"]
    expected = compile_explainer(dict(mechanic="explainer", inputs=facts["inputs"], seconds=plan["frames"]//30,
                                      seed=plan["seed"], source=facts["source"], scope=facts["scope"],
                                      opening=plan["opening"], audio=plan["audio"], track=plan["track"]))
    require(plan == expected, "Altered explanation")
