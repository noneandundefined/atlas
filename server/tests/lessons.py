"""Education acceptance via the private webhook, independent of the model."""
import io
from pathlib import Path
import subprocess

from PIL import Image

from integration import callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import send

TOPIC = 73
SAMPLE = ("Подготовь пять карточек для новичка о комиссиях. Покупка за 10 000 ₽, продажа за 10 200 ₽, "
          "комиссия 0,1% от суммы каждой операции. Добавь три вопроса и PDF до пяти страниц")
VALUES = ("200,00 ₽", "10,00 ₽", "10,20 ₽", "179,80 ₽")


def content(item):
    return bytes.fromhex(sql(f"SELECT encode(content,'hex') FROM materials WHERE job_id={item[0]}"))


def run(port, directory=None):
    def say(n, value):
        return send(port, 1500+n, value, topic=TOPIC)

    def picture(n, value):
        data = message(1500+n, text=value, message_thread_id=TOPIC)
        assert post(port, data) == post(port, data) == 200
        return media(1500+n)

    def click(item, n, label, kind=""):
        rows = item[1]["reply_markup"]["inline_keyboard"]
        token = next(r[0]["callback_data"] for r in rows if r[0]["text"] == label)
        event = callback(1500+n, token, item[0], topic=TOPIC)
        assert post(port, event) == 200
        if kind:
            return media(1500+n, kind)
        return reply_for(1500+n)

    with worker(), worker("--fast"):
        assert "По умолчанию" in say(0, "/learn")
        first = picture(1, SAMPLE)
        cards = [first]
        for n in range(2, 6):
            cards.append(click(cards[-1], n, "Дальше", "Photo"))
        for index, card in enumerate(cards):
            assert f"{index+1} / 5" in card[1]["caption"]
            image = Image.open(io.BytesIO(content(card)))
            assert image.size[0] == 1080 and image.getextrema()[0][0] < 60
        summary = " ".join(c[1]["caption"] for c in cards)
        assert all(value in summary for value in VALUES)
        pdf = click(cards[-1], 6, "Экспортировать", "Document")
        data = content(pdf)
        pages = subprocess.check_output(["pdftotext", "-layout", "-", "-"], input=data).decode()
        assert pages.count("\f") == 5 and pages.count("?") == 3
        assert all(value in pages for value in VALUES)
        revised = click(pdf, 7, "Изменить оформление", "Document")
        assert content(revised) != data
        assert subprocess.check_output(["pdftotext", "-layout", "-", "-"], input=content(revised)).decode() == pages
        assert sql("SELECT count(*) FROM tool_calls c JOIN jobs j ON c.job_id=j.id "
                   "WHERE j.update_id BETWEEN 1501 AND 1507") == "1"
        assert sql("SELECT count(*) FROM model_usage c JOIN jobs j ON c.job_id=j.id "
                   "WHERE j.update_id BETWEEN 1501 AND 1507") == "0"
        test = click(revised, 8, "Пройти тест")
        for i, label in enumerate(["B", "A", "C"]):
            answer = click(test, 9+2*i, label)
            text = answer[1]["text"]
            assert "Верно" in text and VALUES[[0, 1, 3][i]] in text
            if i == 1:
                assert VALUES[2] in text
            if i < 2:
                test = click(answer, 10+2*i, "Следующий вопрос")
        short = click(answer, 14, "Сократить")
        assert VALUES[-1] in short[1]["text"]
        simple = click(short, 15, "Объяснить проще")
        assert "Сначала платишь" in simple[1]["text"]
        changed = click(simple, 16, "Сменить пример")
        assert "2500,00" in changed[1]["text"] and "159,66" in changed[1]["text"]

        say(17, "/channel approval")
        original = say(18, "/study комиссии")
        assert VALUES[-1] in original
        draft = click(reply_for(1518), 19, "В редакцию", "Photo")
        assert "ручной выпуск" in draft[1]["caption"] and VALUES[-1] in draft[1]["caption"]
        assert sql(f"SELECT state FROM post_versions WHERE id={draft[0]}") == "draft"
        sent = click(draft, 20, "Одобрить")
        assert sql(f"SELECT state FROM post_versions WHERE id={draft[0]}") == "sent", sent[1]["text"]
        assert "Проверь" in say(21, "/learn limit 0")
        assert "Проверь" in say(22, "/learn link https://private@example.org/")
        say(23, "/learn limit 1")
        say(24, "/learn goal Проверь округление")
        say(25, "/learn link https://example.org/study")
        say(26, "/learn format cards")
        private = picture(27, "/study комиссии")
        assert "Проверь округление" in private[1]["caption"] and "В редакцию" not in str(private)
        assert "Дальше" not in str(private)
        packed = click(private, 28, "Экспортировать", "Document")
        compressed = subprocess.check_output(["pdftotext", "-", "-"], input=content(packed)).decode()
        assert compressed.count("\f") == 1 and VALUES[-1] in compressed and "example.org" in compressed
        say(29, "/learn format text")
        say(30, "/learn language en")
        assert "Net result" in say(31, "/study комиссии")
        from attachments import upload
        payload = b"File fact for private lesson,42\n"
        upload("lesson-source", payload)
        event = message(1532, message_thread_id=TOPIC, document={"file_id": "lesson-source", "file_size": len(payload)})
        del event["message"]["text"]
        assert post(port, event) == 200
        assert "File fact" in reply_for(1532)[1]["text"]
        say(33, "/learn file")
        assert "File fact" in say(34, "/study Evidence")
        assert "нет такого" in send(port, 1535, "/learn file", topic=74)
        pending = reply_for(1534)
        token = pending[1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        other_chat = callback(1550, token, pending[0], topic=TOPIC)
        other_chat["callback_query"]["message"]["chat"] = {"id": -1001234567890, "type": "channel"}
        assert post(port, other_chat) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=1550") == "0"
        assert "отключён" in say(36, "/disable education")
        assert post(port, callback(1551, token, pending[0], topic=TOPIC)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=1551") == "0"
        assert "отключена" in say(37, "/study комиссии")
        assert "Редакция" in say(38, "/editor")
        assert "Привет" in say(39, "Привет")
        say(40, "/preview education комиссии")
        click(reply_for(1540), 41, "Включить версию")

        signal = picture(42, "/signal demo")
        assert "ДЕМО" in signal[1]["caption"] and "ШОРТ" in signal[1]["caption"]
        assert "−0.7%" in signal[1]["caption"] and "Заявки недоступны" in signal[1]["caption"]
        assert Image.open(io.BytesIO(content(signal))).size == (1200, 736)
        detail = click(signal, 43, "💡 Объяснить", "Photo")
        assert "Пунктир" in detail[1]["caption"]
        other = click(detail, 44, "⚡ Следующий пример", "Photo")
        assert "ЛОНГ" in other[1]["caption"] and content(other) != content(signal)
        renewed = click(other, 45, "🔄 Обновить график", "Photo")
        assert content(renewed) == content(other)
        say(46, "/learn clear")
        say(47, "/learn language ru")
        test_start = say(48, "/quiz комиссии")
        assert "Три вопроса" in test_start
        retry = click(reply_for(1548), 49, "Пройти тест")
        wrong = click(retry, 52, "A")
        assert "Проверь ещё раз" in wrong[1]["text"] and "200,00 ₽" in wrong[1]["text"]
        assert "auto" in say(60, "/learn layout reset")
        assert "Выбери" in say(61, "/learn layout unknown")
        event = message(1562, text="/course pdf комиссии", message_thread_id=TOPIC)
        assert post(port, event) == post(port, event) == 200
        issue = media(1562, "Document")
        assert "Разбор" in issue[1]["caption"]
        second = click(issue, 63, "Хочу иначе", "Document")
        assert "Практикум" in second[1]["caption"] and content(issue) != content(second)
        assert "Учту оценку" in click(second, 64, "Чаще так")[1]["text"]
        assert sql("SELECT count(*) FROM tool_calls c JOIN jobs j ON c.job_id=j.id "
                   "WHERE j.update_id BETWEEN 1562 AND 1564") == "1"
        assert sql("SELECT count(*) FROM model_usage c JOIN jobs j ON c.job_id=j.id "
                   "WHERE j.update_id BETWEEN 1562 AND 1564") == "0"
        assert "Вопросы и ответы" in say(65, "/course комиссии")
        assert "Практикум" in say(66, "/course комиссии")
        settings = say(67, "/learn")
        assert "research -1" in settings and "workbook 1" in settings
        assert "пока нет" in send(port, 1568, "/learn", topic=74)
        assert "пока нет" in say(69, "/learn layout reset")
        say(70, "/learn layout dialogue")
        assert "Вопросы и ответы" in say(71, "/course комиссии")
        assert "Вопросы и ответы" in say(72, "/course комиссии")
        if directory:
            preview = Path(directory)
            (preview/"lesson.pdf").write_bytes(data)
            (preview/"signal.png").write_bytes(content(signal))
            (preview/"signal2.png").write_bytes(content(other))
        print("lessons: 5 cards, quiz, PDF, restyle, scope, editorial handoff and demo chart ok", flush=True)
