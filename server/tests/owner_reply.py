"""Replies to an authenticated owner request that produced no conversation turn."""
from integration import AUTHOR, CHAT, message, post, reply_for, sql, worker


def run(port):
    parent = {"message_id": 9129701, "from": AUTHOR, "chat": CHAT, "text": "untrusted_quote"}

    def follow(number, text, **fields):
        event = message(number, text=text, message_thread_id=6197, reply_to_message={**parent, **fields})
        assert post(port, event) == post(port, event) == 200
        assert sql(f"SELECT event::text LIKE '%untrusted_quote%' FROM updates WHERE update_id={number}") == "f"
        return reply_for(number)

    with worker(), worker("--fast"):
        # A handled upstream failure leaves the user input in the inbox without a memory turn.
        original = message(129701, message_id=parent["message_id"], message_thread_id=6197,
                           text="Как подключить тг канал?")
        assert post(port, original) == 200
        job, view = reply_for(129701)
        assert "серверную ошибку" in view["text"]
        assert sql(f"""SELECT u.event->>'kind'='assistant' AND u.memory_data
                        AND NOT EXISTS (SELECT FROM memory_turns WHERE job_id=j.id)
                        FROM updates u JOIN jobs j USING(bot_id,update_id) WHERE j.id={job}""") == "t"
        assert "Тема сообщения · Как подключить тг канал?" in follow(129702, "Про что это?")[1]["text"]

        # Reproduce a pre-upgrade request without running the new index research route.
        sql("""UPDATE updates SET event=jsonb_set(event,'{text}',
                   '"пост в тг нужно про nasdaq100 и sp500 какие ожидания от этих двух активов"')
               WHERE update_id=129701""")
        draft, view = follow(129703, "всмысле какой я написал что я хочу")
        assert "Nasdaq-100 и S&P 500" in view["text"] and "В редакцию" in str(view["reply_markup"])
        assert sql(f"""SELECT NOT EXISTS (SELECT FROM post_versions WHERE id={draft})
                        AND NOT event ?| ARRAY['web_sources','web_checked','walt_request']
                        FROM updates WHERE update_id=129703""") == "t"
        blocked, view = follow(129704, "Про что это?", chat={"type": "group", "id": -6197})
        assert "Не нашёл доступный текст" in view["text"]
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={blocked}") == "0"

    sql("""BEGIN;
        DO $$
        DECLARE
            prior jsonb := '{"id":"c","model":"test","secret_ref":"a","base_url":"https://example.org",
                            "version":3,"capabilities":{"tools":false}}';
            updated jsonb := jsonb_set(prior,'{capabilities,tools}','true')||'{"version":4}';
        BEGIN
            ASSERT owner_reply_tool_upgrade(prior,updated);
            ASSERT NOT owner_reply_tool_upgrade(prior,updated||'{"model":"other"}');
            ASSERT NOT owner_reply_tool_upgrade(prior,updated||'{"base_url":"https://other.example.org"}');
            ASSERT NOT owner_reply_tool_upgrade(prior,updated||'{"secret_ref":"b"}');
            ASSERT NOT owner_reply_tool_upgrade(prior,updated||'{"id":"d"}');
            ASSERT NOT owner_reply_tool_upgrade(prior,updated||'{"tools":true}');
            ASSERT NOT owner_reply_tool_upgrade(updated,prior);
        END $$;
        DO $$
        DECLARE
            src updates;
            jid bigint := (SELECT id FROM jobs WHERE update_id=129703);
        BEGIN
            SELECT * INTO STRICT src FROM updates WHERE update_id=129703;
            ASSERT assistant_reply_context(src,jid)->>'author'='owner';
            src.event := src.event-'reply_from';
            ASSERT assistant_reply_context(src,jid)->>'text' LIKE '%nasdaq100 и sp500%';
            src.profile_revision := src.profile_revision+1;
            ASSERT assistant_reply_context(src,jid) IS NULL;
            src.profile_revision := src.profile_revision-1;
            src.topic_id := src.topic_id+1;
            ASSERT assistant_reply_context(src,jid) IS NULL;
            src.topic_id := src.topic_id-1;
            src.memory_generation := src.memory_generation+1;
            ASSERT assistant_reply_context(src,jid) IS NULL;
            src.memory_generation := src.memory_generation-1;
            UPDATE topics SET project='different' WHERE topic_id=6197;
            ASSERT assistant_reply_context(src,jid) IS NULL;
            UPDATE topics SET project=m.project FROM memory_spaces m WHERE m.id=src.memory_id AND topics.topic_id=6197;
            ASSERT assistant_reply_context(src,jid) IS NOT NULL;
            UPDATE updates SET event=jsonb_set(event,'{text}','"мой кошелек"') WHERE update_id=129701;
            ASSERT assistant_reply_context(src,jid) IS NULL;
            UPDATE updates SET event=jsonb_set(event,'{text}','"Тема поста"'),
                received_at=now()-interval '31 days' WHERE update_id=129701;
            ASSERT assistant_reply_context(src,jid) IS NULL;
        END $$;
        ROLLBACK;""")
    print("Owner replies after failed generation: verified source, draft only, scope and retention ok")
