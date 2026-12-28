"""Use a bound local channel, then simulate a direct transport in SQL only."""
import json

from integration import BOT, OWNER, message, post, sql
from office_tests import media


def run(port, topic):
    event = message(97840, text="/report day", message_thread_id=topic)
    assert post(port, event) == post(port, event) == 200
    job, photo = media(97840)
    caption = photo["caption"]
    assert caption.startswith("Демо · Дневной отчёт")
    assert "Только черновики" in caption and "демо · участников 321" in caption, caption
    assert "На досках нет задач" in caption and "Запланировано 0" not in caption
    scope, channel, binding = json.loads(sql(
        "SELECT jsonb_build_array(space_id,channel_id,bound_by) FROM channel_bindings "
        f"JOIN report_snapshots USING(space_id) WHERE job_id={job}"))

    def simulate(change="", **overrides):
        source = dict(managed=True, publishing=False, mode="direct", count=4321,
                      channel=channel, binding=binding)
        source.update(overrides)
        request = json.dumps(dict(op="snapshot", weekly=False, checked=[], audience=source))
        return json.loads(sql(f"""
            BEGIN;
            UPDATE jobs SET state='running',attempt=attempt+1,lease_until=now()+interval '1 minute' WHERE id={job};
            DELETE FROM report_snapshots WHERE job_id={job};
            UPDATE channel_bindings SET direct=true WHERE space_id={scope};
            UPDATE channel_examples SET published_at=now() WHERE space_id={scope} AND message_id=72;
            {change}
            SELECT office_step({BOT},{OWNER},id,attempt,'{request}'::jsonb) FROM jobs WHERE id={job};
            ROLLBACK;
        """))

    direct = simulate()
    assert direct["lines"][0] == "Дневной отчёт · текущий проект"
    assert "Telegram · участников 4321" in direct["lines"][6]
    assert direct["metrics"]["publications"] == 1 and not direct["metrics"]["demo"]
    assert simulate(count=0)["metrics"]["members"] == 0
    assert "нет ответа Telegram" in simulate(count=-1)["lines"][6]
    paused = simulate(f"UPDATE channel_policies SET paused=true WHERE space_id={scope};")
    assert paused["metrics"]["members"] == 4321 and "приостановлены" in paused["lines"][4]

    disabled = f"""INSERT INTO module_decisions VALUES({BOT},{OWNER},'channel','1',false,{job})
                   ON CONFLICT(bot_id,owner_id,module) DO UPDATE SET enabled=false;"""
    revoked = f"""INSERT INTO action_policies(bot_id,owner_id,channel) VALUES({BOT},{OWNER},false)
                  ON CONFLICT(bot_id,owner_id) DO UPDATE SET channel=false;"""
    for denied in (simulate(disabled), simulate(revoked), simulate(channel=channel-1),
                   simulate(binding=binding-1), simulate(mode="fixture"), simulate(managed=False)):
        assert denied["metrics"]["members"] is None and denied["metrics"]["publications"] is None
        assert "4321" not in denied["lines"][6]
    print("reports: draft and paused reads, direct vs fixture, binding and permissions ok", flush=True)
