"""Education is installed as a separately compiled native SDK module."""
from integration import check_home, reply_for, sql, worker
from planning import send, press


def run(port):
    def command(n, text):
        return send(port, 1400+n, text, topic=72)

    with worker(), worker("--fast"):
        command(0, "/modules")
        lesson = command(1, "/study комиссии | 10000 | 10200 | 0,1")
        for value in ("200,00 ₽", "10,00 ₽", "10,20 ₽", "179,80 ₽", "20,20 ₽"):
            assert value in lesson
        quiz = command(2, "/quiz комиссии")
        course = command(3, "/course комиссии")
        assert "179,80 ₽" in quiz and "Три вопроса" in quiz
        assert "179,80 ₽" in course and "Занятие 3" in course
        loss = command(4, "/study комиссии | 110 | 90 | 0,95")
        assert "−21,91 ₽" in loss and "1,05 ₽" in loss and "0,86 ₽" in loss
        assert "0,02 ₽" in command(5, "/study комиссии | 0,50 | 0,50 | 1")
        assert "Укажи" in command(6, "/study комиссии | 1 | 1 | 0,123")
        assert "Укажи" in command(7, "/quiz комиссии | 9999999999999999999999999 | 1 | 10")
        compact = command(8, "/study кратко комиссии")
        assert "179,80 ₽" in compact and len(compact) != len(lesson)
        assert sql("SELECT count(DISTINCT tool) FROM tool_calls t JOIN jobs j ON t.job_id=j.id "
                   "WHERE status=0 AND j.update_id BETWEEN 1401 AND 1408") == "3"
        assert "отключён" in command(9, "/disable education")
        command(15, "/start")
        check_home(reply_for(1415)[1])
        command(17, "/modules")
        assert "/study" not in str(reply_for(1417)[1])
        assert "отключена" in command(10, "/quiz комиссии")
        assert "Редакция" in command(11, "/editor")
        assert command(12, "/echo test") == "test"
        assert "Пробный запуск" in command(13, "/preview education комиссии")
        assert "включена" in press(port, 1413, 1414, "Включить версию", topic=72)
        command(16, "/start")
        check_home(reply_for(1416)[1])
        command(18, "/modules")
        assert "/study" in str(reply_for(1418)[1]["reply_markup"])
        print("education: three tools, exact fees, rounding, overflow rejection, preview and isolation ok", flush=True)
