"""Verify long private responses on the isolated Telegram fixture."""
import hashlib
import json
from unittest.mock import patch
from urllib.request import urlopen

from integration import BOT, ENV, GATEWAY, OWNER, callback, gateway, message, post, sql, wait_for, worker

TEST_BOT = BOT + 43
TOPIC = 6099
ENDPOINT = "http://emulator:8090/message-parts/"


def receipts():
    with urlopen(ENDPOINT + "receipts", timeout=4) as response:
        return json.load(response)


def ready_answer(port, number, failure, text, menu=False):
    with urlopen(ENDPOINT + "control", json.dumps({"failure": failure}).encode(), timeout=4) as response:
        assert json.load(response)["ok"]
    event = message(number, message_thread_id=TOPIC)
    assert post(port, event) == post(port, event) == 200
    job = int(sql(f"SELECT job_id FROM claim_job({TEST_BOT},{OWNER},false,30,2)"))
    answer = dict(text=text)
    if menu:
        answer["buttons"] = [dict(action="cancel", text="Отмена")]
    payload = json.dumps(answer, ensure_ascii=False)
    assert sql(f"SELECT finish_dialog({TEST_BOT},{OWNER},{job},1,$fixture${payload}$fixture$,120)") == "t"
    assert sql(f"SELECT payload->>'text' FROM outbox WHERE job_id={job} AND kind='local.sendMessage'") == text
    return job


def verify_text(log, rendered):
    expected = rendered.encode("utf-16-le")
    offset = 0
    for row in log:
        assert 0 < row["units"] <= 4096 and row["chat"] == OWNER
        end = offset + 2 * row["units"]
        part = expected[offset:end].decode("utf-16-le")
        assert row["digest"] == hashlib.sha256(part.encode()).hexdigest()
        offset = end
    assert offset == len(expected)


def verify_replies(job, delivered):
    # Give the synthetic answer a temporary, topic-scoped memory. Derive
    # quotes from actual message IDs, never from text in the inbound reply.
    result = sql(f"""
        BEGIN;
        WITH profile AS (
            INSERT INTO provider_profiles(bot_id,owner_id,settings)
              VALUES({TEST_BOT},{OWNER},'{{"name":"test","model":"test","base_url":"https://example.test",
                                           "protocol":"responses","secret_ref":"fixture"}}')
              RETURNING bot_id,owner_id,id
        )
        INSERT INTO memory_spaces(bot_id,owner_id,topic_id,project,provider_id)
          SELECT bot_id,owner_id,{TOPIC},'личное',id FROM profile;
        UPDATE updates u SET memory_id=m.id,memory_generation=m.generation,memory_data=true,
            event='{{"kind":"text","assistant_action":"answer","text":"Объясни пример"}}'
          FROM memory_spaces m WHERE u.update_id=98001 AND u.bot_id={TEST_BOT}
            AND (m.bot_id,m.owner_id,m.topic_id)=(u.bot_id,u.owner_id,u.topic_id);
        INSERT INTO memory_turns(job_id,space_id,question,answer)
          SELECT j.id,u.memory_id,u.event->>'text',o.payload->>'text'
          FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN outbox o ON j.id=o.job_id
          WHERE j.id={job} AND o.kind='local.sendMessage';
        CREATE TEMP VIEW quoted AS
          SELECT p.start_units,assistant_reply_context(src,{job}+1)->>'text' AS body,
                 assistant_reply_context(jsonb_populate_record(src,jsonb_build_object('topic_id',{TOPIC+1})),{job}+1) AS foreign_topic
          FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN outbox o ON j.id=o.job_id
          JOIN telegram_message_parts p ON o.id=p.outbox_id,
          LATERAL jsonb_populate_record(u,jsonb_build_object('event',jsonb_build_object(
              'reply_to',p.message_id,'reply_from',{TEST_BOT},'text','Уточни этот фрагмент'))) src
          WHERE j.id={job} AND p.state='sent';
        SELECT json_agg(body ORDER BY start_units),bool_and(foreign_topic IS NULL) FROM quoted;
        UPDATE memory_turns SET expires_at=now()-interval '1 minute' WHERE job_id={job};
        SELECT bool_and(body IS NULL) FROM quoted;
        ROLLBACK;
    """)
    quoted, other_topic, expired = result.replace("|", "\n").splitlines()
    assert other_topic == expired == "t"
    parts = json.loads(quoted)
    assert len(parts) == len(delivered)
    for part, row in zip(parts, delivered):
        assert part and hashlib.sha256(part.encode()).hexdigest() == row["digest"]


def run():
    assert ENV["PGHOST"] == "db" and ENV["PGDATABASE"] == "atlas_test"
    with patch.dict(ENV, TELEGRAM_BOT_ID=str(TEST_BOT), TELEGRAM_TRANSPORT="fixture",
                    EXTERNAL_WRITES="false", TRADING_MODE="off", PUBLISH_MODE="draft"), gateway(GATEWAY, ENV) as port:
        # A surrogate pair straddles the naive 4096-unit boundary, and
        # the bold span ends in the third message, beyond 16 KiB of UTF-8.
        emphasized = "Я"*4095 + "📉" + "Б"*5170
        suffix = "\n\n" + "Фрагмент с пробелами и кириллицей. "*120 + "Готово."
        job = ready_answer(port, 98001, "busy", "**" + emphasized + "**" + suffix, menu=True)
        operation = f" FROM external_operations WHERE job_id={job} AND operation='local.sendMessage'"
        attempts = (" FROM telegram_message_parts p JOIN outbox o ON p.outbox_id=o.id "
                    f"WHERE o.job_id={job}")
        with worker():
            wait_for("SELECT count(*)" + attempts + " AND state='retry'", "1")
        assert sql("SELECT state" + operation) == "pending"
        with worker(), worker():
            wait_for("SELECT state" + operation, "sent", 15)
        log = receipts()
        assert log[1]["status"] == "busy" and dict(log[1], status=None) == log[2]
        delivered = [row for row in log if not row["status"]]
        verify_text(delivered, emphasized + suffix)
        assert delivered[0]["units"] == 4095
        assert all(not row["markup"] for row in delivered[:-1]) and delivered[-1]["markup"]
        remaining = len(emphasized.encode("utf-16-le")) // 2
        for row in delivered:
            length = min(row["units"], remaining)
            assert row["entities"] == ([dict(type="bold", offset=0, length=length)] if length else [])
            remaining -= length

        ids = sql("SELECT message_id" + attempts + " AND p.state='sent' ORDER BY start_units").splitlines()
        assert len(set(ids)) == len(ids) == len(delivered)
        assert sql("SELECT external_id" + operation) == ids[-1]
        verify_replies(job, delivered)
        token = sql(f"SELECT token FROM buttons WHERE job_id={job}")
        assert post(port, callback(98002, token, int(ids[0]), TOPIC)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=98002") == "0"
        assert post(port, callback(98003, token, int(ids[-1]), TOPIC)) == 200
        with worker("--fast"), worker():
            wait_for("SELECT state FROM jobs WHERE update_id=98003", "succeeded")
            wait_for("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
                     "WHERE j.update_id=98003 AND e.operation='local.sendMessage'", "sent")

        job = ready_answer(port, 98004, "unknown", "Ж"*12000)
        with worker():
            wait_for("SELECT count(*) FROM telegram_message_parts p JOIN outbox o ON o.id=p.outbox_id "
                     f"WHERE o.job_id={job} AND p.end_units IS NOT NULL AND p.state='unknown'", "1")
        assert sql(f"SELECT state FROM external_operations WHERE job_id={job} AND operation='local.sendMessage'") == "unknown"
        assert sql(f"SELECT delivery_after IS NULL FROM outbox WHERE job_id={job} AND kind='local.sendMessage'") == "t"
        # A subsequent successful delivery proves the queue is live after
        # restart and did not resend the ambiguous part or skip ahead.
        with worker():
            assert post(port, message(98005, message_thread_id=TOPIC + 1)) == 200
            wait_for("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
                     "WHERE j.update_id=98005 AND e.operation='local.sendMessage'", "sent")
        assert [row["status"] for row in receipts()] == [None, "unknown"]
    print("Private delivery: long UTF-8, entities, topic, final keyboard, restart, 429 and ambiguous send ok", flush=True)
