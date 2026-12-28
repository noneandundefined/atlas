"""Owner-only MCP wizard against isolated, deterministic endpoints."""
import os
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from integration import ENV, GATEWAY, OWNER, callback, gateway, message, pick, post, reply_for, sql, wait_for, worker
from walt import executor
from smoke import request

BASE = "http://emulator:8090/mcp"
AUTH = "Указать Bearer-токен"
TOKEN = "Bearer mcp_fixture_123456"


def main():
    assert os.environ["PGDATABASE"] == "atlas_test" and os.environ["PGHOST"] == "db"
    ENV.update(TELEGRAM_TRANSPORT="local", JOB_MAX_ATTEMPTS="3", JOB_LEASE_SECONDS="3", ATLAS_MCP_CALLBACK="true")
    master = Path("/run/atlas-seal/master")
    if not master.exists():
        with master.open("xb") as handle:
            os.fchmod(handle.fileno(), 0o400)
            handle.write(os.urandom(32))

    def send(i, text):
        assert post(port, message(i, text=text)) == 200
        return reply_for(i)[1]

    def click(i, label):
        pick(port, i-1, i, label)
        return reply_for(i)[1]

    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert "🔌 Подключить Wallet" in str(send(82100, "/mcp"))
        assert "HTTPS" in click(82101, "Добавить MCP-сервер")["text"]
        for i, url in enumerate(("http://127.0.0.1/mcp", "https://example.test/mcp?token=hidden_value",
                                 "http://user:pass@emulator:8090/mcp"), 82102):
            assert "отклонён" in send(i, url)["text"]
        assert sql("SELECT count(*) FROM updates WHERE event::text LIKE '%hidden_value%'") == "0"
        assert sql("SELECT count(*) FROM mcp_endpoints") == "0"
        assert "repeat" in str(send(82105, BASE))
        assert "заблокирован" in click(82106, "hidden")["text"]
        assert "✓ emulator:8090/mcp" in str(click(82107, "К подключениям"))
        click(82108, "Добавить MCP-сервер")
        assert "отклонил" in send(82109, BASE+"/private")["text"]
        assert "Telegram" in click(82110, AUTH)["text"]
        assert post(port, message(82111, text=TOKEN, **{"from": {"id": OWNER+1}})) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=82111") == "0"
        assert "отклонил" in send(82112, "Bearer wrong_123456")["text"]
        click(82113, AUTH)
        assert "search" in str(send(82114, TOKEN))
        assert post(port, message(82114, text=TOKEN)) == 200
        assert sql("SELECT count(*) FROM mcp_endpoints WHERE sealed IS NOT NULL") == "1"
        assert sql("SELECT count(*) FROM mcp_pending") == "0"
        assert "заблокирован" in click(82115, "write")["text"]

    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        send(82116, "/mcp")
        assert "search" in str(click(82117, "✓ emulator:8090/mcp/private"))
        assert "JSON" in click(82118, "search")["text"]
        assert "не подходят" in send(82119, '{"q":42}')["text"]
        assert "Выполнить один раз" in str(send(82120, '{"q":"atlas"}'))
        token, menu = pick(port, 82120, 82121, "Выполнить один раз")
        assert "found atlas" in reply_for(82121)[1]["text"]
        assert post(port, callback(82122, token, menu)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=82122") == "0"
        send(82123, "/mcp")
        click(82124, "✓ emulator:8090/mcp/private")
        assert "отключено" in click(82125, "Отключить")["text"]
        click(82126, "К подключениям")
        assert "search" not in str(click(82127, "○ emulator:8090/mcp/private"))
        assert "search" in str(click(82128, "Включить"))
        previous = sql("SELECT md5(sealed) FROM mcp_endpoints WHERE sealed IS NOT NULL")
        click(82129, AUTH)
        assert "отклонил" in send(82130, "Bearer wrong_123456")["text"]
        assert previous == sql("SELECT md5(sealed) FROM mcp_endpoints WHERE sealed IS NOT NULL")
        send(82131, "/mcp")
        click(82132, "✓ emulator:8090/mcp/private")
        click(82133, "Удалить")
        assert "удалены" in click(82134, "Да, удалить")["text"]
        assert sql("SELECT count(*) FROM mcp_endpoints WHERE sealed IS NOT NULL") == "0"
        for table, field in (("updates", "event"), ("outbox", "payload"), ("buttons", "selection"),
                             ("prompts", "selection"), ("mcp_endpoints", "catalog")):
            assert sql(f"SELECT count(*) FROM {table} WHERE strpos({field}::text,'mcp_fixture_123456')>0") == "0"
        assert sql("SELECT count(*) FROM model_usage JOIN jobs ON job_id=id WHERE update_id BETWEEN 82100 AND 82134") == "0"
        print("MCP: scoped prompts, discovery, bearer, SSE, session, confirmed read, restart and removal ok", flush=True)

        if sql("SELECT count(*) FROM chat_profiles WHERE profile ? 'id'") == "0":
            send(82135, "/start")
            click(82136, "OpenAI")
            click(82137, "Выбрать ключ")
            click(82138, "Демонстрационный ключ")
            click(82139, "demo-openai")
            click(82140, "Проверить и подключить")
        with executor("readonly"):
            send(82141, "/mcp")
            intro = click(82142, "🔌 Подключить Wallet")["text"]
            assert "perps.readonly" in intro and "ДЕМО" in intro
            wait_for("SELECT connected_space IS NOT NULL FROM walt_executors", "t")
            send(82143, "/mcp")
            assert "120.25 USDT" in click(82144, "👛 Проверить счёт")["text"]
            send(82145, "/mcp")
            assert "отключено локально" in click(82146, "⏏️ Отключить Wallet")["text"]
        print("Walt: button to isolated executor, read-only account and disconnect ok", flush=True)

        send(82147, "/mcp")
        click(82148, "Добавить MCP-сервер")
        send(82149, BASE+"/oauth")
        link = click(82150, "Войти через OAuth")["text"].splitlines()[-1]
        assert link.startswith(BASE+"/authorize?")
        query = parse_qs(urlsplit(link).query)
        assert query["code_challenge_method"] == ["S256"]
        assert query["redirect_uri"] == ["http://127.0.0.1:8766/callback"]
        assert "Ожидаю" in click(82151, "Завершить вход")["text"]
        path = "/callback?state="+query["state"][0]+"&code="+query["code_challenge"][0]
        assert request(8766, path.replace("state=", "state=x"))[0] == 400
        assert request(8766, path+"&iss=wrong")[0] == 400
        assert request(8766, path)[0] == 200
        assert request(8766, path)[0] == 400
        assert "search" in str(click(82152, "Завершить вход"))
        assert sql("SELECT count(*) FROM mcp_logins") == "0"
        assert "search" in str(click(82153, "Обновить инструменты"))
        assert sql("SELECT count(*) FROM mcp_endpoints WHERE sealed IS NOT NULL") == "1"
        assert sql("SELECT count(*) FROM outbox WHERE payload::text LIKE '%fixture_oauth_grant123%'") == "0"
        print("OAuth: public registration, encrypted PKCE, loopback state, single use and sealed reload ok", flush=True)

    def remote_click(i, label):
        job, reply = reply_for(i-1)
        token = next(row[0]["callback_data"] for row in reply["reply_markup"]["inline_keyboard"] if row[0]["text"] == label)
        receipt = f"FROM external_operations WHERE job_id={job} AND operation='local.sendMessage'"
        wait_for("SELECT state "+receipt, "sent")
        actual = int(sql("SELECT external_id "+receipt))
        assert actual != job
        assert post(port, callback(i+100, token, actual, topic=6)) == 200
        assert post(port, callback(i+200, token, job)) == 200
        assert sql(f"SELECT count(*) FROM updates WHERE update_id IN ({i+100},{i+200})") == "0"
        assert post(port, callback(i, token, actual)) == 200
        return reply_for(i)[1]

    ENV.update(TELEGRAM_TRANSPORT="fixture")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        send(82154, "/mcp")
        remote_click(82155, "Добавить MCP-сервер")
        send(82156, BASE+"/private")
        remote_click(82157, AUTH)
        assert "отменён" in send(82158, "/cancel")["text"]
        send(82159, "/mcp")
        remote_click(82160, "Добавить MCP-сервер")
        send(82161, BASE+"/private")
        remote_click(82162, AUTH)
        result = send(82163, TOKEN)
        assert "search" in str(result) and "Удали сообщение" not in result["text"]
        remote_click(82164, "Войти через OAuth")
        assert "автоматическая регистрация" in reply_for(82164)[1]["text"]
        print("Telegram: remote receipts, wrong topic, cancel, token deletion and unsupported OAuth ok", flush=True)


if __name__ == "__main__":
    main()
