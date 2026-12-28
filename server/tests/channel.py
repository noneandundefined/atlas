"""Seven synthetic days, one private chat, no live Telegram access."""
import json
from urllib.request import urlopen

from integration import callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import identifier, scheduled, send, tick

TOPIC = 71


def state(**options):
    with urlopen("http://emulator:8090/channel/control", json.dumps(options).encode(), timeout=3) as r:
        return json.load(r)["messages"]


def clock(instant):
    sql(f"UPDATE editorial_time SET instant='{instant}'")
    return instant


def say(port, n, command):
    return send(port, 1200+n, command, topic=TOPIC)


def preview(port, n, command):
    number = 1200+n
    assert post(port, message(number, text=command, message_thread_id=TOPIC)) == 200
    wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 18)
    return media(number)


def press(port, source, n, label="Одобрить", stale=False):
    key, payload = source
    buttons = payload["reply_markup"]["inline_keyboard"]
    token = next(b[0]["callback_data"] for b in buttons if b[0]["text"] == label)
    assert post(port, callback(1200+n, token, key, topic=TOPIC)) == 200
    if stale:
        assert sql(f"SELECT count(*) FROM updates WHERE update_id={1200+n}") == "0"
        return
    return reply_for(1200+n)[1]["text"]


def add(port, n, path, kind):
    source = identifier(say(port, n, "/editor source https://news.example.org/"+path))
    assert "разрешён" in say(port, n+1, f"/feed {source} {kind} Только с атрибуцией")
    return source


def run(port):
    sql("CREATE TABLE editorial_time(instant timestamptz); INSERT INTO editorial_time VALUES ('2030-01-06 07:00+00'); "
        "CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
        "AS $$ SELECT instant FROM editorial_time $$")
    with worker(), worker("--fast"):
        assert "сохранён" in say(port, 0, "Мой часовой пояс Екатеринбург")
        settings = say(port, 1, "Что с каналом?")
        assert "draft" in settings and "Новости пока не проверяю" in settings and "/channel" not in settings
        assert "пропущен" in say(port, 2, "/post new")
        api = add(port, 3, "api", "api")
        rss = identifier(say(port, 5, "Добавь источник https://news.example.org/rss"))
        assert "разрешён" in say(port, 6, f"Источник {rss} RSS Только с атрибуцией")
        search = add(port, 7, "search", "search")
        say(port, 9, "/channel query учебные события")
        say(port, 10, "/editor example PRIVATE_SAMPLE")
        demo = preview(port, 11, "Проверь новости рынка")
        assert "Черновик" in demo[1]["caption"] and "Одобрить" not in str(demo)
        assert "отменён" in press(port, demo, 12, "Отменить")
        assert not state()
        assert "3 дн." in say(port, 60, "/channel window 3")
        assert sql("SELECT chat_action('Каждый день в 9 утра готовь черновик поста для канала')") == "/channel drafts 09:00"
        assert "draft" in say(port, 13, "Предлагай посты каждый день в 09:00")
        assert sql("SELECT local_time FROM schedules WHERE purpose='edition' AND enabled") == "09:00:00"
        assert "auto" in say(port, 14, "/channel auto")
        schedule = int(sql("SELECT schedule_id FROM channel_policies WHERE schedule_id IS NOT NULL"))
        for day in range(7, 14):
            assert tick(clock(f"2030-01-{day:02d} 03:59+00")) == 0
            instant = clock(f"2030-01-{day:02d} 04:00+00")
            assert tick(instant) == 1 and tick(instant) == 0
            result = reply_for(scheduled(schedule))[1]["text"]
            assert "доставка" in result and "https://t.me/c/" in result
            messages = state()
            assert len(messages) == day-6
            assert str(day+4)+" записей" in messages[-1]["caption"]
            assert messages[-1]["chat"]["id"] == -1001234567890
            assert "PRIVATE_SAMPLE" not in str(messages) and "reply_markup" not in str(messages)
        assert sql("SELECT count(DISTINCT local_day) FROM channel_deliveries WHERE origin='daily' AND state='sent'") == "7"
        assert sql("SELECT count(DISTINCT kind) FROM news_observations WHERE terms='Только с атрибуцией'") == "3"
        assert "уже использованы" in say(port, 15, "/post new")
        assert "https://t.me/c/" in say(port, 16, "/archive Аналитика")
        similar = add(port, 61, "similar", "api")
        assert "уже использованы" in say(port, 63, "/post new")
        say(port, 64, f"/editor remove {similar}")
        extra = add(port, 65, "extra", "api")
        say(port, 67, "/channel time 10:00")
        second = int(sql("SELECT schedule_id FROM channel_policies WHERE schedule_id IS NOT NULL"))
        assert tick(clock("2030-01-13 05:00+00")) == 1
        assert "уже зарегистрирован" in reply_for(scheduled(second))[1]["text"]
        say(port, 68, f"/editor remove {extra}")
        say(port, 69, "/channel time 09:00")
        schedule = int(sql("SELECT schedule_id FROM channel_policies WHERE schedule_id IS NOT NULL"))
        assert "пауза" in say(port, 17, "/channel pause")
        assert tick(clock("2030-01-14 04:00+00")) == 1
        assert "Пауза" in reply_for(scheduled(schedule))[1]["text"]
        say(port, 18, "/channel resume")
        state(offline=True)
        assert "Сбой" in say(port, 19, "/post new")
        state(offline=False, conflict=True)
        clash = preview(port, 20, "/post new")
        assert "расходятся" in clash[1]["caption"] and "Одобрить" not in str(clash)
        say(port, 21, "/post reject разные числа")
        assert "разные числа" in say(port, 22, "/archive разные числа")
        assert len(state(conflict=False)) == 7
        say(port, 23, "/channel approval")
        old = preview(port, 24, "/post new")
        wrong = preview(port, 25, "/post edit В выборке 700 записей.")
        assert "не подтверждены" in wrong[1]["caption"] and "Одобрить" not in str(wrong)
        press(port, old, 26, stale=True)
        revised = preview(port, 27, "/post edit В выборке 11 записей.")
        revised_image = preview(port, 28, "/post cover illustration")
        assert sql(f"SELECT count(DISTINCT image) FROM post_versions WHERE id IN ({revised[0]},{revised_image[0]})") == "2"
        scheduled_post = preview(port, 29, "/post at 2030-01-14 10:00")
        assert "Одобрено" in press(port, scheduled_post, 30)
        replacement = preview(port, 31, "/post at 2030-01-14 11:00")
        assert tick(clock("2030-01-14 05:00+00")) == 0
        assert "Одобрено" in press(port, replacement, 32)
        state(admin=False)
        assert tick(clock("2030-01-14 06:00+00")) == 1
        slot = int(sql(f"SELECT id FROM schedules WHERE active_version={replacement[0]} AND purpose='release'"))
        assert "прав администратора" in reply_for(scheduled(slot))[1]["text"]
        assert len(state(admin=True)) == 7
        retry = preview(port, 33, "/post at 2030-01-14 12:00")
        assert "Одобрено" in press(port, retry, 34)
        assert "отменён" in say(port, 35, "/post cancel")
        assert tick(clock("2030-01-14 07:00+00")) == 0
        clock("2030-01-15 04:00+00")
        new = preview(port, 36, "/post new")
        state(changed=True)
        assert "изменился" in press(port, new, 37)
        state(changed=False)
        clock("2030-01-16 04:00+00")
        new = preview(port, 38, "/post new")
        state(lost=True)
        assert "неизвестен" in press(port, new, 39)
        messages = state()
        assert len(messages) == 8
        archive = say(port, 40, "/archive")
        assert "Отправка не сверена" in archive and "unknown" not in archive
        assert f"/post verify {new[0]} ID_СООБЩЕНИЯ" in archive and f"/post absent {new[0]}" in archive
        assert "неизвестен" in say(port, 41, f"/post verify {new[0]} 99999")
        assert "уже использованы" in say(port, 42, "/post new")
    with worker(), worker("--fast"):
        assert "доставка" in say(port, 43, f"/post verify {new[0]} {messages[-1]['message_id']}")
        assert len(state()) == 8
        assert sql("SELECT count(*) FROM channel_deliveries WHERE state='sent' AND origin='manual'") == "1"
        assert sql("SELECT count(*) FROM post_decisions WHERE automatic") == "8"
        assert "отключено" in say(port, 44, f"/unschedule {schedule}")
        clock("2030-01-17 04:00+00")
        lost = preview(port, 45, "/post new")
        state(lost=True)
        assert "неизвестен" in press(port, lost, 46)
        say(port, 47, "/forget")
        from planning import press as confirm
        confirm(port, 1247, 1248, "Очистить память", topic=TOPIC)
        assert sql(f"SELECT count(*) FROM post_versions WHERE id={lost[0]}") == "0"
        assert "Нужна сверка" in say(port, 49, "/archive")
        assert "доставка" in say(port, 50, f"/post verify {lost[0]} {state()[-1]['message_id']}")
        clock("2030-01-18 00:00+00")
        count = len(state())
        add(port, 70, "rss", "rss")
        assert "draft" in say(port, 72, "Предлагай посты каждый день в 9")
        slot = int(sql("SELECT schedule_id FROM channel_policies WHERE schedule_id IS NOT NULL"))
        due = clock("2030-01-18 04:00+00")
        assert tick(due) == 1 and tick(due) == 0
        job, body = media(scheduled(slot))
        assert "Черновик" in body["caption"] and "Одобрить" not in str(body) and len(state()) == count
        assert sql(f"SELECT state FROM post_versions WHERE id={job}") == "draft"
        assert "пауза" in say(port, 73, "Не предлагай посты")
        assert "отключено" in say(port, 74, f"/unschedule {slot}")
        reminder = identifier(say(port, 75, "Напомни завтра в 9:15 Сверить ленту"))
        assert sql(f"SELECT (s.next_at AT TIME ZONE s.zone)::date=(u.received_at AT TIME ZONE s.zone)::date+1 "
                   f"AND (s.next_at AT TIME ZONE s.zone)::time='09:15' AND s.message='Сверить ленту' "
                   f"FROM schedules s,updates u WHERE s.id={reminder} AND u.update_id=1275") == "t"
        assert "отключено" in say(port, 76, f"/unschedule {reminder}")
        sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE AS $$ SELECT now() $$")
        print("channel: 7 days, sources, daily fence, manual, privacy, revisions, admin, timeout and receipt ok", flush=True)
