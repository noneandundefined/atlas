"""Edit real Telegram-style receipts on the isolated Bot API fixture."""
import itertools
import json
import os
from urllib.parse import parse_qsl, urlencode, urlsplit
from urllib.request import urlopen

import handoff
from handoff import TOPIC, click, result, send
from integration import BOT, ENV, GATEWAY, callback, gateway, message, post, sql, wait_for, worker
from wallet_signals import fixture_live
from walt import check_receipt, executor, receipt


def fail_once(item, failure):
    data = json.dumps({"message_id": item[1], "failure": failure}).encode()
    with urlopen("http://emulator:8090/menu/control", data=data, timeout=3) as response:
        assert json.load(response)["ok"]


def edited(previous, current, expected="sent"):
    assert previous[0] != current[0] and previous[1] == current[1]
    assert sql("SELECT string_agg(a.state,',' ORDER BY a.attempt) FROM telegram_menu_edits a "
               f"JOIN outbox o ON o.id=a.outbox_id WHERE o.job_id={current[0]} "
               f"AND a.source_job={previous[0]} AND a.message_id={current[1]}") == expected
    return current


def run(port):
    start = send(port, "/start")
    selected = edited(start, click(port, start, "OpenAI"))
    click(port, start, "DeepSeek", stale=True)
    click(port, selected, "Выбрать ключ", stale=True, topic=TOPIC + 1)
    click(port, selected, "Выбрать ключ", wrong=True)
    address = edited(selected, click(port, selected, "Изменить адрес"))
    previous = edited(address, click(port, address, "Назад"))
    assert previous[2]["text"] == selected[2]["text"]
    for label in ("Выбрать ключ", "Демонстрационный ключ", "demo-openai", "Проверить и подключить",
                  "🤖 Провайдеры", "Назад", "🔌 Интеграции", "Добавить MCP-сервер", "Отмена"):
        previous = edited(previous, click(port, previous, label))

    providers = send(port, "/providers")
    assert providers[1] != previous[1]
    name = edited(providers, click(port, providers, "Другой провайдер"))
    protocols = edited(name, send(port, "имя Другой шлюз"))
    fail_once(protocols, "busy")
    address = edited(protocols, click(port, protocols, "chat_completions"), "retry,sent")
    fail_once(address, "unchanged")
    protocols = edited(address, click(port, address, "Назад"), "unchanged")
    fail_once(protocols, "missing")
    replacement = click(port, protocols, "chat_completions")
    assert replacement[1] != protocols[1]
    assert sql("SELECT a.state FROM telegram_menu_edits a JOIN outbox o ON a.outbox_id=o.id "
               f"WHERE o.job_id={replacement[0]} AND o.delivery_attempts=1") == "fallback"
    click(port, protocols, "Отмена", stale=True)
    edited(replacement, click(port, replacement, "Назад"))

    menu = send(port, "/providers")
    fail_once(menu, "unknown")
    number = next(handoff.IDS)
    token = menu[2]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
    assert post(port, callback(number, token, menu[1], topic=TOPIC)) == 200
    wait_for("SELECT o.delivery_attempts FROM outbox o JOIN jobs j ON j.id=o.job_id "
             f"WHERE j.update_id={number} AND o.kind='local.sendMessage' AND o.delivery_after IS NULL", "1")
    # A subsequent send proves that an ambiguous edit did not send a fallback.
    fresh = send(port, "/start")
    assert fresh[1] == menu[1] + 1
    assert sql("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
               f"WHERE j.update_id={number} AND e.operation='local.sendMessage'") == "unknown"
    print("menu navigation: one Telegram ID, stale callbacks, provider and MCP, 429, 400, 503 ok")


def login_notice(port, login, attempts="sent"):
    url = urlsplit(login[2]["text"].splitlines()[-1])
    assert (url.scheme, url.netloc, url.path) == ("http", "emulator:8090", "/walt/consent")
    data = json.dumps(dict(parse_qsl(url.query))).encode()
    with urlopen("http://emulator:8090/walt/consent", data, timeout=4) as response:
        path = "/callback?" + urlencode(json.load(response))
    location = receipt(path)
    query = (" FROM telegram_menu_edits a JOIN outbox o ON o.id=a.outbox_id JOIN jobs j ON j.id=o.job_id "
             f"WHERE a.source_job={login[0]} AND a.message_id={login[1]} AND a.state='sent'")
    wait_for("SELECT count(*)" + query, "1")
    notice = edited(login, result(int(sql("SELECT j.update_id" + query))), attempts)
    check_receipt(location, notice[2]["text"])
    click(port, login, "⬅️ Назад", stale=True)
    return notice


def connected_menus(port):
    menu = send(port, "/mcp")
    channel = edited(menu, click(port, menu, "📣 Канал"))
    prompt = edited(channel, click(port, channel, "🔗 Подключить канал"))
    number = next(handoff.IDS)
    origin = dict(type="channel", message_id=9, date=1600000000, chat=dict(type="channel", id=-1009876543210))
    assert post(port, message(number, forward_origin=origin, message_thread_id=TOPIC, text="ignored")) == 200
    connected = edited(prompt, result(number))
    assert "Канал подключён" in connected[2]["text"]
    policy = edited(connected, click(port, connected, "📝 Настройки публикации"))
    channel = edited(policy, click(port, policy, "⬅️ Назад"))
    menu = edited(channel, click(port, channel, "⬅️ Назад"))

    before = fixture_live(reset_orders=True, wrong_scope=True)["executions"]
    login = edited(menu, click(port, menu, "🔌 Подключить Wallet"))
    fail_once(login, "unknown")
    failure = login_notice(port, login, "unknown,sent")
    assert "не подтвердил запрошенные права" in failure[2]["text"]
    fixture_live()
    login = edited(failure, click(port, failure, "🔌 Подключить Wallet"))
    notice = login_notice(port, login)
    assert "успешно подключён" in notice[2]["text"]
    menu = edited(notice, click(port, notice, "⬅️ Назад"))
    assert "подключён" in menu[2]["text"]
    orders = edited(menu, click(port, menu, "📋 Активные заявки"))
    assert "активных заявок" in orders[2]["text"].lower()
    edited(orders, click(port, orders, "⬅️ Назад"))
    assert "сохранены" in send(port, "/walt limits AVAX-USDC 20 1 4 100 2 0.01 60 50")[2]["text"]
    signal = send(port, "/walt signal AVAX")
    assert "caption" in signal[2]
    ticket = click(port, signal, "↘️ Шорт AVAX")
    assert "text" in ticket[2] and ticket[1] != signal[1]
    updated = edited(ticket, click(port, ticket, "+"))
    assert "$1.01" in updated[2]["text"]
    click(port, ticket, "Max", stale=True)
    again = click(port, updated, "⬅️ Назад")
    assert again[1] != updated[1] and "caption" in again[2]
    assert fixture_live()["executions"] == before
    print("menu navigation: channel, OAuth, signal photos and ticket edits ok, no orders")


def channel_receipts(port):
    assert "с подтверждением" in send(port, "/channel approval")[2]["text"]
    before = len(handoff.state())
    for index, failure in enumerate(("unknown", "missing", None), 1):
        source = send(port, "Подготовь короткий текстовый пост для канала без фото")
        preview = click(port, source, "В редакцию")
        assert "Текст без фото" in preview[2]["text"]
        if failure:
            fail_once(preview, failure)
        notice = click(port, preview, "Одобрить")
        assert "подтверждена" in notice[2]["text"] and "reply_markup" not in notice[2]
        if failure == "missing":
            assert notice[1] != preview[1] and notice[2]["message_thread_id"] == TOPIC
        else:
            edited(preview, notice, "unknown,sent" if failure else "sent")
        assert sql(f"SELECT count(*) FROM channel_deliveries WHERE job_id={notice[0]} AND state='sent' "
                   f"AND version_id={preview[0]} AND confirmed_by IS NULL") == "1"
        click(port, preview, "Одобрить", stale=True)
        assert len(handoff.state()) == before+index
    print("channel receipts: same private ID, lost edit, missing preview and one public send per approval ok")


if __name__ == "__main__":
    assert os.environ["PGDATABASE"] == "atlas_test" and os.environ["PGHOST"] == "db"
    handoff.IDS = itertools.count(9560000)
    ENV.update(TELEGRAM_BOT_ID=str(BOT + 23), TELEGRAM_TRANSPORT="fixture", ATLAS_TEST_ASSISTANT="1",
               EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as address, worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        run(address)
        connected_menus(address)
    ENV.update(ATLAS_CHANNEL_BINDING="true", EXTERNAL_WRITES="true", PUBLISH_MODE="approval")
    with gateway(GATEWAY, ENV) as address, worker(), worker("--fast"):
        channel_receipts(address)
