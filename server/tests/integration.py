import json
import os
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager

from smoke import gateway, request

OWNER = 420000000000001
BOT = 123456789
SECRET = "test_fixture_secret"
ENV = dict(os.environ, TELEGRAM_BOT_ID=str(BOT), OWNER_TELEGRAM_ID=str(OWNER),
           TELEGRAM_WEBHOOK_SECRET=SECRET, JOB_LEASE_SECONDS="2", JOB_MAX_ATTEMPTS="2")
CHAT = {"id": OWNER, "type": "private"}
AUTHOR = {"id": OWNER, "is_bot": False}
PATH = "/telegram/webhook"
BIN = os.environ.get("ATLAS_TEST_BIN", "build")
GATEWAY = os.path.join(BIN, "gateway")


def sql(query, database="atlas_test"):
    return subprocess.check_output(
        ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", database, "-c", query],
        text=True,
    ).strip()


def post(port, update, secret=SECRET):
    data = json.dumps(update).encode() if isinstance(update, dict) else update
    headers = {"Content-Type": "application/json; charset=utf-8",
               "X-Telegram-Bot-Api-Secret-Token": secret}
    return request(port, PATH, data, headers)[0]


def message(number, **fields):
    return {"update_id": number, "message": {"chat": CHAT, "from": AUTHOR,
            "message_id": number, "message_thread_id": 5, "text": "/start", **fields}}


def callback(number, token, message_id, topic=5):
    return {"update_id": number, "callback_query": {
        "from": AUTHOR, "id": str(number), "data": token,
        "message": {"chat": CHAT, "message_id": message_id, "message_thread_id": topic}}}


def wait_for(query, expected, timeout=7):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if sql(query) == expected:
            return
        time.sleep(0.06)
    raise AssertionError(f"timeout waiting for {expected}: {query}")


@contextmanager
def worker(*args):
    with subprocess.Popen([os.path.join(BIN, "worker"), *args], env=ENV) as process:
        try:
            yield
        finally:
            process.terminate()
            assert process.wait(timeout=6) == 0


def filter_checks(port):
    assert request(port, "/health/ready")[0] == 200
    sql("UPDATE atlas_migrations SET version=0 WHERE version=(SELECT max(version) FROM atlas_migrations)")
    try:
        assert request(port, "/health/ready")[0] == 503
    finally:
        sql("UPDATE atlas_migrations SET version=(SELECT max(version)+1 FROM atlas_migrations) WHERE version=0")
    assert request(port, "/health/ready")[0] == 200
    assert post(port, message(1), "wrong_secret") == 403
    assert post(port, b"{") == 400
    assert post(port, b'{"update_id":2,"update_id":3}') == 400
    assert post(port, b'{"update_id":2} trailing') == 400
    assert post(port, b" " * 262145) == 413
    assert request(port, PATH, b"{}", {"X-Telegram-Bot-Api-Secret-Token": SECRET})[0] == 415
    for incoming in (
        message(1, **{"from": {"id": OWNER + 1}}),
        message(7, document={"file_id": "untrusted"}, **{"from": {"id": OWNER + 1}}),
        message(2, chat={"type": "group", "id": OWNER}),
        message(3, chat={"type": "private", "id": OWNER + 1}),
        {"update_id": 4, "channel_post": message(4)["message"]},
        {"update_id": 5, "callback_query": {"from": AUTHOR, "inline_message_id": "id"}},
        {"update_id": 9, "callback_query": {**callback(9, "unknown", 1)["callback_query"],
                                            "from": {"id": OWNER + 1, "is_bot": False}}},
        callback(6, "unknown", 1),
    ):
        assert post(port, incoming) == 200
    assert sql("SELECT count(*) FROM updates") == "0"
    assert sql("SELECT (SELECT count(*) FROM jobs)+(SELECT count(*) FROM outbox)+"
               "(SELECT count(*) FROM model_usage)") == "0"


def outage(port):
    sql("ALTER DATABASE atlas_test ALLOW_CONNECTIONS false", "postgres")
    try:
        assert request(port, "/health/live")[0] == 200
        assert request(port, "/health/ready")[0] == 503
        assert post(port, message(7)) == 503
        assert post(port, message(8, **{"from": {"id": 2}})) == 200
    finally:
        sql("ALTER DATABASE atlas_test ALLOW_CONNECTIONS true", "postgres")
    assert request(port, "/health/ready")[0] == 200
    with ThreadPoolExecutor(max_workers=10) as pool:
        assert list(pool.map(lambda _: post(port, message(7)), range(10))) == [200] * 10
    assert sql("SELECT count(*) FROM jobs") == "1"
    assert sql("SELECT count(*) FROM updates") == "1"


def provider_menu(port):
    with worker():
        wait_for("SELECT state FROM jobs WHERE update_id=7", "succeeded")

    reply = json.loads(sql("SELECT payload FROM outbox WHERE kind='local.sendMessage'"))
    assert reply["chat_id"] == OWNER and reply["message_thread_id"] == 5
    buttons = reply["reply_markup"]["inline_keyboard"]
    assert [row[0]["text"] for row in buttons] == ["OpenAI", "DeepSeek", "Gemini", "Tooken Club", "Другой провайдер", "Отмена"]
    print("local /start:", reply["text"], [row[0]["text"] for row in buttons], flush=True)

    original = int(sql("SELECT id FROM jobs WHERE update_id=7"))
    token = buttons[0][0]["callback_data"]
    assert post(port, callback(8, token, original, 6)) == 200
    assert post(port, callback(9, token, original + 1)) == 200
    denied = callback(10, token, original)
    denied["callback_query"]["from"] = {"id": OWNER + 1}
    assert post(port, denied) == 200
    assert sql("SELECT count(*) FROM updates") == "1"
    assert post(port, callback(11, token, original)) == 200
    assert post(port, callback(12, token, original)) == 200
    assert post(port, callback(13, buttons[1][0]["callback_data"], original)) == 200
    sql("UPDATE buttons SET expires_at=now() WHERE selection->>'name'='DeepSeek'")

    with worker("--fast"):
        wait_for("SELECT count(*) FROM jobs WHERE state='cancelled'", "2")
    assert sql("SELECT count(*) FROM outbox WHERE kind='local.answerCallbackQuery'") == "1"
    assert sql("SELECT count(*) FROM outbox WHERE kind='local.sendMessage'") == "2"


def reply_for(number):
    wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded")
    row = sql("SELECT jsonb_build_array(j.id,o.payload) FROM jobs j "
              "JOIN outbox o ON j.id=o.job_id WHERE o.kind='local.sendMessage' "
              f"AND j.update_id={number}")
    return json.loads(row)


def pick(port, previous, number, label):
    message_id, reply = reply_for(previous)
    buttons = reply["reply_markup"]["inline_keyboard"]
    token = next(row[0]["callback_data"] for row in buttons if row[0]["text"] == label)
    assert post(port, callback(number, token, message_id)) == 200
    return token, message_id


def check_home(reply):
    labels = [button["text"] for row in reply["reply_markup"]["inline_keyboard"] for button in row]
    assert labels == ["🤖 Провайдеры", "🔌 Интеграции"]
    assert "Напиши своими словами" in reply["text"] and "/" not in reply["text"]


def wizard(port):
    from unittest.mock import patch

    with patch.dict(ENV, ATLAS_TEST_ASSISTANT="1"), worker(), worker("--fast"):
        pick(port, 11, 40, "Выбрать ключ")
        pick(port, 40, 41, "Демонстрационный ключ")
        pick(port, 41, 42, "demo-openai")
        token, msg = pick(port, 42, 43, "Проверить и подключить")
        activated = reply_for(43)[1]
        assert "локальный эмулятор" in activated["text"]
        check_home(activated)
        assert sql("SELECT count(*) FROM buttons b JOIN jobs j ON j.id=b.job_id "
                   "WHERE j.update_id=43 AND action='shortcut'") == "0"
        assert post(port, callback(44, token, msg)) == 200
        assert sql("SELECT revision FROM chat_profiles") == "1"
        assert sql("SELECT count(*) FROM updates WHERE update_id=44") == "0"

    with worker(), worker("--fast"):
        assert post(port, message(45)) == 200
        home = reply_for(45)[1]
        check_home(home)
        assert "Atlas" in home["text"] and "Дай отчёт за неделю" in home["text"]
        assert post(port, message(52, text="/help")) == 200
        help_reply = reply_for(52)[1]
        check_home(help_reply)
        assert "Сделай курс о комиссиях" in help_reply["text"]
        assert "Придумай пост для канала" in help_reply["text"]
        pick(port, 52, 53, "🤖 Провайдеры")
        assert "Выбери провайдера ИИ" in reply_for(53)[1]["text"]
        assert post(port, message(46, text="/providers")) == 200
        info = reply_for(46)[1]["text"]
        assert "demo-openai" in info and "поток — да" in info
        assert "вызов инструментов — нет" in info and "зрение — да" in info
        assert "изображения — да" in info and "аудио — да" in info and "Схема JSON — не проверено" in info
        assert "выбери подключение" in info
        assert sql("SELECT profile->'capabilities'->>'tools' FROM profile_versions") == "false"
        pick(port, 46, 47, "Gemini")
        pick(port, 47, 48, "Отмена")
        assert "отменена" in reply_for(48)[1]["text"]
        assert sql("SELECT profile->>'model' FROM chat_profiles") == "demo-openai"

        assert post(port, message(49, text="sk-test-never-save-this")) == 200
        assert "отзови" in reply_for(49)[1]["text"]
        assert sql("SELECT count(*) FROM updates WHERE event::text LIKE '%never-save-this%'") == "0"
        assert sql("SELECT count(*) FROM outbox WHERE payload::text LIKE '%never-save-this%'") == "0"

        for number, text, expect in [(50, "Привет", "Привет!"), (51, "Дай сигнал по биткоину", "Подходящих условий нет")]:
            assert post(port, message(number, text=text)) == 200
            assert post(port, message(number, text=text)) == 200
            reply = reply_for(number)[1]["text"]
            assert expect in reply
            print("local:", text, "→", reply, flush=True)
        wait_for("SELECT count(*) FROM external_operations e JOIN jobs j ON j.id=e.job_id "
                 "WHERE j.update_id=50 AND e.state='simulated' AND e.external_id=j.id::text", "1")
        assert sql("SELECT count(*) FROM jobs WHERE update_id=50") == "1"
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id "
                   "WHERE j.update_id=50 AND o.kind='local.sendMessage'") == "1"
        drafts = sql("SELECT count(*),count(DISTINCT payload->>'draft_id') FROM outbox o "
                     "JOIN jobs j ON j.id=o.job_id WHERE j.update_id=50 "
                     "AND o.kind='local.sendRichMessageDraft' AND payload->>'can_stop'='true'")
        count, ids = map(int, drafts.split("|"))
        assert count >= 2 and ids == 1
        print(f"duplicate delivery: 1 job, {count} drafts, 1 saved answer", flush=True)


def custom_provider(port):
    with worker(), worker("--fast"):
        assert post(port, message(110, text="/providers")) == 200
        pick(port, 110, 111, "Другой провайдер")
        assert "название" in reply_for(111)[1]["text"]
        assert post(port, message(112, text="имя Новый шлюз")) == 200
        pick(port, 112, 113, "chat_completions")
        assert "HTTPS" in reply_for(113)[1]["text"]

    # Both processes have gone away. The next input still belongs to this topic and step.
    with worker(), worker("--fast"):
        base = "https://gateway.example.org/team/v1"
        assert post(port, message(114, text="адрес " + base)) == 200
        pick(port, 114, 115, "Выбрать ключ")
        assert "Ключей нет" in reply_for(115)[1]["text"]
        subprocess.run(["python3", "scripts/key.py", base, "Локальный", "--demo",
                        "--directory", "/tmp/atlas-vault"], check=True)
        pick(port, 115, 116, "Проверить снова")
        pick(port, 116, 117, "Локальный")
        assert "недоступен" in reply_for(117)[1]["text"]
        pick(port, 117, 118, "Ввести ID вручную")
        assert "модель ID" in reply_for(118)[1]["text"]
        assert post(port, message(119, text="модель bad-key")) == 200
        pick(port, 119, 120, "Проверить и подключить")
        assert "Неверный" in reply_for(120)[1]["text"]
        assert sql("SELECT profile->>'model' FROM chat_profiles") == "demo-openai"
        pick(port, 120, 121, "Исправить")
        pick(port, 121, 122, "Локальный")
        pick(port, 122, 123, "Ввести ID вручную")
        reply_for(123)
        assert post(port, message(124, text="модель my/chat-v1")) == 200
        pick(port, 124, 125, "Проверить и подключить")
        assert "Подключён" in reply_for(125)[1]["text"]
        assert sql("SELECT profile->>'model' FROM chat_profiles") == "my/chat-v1"
        assert sql("SELECT profile->>'base_url' FROM chat_profiles") == base
        assert post(port, message(126, text="/providers")) == 200
        pick(port, 126, 127, "OpenAI")
        pick(port, 127, 128, "Выбрать ключ")
        pick(port, 128, 129, "Демонстрационный ключ")
        pick(port, 129, 130, "Поиск")
        reply_for(130)
        assert post(port, message(131, text="найти fast")) == 200
        result = reply_for(131)[1]
        assert "demo-fast" in str(result) and "demo-openai" not in str(result)
        pick(port, 131, 132, "Назад")
        pick(port, 132, 133, "Назад")
        pick(port, 133, 134, "Изменить адрес")
        reply_for(134)
        assert post(port, message(135, text="адрес https://changed.example.org")) == 200
        pick(port, 135, 136, "Выбрать ключ")
        assert "Ключей нет" in reply_for(136)[1]["text"]
        assert sql("SELECT count(*) FROM buttons WHERE job_id=(SELECT id FROM jobs "
                   "WHERE update_id=136) AND selection ? 'secret_ref'") == "0"
        assert sql("SELECT count(*) FROM outbox WHERE payload::text LIKE '%atlas-local-fixture%'") == "0"
        print("custom provider: restart, key refresh, manual ID, failed probe, search, address change ok",
              flush=True)


def slow_stream(port):
    with worker(), worker("--fast"):
        assert post(port, message(100, text="Медленно")) == 200
        wait_for("SELECT count(*) FROM jobs WHERE update_id=100 AND draft_id IS NOT NULL", "1")
        draft = int(sql("SELECT draft_id FROM jobs WHERE update_id=100"))
        assert post(port, message(101, text="Привет", message_thread_id=77)) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=101", "queued")
        assert post(port, {"update_id": 102, "stopped_message_generation":
                           {"chat": CHAT, "message_thread_id": 5, "draft_id": draft}}) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=100", "cancelled")
        wait_for("SELECT state FROM jobs WHERE update_id=102", "succeeded")
        assert "Привет" in reply_for(101)[1]["text"]
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE "
                   "j.update_id=100 AND o.kind='local.sendMessage'") == "0"
        assert int(sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id "
                       "WHERE j.update_id=101 AND o.kind='local.sendMessageDraft'")) > 0
    assert post(port, message(103, text="Привет")) == 200
    print("cancelled slow stream while generation queue was busy; no late answer", flush=True)


def modules(port):
    with worker(), worker("--fast"):
        assert post(port, message(150, text="/modules")) == 200
        _, menu = reply_for(150)
        assert "/echo" in str(menu) and "/lesson" in str(menu)
        pick(port, 150, 151, "/echo")
        assert reply_for(151)[1]["text"] == "Проверка"
        for number, name in [(152, "lesson"), (153, "remote")]:
            assert post(port, message(number, text=f"/{name} пример")) == 200
            assert reply_for(number)[1]["text"] == "пример"
        assert post(port, message(154, text="/modules")) == 200
        msg, menu = reply_for(154)
        token = next(row[0]["callback_data"] for row in menu["reply_markup"]["inline_keyboard"]
                     if row[0]["text"] == "/lesson")
        assert post(port, message(155, text="/disable lesson")) == 200
        assert "отключён" in reply_for(155)[1]["text"]
        assert post(port, callback(156, token, msg)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=156") == "0"
        assert post(port, message(157, text="/modules")) == 200
        assert "/lesson" not in str(reply_for(157))
        assert post(port, message(158, text="/preview lesson пример")) == 200
        assert "Пробный запуск" in reply_for(158)[1]["text"]
        pick(port, 158, 159, "Включить версию")
        assert "включена" in reply_for(159)[1]["text"]
    with worker():
        assert post(port, message(160, text="/lesson готово")) == 200
        assert reply_for(160)[1]["text"] == "готово"
        assert sql("SELECT count(*) FROM tool_calls WHERE status=0 AND version='1.0.0'") == "5"
        print("modules: command, native button, YAML, MCP, disable, preview, approval, restart ok", flush=True)


def memory(port):
    def send(number, text, topic=5):
        assert post(port, message(number, text=text, message_thread_id=topic)) == 200
        return reply_for(number)[1]["text"]

    with worker(), worker("--fast"):
        assert "Блог" in send(300, "/project Блог")
        for number, command in [(301, "/prefer short-fixture"), (302, "/goal goal-fixture"),
                                (303, "/policy policy-fixture")]:
            assert "обновлена" in send(number, command)
        assert "Деморежим" in send(304, "memory-fixture")
        assert "найден" in send(305, "Проверка памяти")
        notes = send(306, "/memory")
        assert all(value in notes for value in ("short-fixture", "goal-fixture", "policy-fixture", "memory-fixture"))
        assert "Блог" in send(307, "/project Блог", 42)
        assert "отсутствует" in send(308, "Проверка памяти", 42)
        assert "Прочее" in send(309, "/project Прочее")
        assert "fixture" not in send(310, "/memory")
        assert "отсутствует" in send(311, "Проверка памяти")
        assert "Блог" in send(312, "/project Блог")

    with worker(), worker("--fast"):
        assert "найден" in send(313, "Проверка памяти")
        for number in range(314, 319):
            send(number, "Привет")
        assert "memory-fixture" in send(319, "/memory").split("Последние сообщения")[0]
        send(320, "/forget")
        pick(port, 320, 321, "Сохранить")
        assert "сохранена" in reply_for(321)[1]["text"]
        assert "найден" in send(322, "Проверка памяти")
        send(323, "/forget")
        token, menu = pick(port, 323, 324, "Очистить память")
        assert "очищена" in reply_for(324)[1]["text"]
        assert post(port, callback(325, token, menu)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=325") == "0"
        assert sql("SELECT count(*) FROM memory_turns WHERE space_id="
                   "(SELECT memory_id FROM updates WHERE update_id=304)") == "0"
        assert sql("SELECT count(*) FROM updates WHERE update_id BETWEEN 301 AND 306 AND event ? 'text'") == "0"
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE j.update_id "
                   "BETWEEN 301 AND 306 AND o.payload::text LIKE '%memory-fixture%'") == "0"
        assert "fixture" not in send(326, "/memory")
        assert "отсутствует" in send(327, "Проверка памяти")
        assert "Прочее" in send(328, "/project Прочее")
        assert "Проверка памяти" in send(329, "/memory")
        assert "личное" in send(330, "/project личное")
        assert "обновлена" in send(331, "/prefer provider-fixture")
        print("memory: scoped context, project switch, restart, digest, clear and stale button ok", flush=True)


def tool_selection(port):
    with worker(), worker("--fast"):
        previous = int(sql("SELECT count(*) FROM tool_calls"))
        assert post(port, message(350, text="/ask missing")) == 200
        assert "Какой текст" in reply_for(350)[1]["text"]
        assert post(port, message(351, text="текст пример")) == 200
        assert "echo.repeat" in reply_for(351)[1]["text"]
        assert int(sql("SELECT count(*) FROM tool_calls")) == previous
        token, menu = pick(port, 351, 352, "Выполнить")
        assert reply_for(352)[1]["text"] == "пример"
        assert post(port, callback(353, token, menu)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=353") == "0"
        assert post(port, message(354, text="/ask unavailable")) == 200
        assert "не прошло проверку" in reply_for(354)[1]["text"]
        assert post(port, message(355, text="/ask проверка")) == 200
        pick(port, 355, 356, "Отмена")
        assert "отменено" in reply_for(356)[1]["text"]
        assert int(sql("SELECT count(*) FROM tool_calls")) == previous+1
        assert sql("SELECT input_tokens,output_tokens,cost_microusd,estimated FROM model_usage m "
                   "JOIN jobs j ON m.job_id=j.id WHERE update_id=350") == "25|11|0|f"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id "
                   "WHERE update_id=103 AND estimated AND input_tokens>0 AND output_tokens>0") == "1"
        print("selection: allowed schema, clarification, explicit approval, replay, rejection, cancel ok", flush=True)

        for number, prompt in enumerate(("Сделай два шага", "Выполни последовательно", "Повторяй шаг", "Привет"), 370):
            assert post(port, message(number, text=prompt)) == 200
            answer = reply_for(number)[1]["text"]
            expected = {372: "Остановил цепочку", 373: "Привет"}.get(number, "оба результата")
            assert expected in answer, answer
            assert sql("SELECT count(*) FROM dialog_steps s JOIN jobs j ON s.job_id=j.id "
                       f"WHERE j.update_id={number}") == ("2", "2", "1", "0")[number-370]
        print("dialog: two tool results, bounded repetitions and plain answer ok", flush=True)
        assert post(port, message(374, text="Уточни второй шаг")) == 200
        assert "следующим сообщением" in reply_for(374)[1]["text"]
        assert sql("SELECT phase FROM dialog_runs r JOIN jobs j ON j.id=r.job_id WHERE j.update_id=374") == "waiting"

    with worker(), worker("--fast"):
        event = message(375, text="часть 1")
        assert post(port, event) == post(port, event) == 200
        assert "оба результата" in reply_for(375)[1]["text"]
        assert sql("SELECT string_agg(ordinal::text,',' ORDER BY ordinal) FROM dialog_steps s "
                   "JOIN dialog_runs r USING(job_id) JOIN jobs j ON j.id=r.root_id WHERE j.update_id=374") == "1,2"
        assert post(port, message(376, text="Уточни второй шаг")) == 200
        assert "следующим сообщением" in reply_for(376)[1]["text"]
        pick(port, 376, 377, "Отмена")
        assert "отменено" in reply_for(377)[1]["text"]
        assert post(port, message(378, text="ответ часть 1")) == 200
        assert "оба результата" not in reply_for(378)[1]["text"]
        print("dialog: resumed second step after restart, replay and cancel ok", flush=True)
        assert sql("SELECT phase FROM dialog_runs r JOIN jobs j ON j.id=r.job_id WHERE j.update_id=376") == "cancelled"
        for number, prompt in enumerate(("Что в плане и сколько файлов?", "Сверь задачи и материалы"), 379):
            assert post(port, message(number, text=prompt)) == 200
            assert "Проверил план и материалы" in reply_for(number)[1]["text"]
            assert sql("SELECT count(*) FROM dialog_steps s JOIN jobs j ON j.id=s.job_id "
                       f"WHERE j.update_id={number}") == "2"
        print("dialog: typed project tools returned scoped counts only", flush=True)


def typed_selection(port):
    import shutil
    import tempfile
    from pathlib import Path
    from unittest.mock import patch

    with tempfile.TemporaryDirectory() as root:
        modules = Path(root) / "modules"
        shutil.copytree(ENV["ATLAS_MODULE_ROOT"], modules)
        lesson = modules / "lesson"
        manifest = json.loads((lesson / "manifest.json").read_text())
        manifest["tools"][0]["input_schema"] = "typed.json"
        manifest["schedules"][0]["input"].update(count=1, enabled=True)
        schema = json.loads((lesson / "text.json").read_text())
        schema["properties"].update(count={"type": "integer"}, enabled={"type": "boolean"})
        schema["required"].extend(["count", "enabled"])
        (lesson / "typed.json").write_text(json.dumps(schema))
        (lesson / "manifest.json").write_text(json.dumps(manifest))
        with patch.dict(ENV, ATLAS_MODULE_ROOT=str(modules)), worker(), worker("--fast"):
            def send(number, text):
                assert post(port, message(number, text=text)) == 200
                return reply_for(number)[1]["text"]

            assert "схеме" in send(360, "/ask invalid-type")
            assert "count (integer)" in send(361, "/ask typed")
            assert "enabled (boolean)" in send(362, "текст 2")
            proposal = send(363, "текст true")
            assert '"count":2' in proposal and '"enabled":true' in proposal
            pick(port, 363, 364, "Выполнить")
            assert reply_for(364)[1]["text"] == "typed"
            assert sql("SELECT count(*) FROM tool_calls t JOIN jobs j ON t.job_id=j.id "
                       "WHERE update_id BETWEEN 360 AND 364") == "1"
            print("selection: multi-field clarification, integer and boolean validation ok", flush=True)


def profiles(port):
    def model(task):
        return sql(f"SELECT provider_for_task({BOT},{OWNER},'{task}')->>'model'")

    def open_profile(start, label):
        assert post(port, message(start, text="/providers")) == 200
        pick(port, start, start + 1, "Мои подключения")
        pick(port, start + 1, start + 2, label)

    primary = "1. OpenAI · demo-openai"
    secondary = "2. Новый шлюз · my/chat-v1"
    with worker(), worker("--fast"):
        open_profile(200, primary)
        pick(port, 202, 203, "Назначить по умолчанию")
        pick(port, 203, 204, "Обложки")
        assert "назначена" in reply_for(204)[1]["text"]
        assert model("images") == "demo-openai" and model("chat") == "my/chat-v1"
        assert model("posts") == ""
        open_profile(205, primary)
        pick(port, 207, 208, "Назначить по умолчанию")
        pick(port, 208, 209, "Чат")
        reply_for(209)
        assert model("chat") == model("images") == "demo-openai"
        assert post(port, message(332, text="/memory")) == 200
        assert "provider-fixture" not in reply_for(332)[1]["text"]
        open_profile(210, secondary)
        pick(port, 212, 213, "Назначить по умолчанию")
        pick(port, 213, 214, "Чат")
        reply_for(214)
        assert model("chat") == "my/chat-v1" and model("images") == "demo-openai"
        assert post(port, message(333, text="/memory")) == 200
        assert "provider-fixture" in reply_for(333)[1]["text"]
        open_profile(215, primary)
        pick(port, 217, 218, "Переименовать")
        reply_for(218)
        assert post(port, message(219, text="имя Редакция")) == 200
        assert "обновлено" in reply_for(219)[1]["text"]
        primary = "1. Редакция · demo-openai"
        open_profile(220, primary)
        pick(port, 222, 223, "Проверить")
        pick(port, 223, 224, "Проверить и подключить")
        assert "обновлён" in reply_for(224)[1]["text"]
        assert model("chat") == "my/chat-v1"
        open_profile(225, primary)
        pick(port, 227, 228, "Другой ключ")
        pick(port, 228, 229, "Демонстрационный ключ")
        pick(port, 229, 230, "Ввести ID вручную")
        reply_for(230)
        assert post(port, message(231, text="модель demo-image")) == 200
        pick(port, 231, 232, "Проверить и подключить")
        reply_for(232)
        assert model("images") == "demo-image" and model("chat") == "my/chat-v1"
        primary = "1. Редакция · demo-image"
        open_profile(233, primary)
        pick(port, 235, 236, "Отключить")
        assert "отключено" in reply_for(236)[1]["text"]
        assert model("images") == "" and model("chat") == "my/chat-v1"
        open_profile(237, primary)
        pick(port, 239, 240, "Удалить")
        assert "Зависимые задания []" in reply_for(240)[1]["text"]
        pick(port, 240, 241, "Удалить и снять назначения")
        assert "удалено" in reply_for(241)[1]["text"]
        assert sql("SELECT count(*) FROM provider_profiles") == "1"
        print("profiles: separate defaults, rename, probe, change key and model, disable, delete ok", flush=True)


def attachments(port):
    from attachments import fixtures, upload
    files = fixtures()
    for name, data in files.items():
        upload(name, data)

    def send(number, name, kind="document", caption="", **fields):
        item = {"file_id": name, "file_size": len(files[name])}
        data = message(number, caption=caption, message_thread_id=45, **fields)
        del data["message"]["text"]
        data["message"][kind] = [item] if kind == "photo" else item
        assert post(port, data) == 200
        return data

    def text(number, command):
        assert post(port, message(number, text=command, message_thread_id=45)) == 200

    def result(number):
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 27)
        return reply_for(number)[1]["text"]

    def delivery(number, kind):
        wait_for("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
                 f"WHERE update_id={number} AND e.operation='local.send{kind}'", "simulated", 25)

    with worker(), worker("--fast"):
        wrong_size = message(625, document={"file_id": "report", "file_size": 1}, message_thread_id=45)
        del wrong_size["message"]["text"]
        assert post(port, wrong_size) == 200
        assert "размер" in result(625)
        send(600, "report", caption="Проверь отчёт")
        answer = result(600)
        assert "Проверь отчёт" in answer and "стр. 2 — Report 2" in answer
        text(601, "/save")
        assert "90 дней" in result(601)
        send(602, "excel")
        assert "Отчёт!C5 — 123456789012345678.0900" in result(602)
        assert "не вычислялась" in result(602)
        text(603, "/xlsx")
        delivery(603, "Document")
        assert sql("SELECT facts->0->>'text' FROM materials m JOIN jobs j ON m.job_id=j.id "
                   "WHERE update_id=603") == "123456789012345678.0900"
        print("materials: PDF page citations, saved TTL, XLSX exact values and export ok", flush=True)

        question = "На сколько процентов выросли расходы?"
        send(626, "rise", caption=question)
        answer = result(626)
        assert "выросли на 25%, с 1 000 до 1 250. Разница — 250" in answer
        assert "строки 2 и 3" in answer and "₽" not in answer and question not in answer
        text(627, "А теперь сравни с ноябрём")
        assert "25%" in result(627)
        send(628, "fall", caption=question)
        assert "снизились на 10%" in result(628)
        send(629, "zero", caption=question)
        assert "нулевой базе" in result(629)
        send(630, "spring", caption="Сравни расходы за март и апрель")
        assert "выросли на 10%" in result(630)
        text(631, "А теперь сравни с мартом")
        assert "выросли на 50%" in result(631)
        print("materials: A03 growth, decline, zero base and scoped continuation ok", flush=True)

        data = send(604, "columns", media_group_id="batch", message_id=900)
        assert post(port, data) == 200
        send(605, "doc", caption="Вложения", media_group_id="batch", message_id=899)
        answer = result(604)
        assert "Вложения" in answer and "1 · абз. 1 — Проверка кириллицы" in answer and "2 · строка 1" in answer
        assert sql("SELECT reason FROM jobs WHERE update_id=605") == "album_joined"
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON o.job_id=j.id "
                   "WHERE update_id IN (604,605) AND kind='local.sendMessage'") == "1"
        send(606, "scan")
        assert "стр. 1 · OCR" in result(606) and "2026" in result(606)
        send(607, "picture", "photo")
        assert "2026" in result(607)
        send(608, "voice", "voice")
        assert "два три" in result(608)
        print("materials: album order, replay, DOCX, CSV, scan, screenshot OCR and Russian Opus ok", flush=True)

        for number, (name, expected) in enumerate([("bad", "повреждён"), ("macro", "Макросы"),
                                                   ("locked", "защищён"), ("pages", "лимит")], 609):
            send(number, name)
            assert expected in result(number)
        for number, command in enumerate(["/pdf Отчёт", "/docx План", "/cover Обзор", "/illustration Тема",
                                          "/chart 1.20 -2 0.01"], 613):
            text(number, command)
            delivery(number, "Document" if number < 615 else "Photo")
        send(618, "picture", "photo", "/edit Обновление")
        delivery(618, "Photo")
        send(619, "slow")
        wait_for("SELECT state FROM jobs WHERE update_id=619", "running")
        time.sleep(0.25)
        text(620, "/cancel")
        wait_for("SELECT state FROM jobs WHERE update_id=619", "cancelled")
        text(621, "/chart 1 bad")
        assert "значений" in result(621)
        assert sql("SELECT count(*) FROM materials m JOIN jobs j ON j.id=m.job_id WHERE update_id=619") == "0"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE update_id BETWEEN 600 AND 621") == "0"
        sql("UPDATE materials SET expires_at=now() WHERE NOT saved; SELECT cleanup_dialogs()")
        assert sql("SELECT count(*) FROM updates WHERE update_id IN (604,605) AND event ? 'file_id'") == "0"
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id "
                   "WHERE update_id=604 AND payload ? 'text'") == "0"
        send(622, "columns")
        assert "1.0000" in result(622)
        text(623, "/forget")
        msg, menu = reply_for(623)
        token = next(row[0]["callback_data"] for row in menu["reply_markup"]["inline_keyboard"]
                     if row[0]["text"] == "Очистить память")
        assert post(port, callback(624, token, msg, topic=45)) == 200
        assert "очищена" in result(624)
        assert sql("SELECT count(*) FROM materials WHERE saved AND expires_at>now()+interval '89 days'") == "1"
        assert sql("SELECT count(*) FROM materials WHERE NOT saved") == "0"
        print("materials: limits, protected files, corrupt input, photo/document delivery, cancel and cleanup ok", flush=True)


def schedules(port):
    def send(number, text, topic=48):
        assert post(port, message(number, text=text, message_thread_id=topic)) == 200
        return reply_for(number)[1]["text"]

    def tick(instant):
        return sql(f"SELECT schedule_tick({BOT},{OWNER},'{instant}',100)")

    def start():
        return subprocess.run([os.path.join(BIN, "scheduler"), "--once"], env=ENV, check=True)

    def verify():
        assert sql("SELECT count(*) FROM schedule_runs WHERE NOT skipped") == "1"
        assert sql("SELECT count(*) FROM updates WHERE update_id<0") == "1"

    with worker():
        assert "Asia/Yekaterinburg" in send(700, "/timezone")
        assert "Неизвестный" in send(701, "/timezone Bad/Zone")
        assert "сохранён" in send(702, "/timezone Asia/Yekaterinburg")
        assert "формат" in send(703, "/daily 25:00 invalid")
        assert "дату" in send(704, "/remind 2099-02-30 04:00 invalid")
        assert "будущем" in send(705, "/remind 2000-01-01 01:00 invalid")
        assert "Добавлено" in send(706, "/remind 2099-05-04 00:01 /ask test")
        assert sql("SELECT next_at='2099-05-03 19:01+00' FROM schedules") == "t"
        assert "сохранён" in send(707, "/timezone UTC")
        assert "2099-05-03 19:01" in send(708, "/schedule")
        assert "нет расписаний" in send(709, "/schedule", 50)
        sql("UPDATE schedules SET next_at=now()-interval '10 seconds'")
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(lambda _: start(), range(2)))
        verify()
        start()
        verify()
        internal = int(sql("SELECT update_id FROM updates WHERE update_id<0"))
        assert reply_for(internal)[1]["text"] == "Напоминание\n/ask test"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id WHERE update_id<0") == "0"

        assert "Добавлено" in send(710, "/daily 00:05 Обзор")
        assert "Добавлено" in send(711, "/remind 2099-01-01 00:00 Пропуск")
        recurring = int(sql("SELECT id FROM schedules WHERE kind='daily'"))
        assert tick("2099-03-19 23:59+00") == "0"
        assert sql("SELECT count(*) FROM schedule_runs WHERE skipped") == "2"
        assert sql(f"SELECT next_at='2099-03-20 00:05+00' FROM schedules WHERE id={recurring}") == "t"
        with ThreadPoolExecutor(max_workers=2) as pool:
            assert sorted(pool.map(tick, ["2099-03-20 00:05+00"]*2)) == ["0", "1"]
        assert tick("2099-03-20 00:05+00") == "0"
        assert sql("SELECT next_daily('America/New_York','09:00','2026-03-07 15:00+00')="
                   "'2026-03-08 13:00+00'") == "t"
        assert "не найдено" in send(712, f"/run {recurring}", 50)
        assert "в очередь" in send(713, f"/run {recurring}")
        assert "отключено" in send(714, f"/unschedule {recurring}")
        assert tick("2099-03-21 00:05+00") == "0"
        assert "не подключён" in send(715, "/onmarket open Демо")
        event = f"SELECT schedule_market({BOT},{OWNER},'open','2099-01-01 10:00+00','2099-01-01 10:03+00',100)"
        assert sql(event) == "1" and sql(event) == "0"
        assert sql(event.replace(str(OWNER), str(OWNER+1))) == "0"
        assert sql("SELECT count(*) FROM schedule_runs WHERE origin='manual'") == "1"
        wait_for("SELECT count(*) FROM jobs WHERE update_id<0 AND state='succeeded'", "4")
        assert sql("SELECT count(*) FROM jobs WHERE update_id<0") == "4"
        print("scheduler: concurrent processes, daily, once, market fixture, manual, DST and misfires ok", flush=True)


def frozen_profile(port):
    assert post(port, message(170, text="Привет")) == 200
    revision = sql("SELECT revision FROM chat_profiles")
    assert sql("SELECT profile_revision FROM updates WHERE update_id=170") == revision
    sql("UPDATE chat_profiles SET revision=revision+1, "
        "profile=jsonb_set(profile,'{model}',to_jsonb('unknown'::text))")
    with worker():
        assert "Привет" in reply_for(170)[1]["text"]
        assert post(port, message(171, text="Привет")) == 200
        assert "Модель не найдена" in reply_for(171)[1]["text"]
    assert sql("SELECT profile_revision FROM updates WHERE update_id=171") != revision
    sql("UPDATE chat_profiles p SET revision=p.revision+1, profile=v.profile "
        f"FROM profile_versions v WHERE v.revision={int(revision)}")
    print("profile: queued job retained its original model after profile switch", flush=True)


def revoked_key(port):
    base = "https://gateway.example.org/team/v1"
    key = ["python3", "scripts/key.py", base, "Локальный", "--directory", "/tmp/atlas-vault"]
    with worker():
        assert post(port, message(180, text="Привет")) == 200
        assert "Привет" in reply_for(180)[1]["text"]
        subprocess.run(key + ["--revoke"], check=True)
        assert post(port, message(181, text="Привет")) == 200
        assert post(port, message(181, text="Привет")) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=181", "waiting_approval")
        wait_for("SELECT e.state FROM external_operations e JOIN jobs j ON j.id=e.job_id "
                 "WHERE j.update_id=181", "simulated")
        alert = sql("SELECT payload->>'text' FROM outbox o JOIN jobs j ON j.id=o.job_id "
                    "WHERE j.update_id=181 AND o.kind='local.sendMessage'")
        assert "приостановлено" in alert and "/providers" in alert and "Привет" not in alert
        assert sql("SELECT count(*) FROM attempts a JOIN jobs j ON j.id=a.job_id "
                   "WHERE j.update_id=181 AND a.outcome='key_unavailable'") == "1"

    subprocess.run(key + ["--demo"], check=True)
    with worker(), worker("--fast"):
        assert post(port, message(182, text="/cancel", message_thread_id=9)) == 200
        assert post(port, message(183, text="/providers")) == 200
        assert "my/chat-v1" in reply_for(183)[1]["text"]
        assert sql("SELECT state, attempt FROM jobs WHERE update_id=181") == "waiting_approval|1"
        pick(port, 183, 250, "Мои подключения")
        pick(port, 250, 251, "1. Новый шлюз · my/chat-v1")
        pick(port, 251, 252, "Удалить")
        blocked = reply_for(252)[1]
        assert "перед удалением" in blocked["text"] and "Удалить и снять назначения" not in str(blocked)
        assert sql("SELECT id FROM jobs WHERE update_id=181") in blocked["text"]
        assert post(port, message(184, text="/cancel")) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=181", "cancelled")
        pick(port, 252, 185, "Отмена")
        reply_for(185)
        assert post(port, message(186, text="Привет")) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=186", "waiting_approval")
        assert post(port, message(187, text="/cancel")) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=186", "cancelled")
        # The target is fenced during enqueue. Also drain the independent cancel job
        # before the next test reduces the fast queue capacity to one.
        wait_for("SELECT state FROM jobs WHERE update_id=187", "succeeded")
    print("revocation: paused, notified, no replay after restart or key replacement, scoped cancel ok",
          flush=True)


def capacity():
    with gateway(GATEWAY, dict(ENV, JOB_QUEUE_LIMIT="1")) as port:
        assert post(port, message(60)) == 200
        assert post(port, message(60)) == 200
        assert post(port, message(61)) == 503
        assert sql("SELECT count(*) FROM updates WHERE update_id=61") == "0"
        assert post(port, message(62, text="/cancel")) == 200
        with worker("--fast"):
            wait_for("SELECT state FROM jobs WHERE update_id=60", "cancelled")
            wait_for("SELECT state FROM jobs WHERE update_id=62", "succeeded")
        assert post(port, message(61)) == 200


def leases(port):
    assert post(port, message(20)) == 200
    claim = f"SELECT job_id FROM claim_job({BOT},{OWNER},false,30,2)"
    job = int(sql(claim))
    draft = 87654
    sql(f"UPDATE jobs SET draft_id={draft} WHERE id={job}")
    stop = {"chat": CHAT, "message_thread_id": 5, "draft_id": draft}

    for index, value in enumerate((dict(stop, message_thread_id=6), dict(stop, draft_id=draft + 1)), 21):
        assert post(port, {"update_id": index, "stopped_message_generation": value}) == 200
    assert sql("SELECT count(*) FROM updates WHERE update_id IN (21,22)") == "0"

    with worker("--fast"):
        assert post(port, {"update_id": 23, "stopped_message_generation": stop}) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=20", "cancelled")
        assert post(port, message(24)) == 200
        assert post(port, message(25, text="/cancel")) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=24", "cancelled")
        wait_for("SELECT count(*) FROM jobs WHERE update_id IN (23,25) AND state='succeeded'", "2")

    assert sql(f"SELECT finish_job({BOT},{OWNER},{job},1,'{{}}',10)") == "f"
    assert post(port, message(26)) == 200
    expired = int(sql(claim))
    for attempt in range(2):
        sql(f"UPDATE jobs SET lease_until=now()-interval '1 second' WHERE id={expired}")
        if not attempt:
            assert int(sql(claim)) == expired
            assert sql(f"SELECT finish_job({BOT},{OWNER},{expired},1,'{{}}',10)") == "f"

    assert sql(claim) == ""
    assert sql("SELECT attempt FROM exhausted_jobs WHERE update_id=26") == "2"
    assert sql("SELECT count(*) FROM attempts WHERE finished_at IS NULL") == "0"

    assert post(port, message(27)) == 200
    abandoned = int(sql(claim))
    sql(f"UPDATE jobs SET lease_until=now()-interval '1 second' WHERE id={abandoned}")
    with worker():
        wait_for("SELECT state FROM jobs WHERE update_id=27", "succeeded")
    assert sql("SELECT attempt FROM jobs WHERE update_id=27") == "2"
    assert post(port, message(28, text="Проверка повтора", message_thread_id=57)) == 200
    started = int(sql(claim))
    sql(f"INSERT INTO model_usage(job_id,attempt) VALUES ({started},1); "
        f"UPDATE jobs SET lease_until=now()-interval '1 second' WHERE id={started}")
    with worker():
        assert "Повторный вызов остановлен" in reply_for(28)[1]["text"]
    assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={started} AND attempt=1") == "1"
    assert sql("SELECT count(*) FROM audit") == sql("SELECT count(*) FROM outbox WHERE kind='job.state'")


if __name__ == "__main__":
    assert os.environ["PGDATABASE"] == "atlas_test" and os.environ["PGHOST"] == "db"
    with gateway(GATEWAY, dict(ENV, OWNER_TELEGRAM_ID="0")) as port:
        assert post(port, message(1)) == 503
    with gateway(GATEWAY, ENV) as port:
        filter_checks(port)
        outage(port)
    with gateway(GATEWAY, ENV) as port:
        provider_menu(port)
        import status
        status.before_setup(port)
        wizard(port)
        status.run(port)
        custom_provider(port)
        leases(port)
        modules(port)
        slow_stream(port)
    with gateway(GATEWAY, ENV) as port, worker():
        assert "Привет" in reply_for(103)[1]["text"]
        assert sql("SELECT attempt FROM jobs WHERE update_id=103") == "1"
        print("restart: persisted update completed once", flush=True)
    with gateway(GATEWAY, ENV) as port:
        memory(port)
        tool_selection(port)
        typed_selection(port)
        profiles(port)
        import conversation
        conversation.run(port)
        attachments(port)
        schedules(port)
        import planning
        planning.notifications(port)
        planning.ideas(port)
        planning.review_stop(port)
        planning.automations(port)
        planning.connections(port)
        import office_tests
        office_tests.run(port)
        import editorial
        editorial.run(port)
        import channel
        channel.run(port)
        import education
        education.run(port)
        import lessons
        lessons.run(port)
        import running
        running.run(port)
        import controls
        controls.run(port)
        import market_tests
        market_tests.run(port)
        import signals
        signals.run(port)
        import simulation
        simulation.run(port)
        import walt
        walt.run(port)
        import signal_feed
        signal_feed.run(port)
    from unittest.mock import patch
    import integration
    with patch.dict(integration.ENV, ATLAS_TEST_ASSISTANT="1"), gateway(GATEWAY, integration.ENV) as port:
        import ai_conversation
        ai_conversation.run(port)
        import owner_reply
        owner_reply.run(port)
        import channel_binding
        channel_binding.run(port)
        import channel_memory
        channel_memory.run(port)
        import audience
        audience.run(port)
        import channel_activities
        channel_activities.run(port)
        import editorial_desk
        editorial_desk.run(port)
        import natural_settings
        natural_settings.run(port)
        import natural_tools
        natural_tools.run(port)
        import photo_vision
        photo_vision.run(port)
        import wallet_signals
        wallet_signals.run(port)
    with gateway(GATEWAY, ENV) as port:
        frozen_profile(port)
        revoked_key(port)
    capacity()
    import private_message_parts
    private_message_parts.run()
    print("integration: filtering, outage, 10 deliveries, restart, callbacks, cancellation, leases ok")
