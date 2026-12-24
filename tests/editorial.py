"""Editorial settings are private data in the selected project, never a post."""
from integration import sql, worker
from planning import identifier, press, send


def run(port):
    def edit(n, line, topic=62):
        return send(port, 1100+n, line, topic=topic)

    with worker():
        profile = edit(0, "/editor")
        assert "Календарь недели" in profile and "Итоги и план" in profile
        for n, value in enumerate(("audience Начинающие", "language Русский", "style Короткие фразы",
                                   "length 1800", "frequency 4"), 1):
            assert "сохранены" in edit(n, "/editor "+value)
        assert "4096" in edit(6, "/editor length 4097")
        assert "до 7" in edit(7, "/editor frequency 0")
        assert "HTTPS" in edit(8, "/editor source http://example.org")
        assert "HTTPS" in edit(9, "/editor source https://example.org/news?private=value")
        url = "/editor source https://example.org/news"
        source = identifier(edit(10, url))
        assert source == identifier(edit(11, url))
        sample = identifier(edit(12, "/editor example Пример редакции"))
        assert "Пн" in edit(13, "/rubric 1 Новости недели")
        assert "до 7" in edit(14, "/rubric 8 Тема")
    with worker(), worker("--fast"):
        summary = edit(15, "/editor")
        assert all(x in summary for x in ("Начинающие", "Русский", "Короткие фразы", "1800", "4", "Новости недели"))
        assert "источник" in edit(16, "/editor list")
        assert "не найдена" in edit(17, f"/editor show {sample}", 63)
        assert "Пример редакции" == edit(18, f"/editor show {sample}")
        assert "удалена" in edit(19, f"/editor remove {source}")
        assert "не найдена" in edit(20, f"/editor show {source}")
        assert "Другое" in edit(21, "/project Другое")
        assert "Новости недели" not in edit(22, "/editor")
        assert "личное" in edit(23, "/project личное")
        assert "Новости недели" in edit(24, "/editor")
        edit(25, "/forget")
        press(port, 1125, 1126, "Очистить память", topic=62)
        assert "Новости недели" not in edit(27, "/editor")
        assert sql(f"SELECT count(*) FROM editorial_materials WHERE id={sample}") == "0"
        assert sql("SELECT event ? 'text' FROM updates WHERE update_id=1112") == "f"
        assert sql("SELECT count(*) FROM model_usage u JOIN jobs j ON j.id=u.job_id "
                   "WHERE j.update_id BETWEEN 1100 AND 1127") == "0"
        print("editorial: settings, 7 rubrics, validation, restart, scoping, removal and forget ok", flush=True)
