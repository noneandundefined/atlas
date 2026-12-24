"""Private functions, capability boundaries and E14 through the real worker."""
import json

from channel import state
from integration import callback, message, post, reply_for, sql, wait_for, worker
from office_tests import control, media
from planning import identifier, press, scheduled, send, tick

TOPIC = 77


def run(port):
    def say(n, value):
        return send(port, 1700+n, value, topic=TOPIC)

    def choose(n, label):
        return press(port, 1699+n, 1700+n, label, topic=TOPIC)

    def photo(n, value):
        index = 1700+n
        assert post(port, message(index, text=value, message_thread_id=TOPIC)) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={index}", "succeeded", 18)
        return media(index)

    def approve(n, item):
        key, payload = item
        token = next(b[0]["callback_data"] for b in payload["reply_markup"]["inline_keyboard"]
                     if b[0]["text"] == "Одобрить")
        assert post(port, callback(1700+n, token, key, topic=TOPIC)) == 200
        return reply_for(1700+n)[1]["text"]

    def clock(value):
        sql(f"UPDATE control_clock SET instant='{value}'")
        return value

    sql("CREATE TABLE control_clock(instant timestamptz); INSERT INTO control_clock VALUES ('2041-03-10 07:00+00'); "
        "CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
        "AS $$ SELECT instant FROM control_clock $$")
    start = len(state(admin=True, offline=False, conflict=False, changed=False, lost=False))
    with worker(), worker("--fast"):
        assert "сохранён" in say(0, "/timezone UTC")
        assert "Личный каталог" in say(1, "/catalog")
        assert "недоступны" in say(2, "/function unsafe remote hidden")
        assert "Проба функции" in say(3, "/function note echo private-position")
        assert "сохранена" in choose(4, "Сохранить функцию")
        assert "private-position" in choose(5, "Проверить")
        assert "/function note echo private-position" in choose(6, "Доработать")
        say(7, "/function note echo new-position")
        assert "сохранена" in choose(8, "Сохранить функцию")
        assert "new-position" in say(9, "/use note")
        assert "Пробный запуск" in say(10, "/try note")
        assert "отключена" in choose(11, "Отключить")
        assert "Нет доступной" in say(12, "/use note")
        assert "Нет доступной" in send(port, 1780, "/catalog note", topic=78)
        assert "Проба функции" not in say(85, "/function fees study комиссии | -1 | 1 | 1")
        assert "спецификация" in say(86, "/automate fees 12:00 study комиссии")
        say(13, "/function fees study комиссии")
        assert "https://tools.example.org/tools/fees" in choose(14, "Сохранить функцию")
        assert "fees" in say(15, "/catalog")
        assert "education.generate_lesson" in choose(16, "fees")
        assert "179,80 ₽" in choose(17, "Выполнить")
        say(18, "/editor example PRIVATE_BALANCE")
        source = identifier(say(19, "/editor source https://news.example.org/api"))
        say(20, f"/feed {source} api С атрибуцией")
        say(21, "/channel time 09:00")
        assert "approval" in say(22, "/channel approval")
        schedule = int(sql(f"SELECT id FROM schedules WHERE topic_id={TOPIC} AND purpose='edition' AND enabled"))
        assert tick(clock("2041-03-10 09:00+00")) >= 1
        draft = media(scheduled(schedule))
        assert "09:00 UTC" in draft[1]["caption"] and len(state()) == start
        assert "Нет разрешённой" in say(23, "/post link https://admin.local/session")
        linked = photo(24, "/post link fees")
        assert "https://tools.example.org/tools/fees" in linked[1]["caption"]
        payload = json.loads(sql(f"SELECT public_payload FROM post_versions WHERE id={linked[0]}"))
        assert set(payload) == {"text", "links", "attachments"} and len(payload["links"]) == 2
        assert len(payload["attachments"]) == 1 and payload["attachments"][0]["type"] == "image/png"
        token = linked[1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        other = callback(1781, token, linked[0], topic=TOPIC)
        other["callback_query"]["message"]["chat"] = {"id": -1001234567890, "type": "channel"}
        comment = message(1782, chat={"id": -12345, "type": "supergroup"}, text="/actions pause")
        for bad in (other, comment, message(1783, text="/actions pause", **{"from": {"id": 13}})):
            assert post(port, bad) == 200
        assert sql("SELECT count(*) FROM jobs WHERE update_id BETWEEN 1781 AND 1783") == "0"
        assert "доставка" in approve(25, linked)
        messages = state()
        assert len(messages) == start+1 and messages[-1]["caption"] == payload["text"]
        assert all(term not in str(messages[-1]) for term in
                   ("PRIVATE_BALANCE", "position", "reply_markup", "Одобрить", "/catalog", "approval"))
        assert "отключено" in say(26, f"/unschedule {schedule}")

        assert "Торговля — выключена" in say(27, "/actions board off")
        say(28, "/board github")
        task = "/task safe | Title | Stages | Test | high | 2041-01-03"
        before = control()["issues"]
        assert "остановлена" in say(29, task)
        assert control()["issues"] == before
        assert "calendar/event" in say(30, "/event safe1 | Check | 2041-03-10T12:00:00Z | 2041-03-10T13:00:00Z")
        say(31, "/actions calendar off")
        say(32, "/actions board on")
        assert "github.com" in say(33, task)
        assert "остановлена" in say(34, "/event safe2 | Check | 2041-03-10T12:00:00Z | 2041-03-10T13:00:00Z")
        assert "Торговля недоступна" in say(35, "/actions trade on")

        clock("2041-03-11 08:00+00")
        photo(36, "/post new")
        later = photo(37, "/post at 2041-03-11 11:00")
        assert "Одобрено" in approve(38, later)
        say(39, "/actions")
        assert "общая пауза" in choose(40, "Пауза внешних действий")
        assert "остановлена" in send(port, 1784, task, topic=78)
        assert "остановлена" in say(41, "/move safe doing")
        assert "Дневной" in photo(42, "/report day")[1]["caption"]
        assert "Регулярные" in say(43, "/running")
        urgent = identifier(say(44, "/remind 2099-03-11 11:00 Проверка"))
        say(45, f"/priority {urgent} risk")
        assert "очередь" in say(46, f"/run {urgent}")
        assert "Риск" in reply_for(scheduled(urgent))[1]["text"]
        tick(clock("2041-03-11 11:02+00"))
        assert sql(f"SELECT state FROM post_versions WHERE id={later[0]}") == "approved"
        assert "Заблокировано — 1" in say(47, "/actions resume")
        assert sql(f"SELECT state FROM post_versions WHERE id={later[0]}") == "blocked"
        assert len(state()) == start+1

        clock("2041-03-12 08:00+00")
        photo(48, "/post new")
        photo(49, "/post link fees")
        revoked = photo(50, "/post at 2041-03-12 10:30")
        assert "Одобрено" in approve(51, revoked)
        say(52, "/actions channel off")
        say(53, "/catalog fees")
        assert "отключена" in choose(54, "Отключить")
        assert "Заблокировано — 1" in say(55, "/actions channel on")
        clock("2041-03-13 08:00+00")
        photo(56, "/post new")
        valid = photo(57, "/post at 2041-03-13 11:00")
        assert "Одобрено" in approve(58, valid)
        say(59, "/actions pause")
        assert "Заблокировано — 0" in say(60, "/actions resume")
        assert tick(clock("2041-03-13 11:00+00")) >= 1
        wait_for(f"SELECT state FROM post_versions WHERE id={valid[0]}", "sent", 18)
        assert len(state()) == start+2
        assert "Торговля — выключена" in say(61, "/actions calendar on")
        say(62, f"/unschedule {urgent}")
        sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE AS $$ SELECT now() $$")
        print("controls: personal tools, E14, link revocation, owner isolation, paused and expired releases ok", flush=True)
