BEGIN;
SET LOCAL plpgsql.check_asserts=on;
SET LOCAL atlas.studio='on';

DO $$
DECLARE
    b constant bigint := 98104;
    o constant bigint := 98105;
    monday constant timestamptz := '2027-01-04 09:01:00+00';
    src updates;
    other updates;
    queued updates;
    jid bigint;
    provider uuid;
    alternate uuid;
    answer jsonb;
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable test database';
    END IF;
    ASSERT studio_instant('2026-03-29 02:15','Europe/Berlin') IS NULL;
    ASSERT studio_instant('2026-10-25 02:15','Europe/Berlin') IS NULL;
    ASSERT studio_instant('2026-10-25 03:15','Europe/Berlin')=timestamptz '2026-10-25 02:15+00';
    ASSERT studio_instant('2026-12-27 14:25','Asia/Kathmandu')=timestamptz '2026-12-27 08:40+00';
    ASSERT studio_instant('2026-02-29 12:00','UTC') IS NULL;
    ASSERT studio_instant('2026-12-31 24:00','UTC') IS NULL;
    INSERT INTO owners VALUES(b,o,o);
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(b,o,'{"name":"demo","model":"test","protocol":"responses","base_url":"https://example.org","secret_ref":"fixture"}')
        RETURNING id INTO provider;
    INSERT INTO provider_routes VALUES(b,o,'chat',provider);
    PERFORM sync_chat_profile(b,o);
    PERFORM enqueue(b,o,'{"topic_id":3,"kind":"text","update_id":1,"text":"/studio"}',100);
    SELECT * INTO STRICT src FROM updates WHERE bot_id=b AND update_id=1;
    SELECT id INTO STRICT jid FROM jobs WHERE bot_id=b AND update_id=1;
    PERFORM studio_menu(src,jid,false);

    INSERT INTO schedule_settings(bot_id,owner_id,zone) VALUES(b,o,'UTC') ON CONFLICT(bot_id,owner_id)
        DO UPDATE SET zone='UTC';
    UPDATE studio_settings SET scheduled=true,zone='UTC',audio='silent',feedback='{"likes":1}'
        WHERE (space_id,profile_revision)=(src.memory_id,src.profile_revision);
    ASSERT FOUND;
    PERFORM sync_chat_profile(b,o);
    ASSERT (SELECT scheduled AND feedback='{"likes":1}' FROM studio_settings WHERE space_id=src.memory_id);
    PERFORM studio_tick(b,o,monday);
    PERFORM studio_tick(b,o,monday);
    SELECT * INTO STRICT queued FROM updates WHERE bot_id=b AND event->'studio_schedule'='true';
    ASSERT queued.profile_revision=src.profile_revision;
    ASSERT (SELECT last_day=DATE '2027-01-04' FROM studio_settings WHERE space_id=src.memory_id);

    -- Editing the model leaves the UUID and the memory space unchanged.
    UPDATE provider_profiles SET version=version+1,settings=settings||'{"model":"other"}' WHERE id=provider;
    PERFORM sync_chat_profile(b,o);
    ASSERT NOT EXISTS (SELECT FROM studio_settings WHERE space_id=src.memory_id);
    answer := studio_menu(queued,jid,false);
    ASSERT answer->>'text' LIKE 'Открой /start%';
    ASSERT NOT EXISTS (SELECT FROM studio_settings WHERE space_id=src.memory_id);

    -- An old subscription restored out of order must fail closed even without the trigger.
    INSERT INTO studio_settings(space_id,profile_revision,scheduled,zone,audio,feedback)
        VALUES(src.memory_id,src.profile_revision,true,'UTC','silent','{"likes":1}');
    PERFORM studio_tick(b,o,monday+interval '1 day');
    ASSERT (SELECT count(*) FROM updates WHERE bot_id=b AND event->'studio_schedule'='true')=1;
    PERFORM enqueue(b,o,'{"topic_id":3,"kind":"text","update_id":2,"text":"/studio"}',100);
    SELECT * INTO STRICT other FROM updates WHERE bot_id=b AND update_id=2;
    SELECT id INTO STRICT jid FROM jobs WHERE bot_id=b AND update_id=2;
    ASSERT other.memory_id=src.memory_id AND other.profile_revision<>src.profile_revision;
    PERFORM studio_menu(other,jid,false);
    ASSERT (SELECT profile_revision=other.profile_revision AND NOT scheduled
        AND zone IS NULL AND last_day IS NULL AND feedback='{}' AND audio='music'
        FROM studio_settings WHERE space_id=src.memory_id);

    -- Switching away and back also requires a fresh opt-in.
    UPDATE studio_settings SET scheduled=true,zone='UTC',feedback='{"likes":1}' WHERE space_id=src.memory_id;
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(b,o,'{"name":"alternate","model":"test","protocol":"responses","base_url":"https://example.org","secret_ref":"fixture"}')
        RETURNING id INTO alternate;
    UPDATE provider_routes SET profile_id=alternate WHERE bot_id=b AND owner_id=o AND task='chat';
    PERFORM sync_chat_profile(b,o);
    UPDATE provider_routes SET profile_id=provider WHERE bot_id=b AND owner_id=o AND task='chat';
    PERFORM sync_chat_profile(b,o);
    PERFORM studio_tick(b,o,monday+interval '2 days');
    ASSERT NOT EXISTS (SELECT FROM studio_settings WHERE space_id=src.memory_id);
    ASSERT (SELECT count(*) FROM updates WHERE bot_id=b AND event->'studio_schedule'='true')=1;
END $$;
ROLLBACK;
