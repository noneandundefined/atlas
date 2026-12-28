\set ON_ERROR_STOP 1
BEGIN;
SELECT pg_advisory_xact_lock(41525801);
DO $$
BEGIN
    IF current_database() <> 'atlas_server' OR to_regclass('public.telegram_updates') IS NOT NULL THEN
        RAISE EXCEPTION 'A dedicated atlas_server database is required';
    END IF;
    IF to_regclass('public.server_versions') IS NULL AND
       EXISTS (SELECT 1 FROM pg_tables WHERE schemaname='public') THEN
        RAISE EXCEPTION 'Refusing to initialize a nonempty database';
    END IF;
END $$;

CREATE TABLE IF NOT EXISTS server_versions (
    version integer PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now()
);

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=1) AS bootstrap \gset
\if :bootstrap
\ir 001_owner.sql
\ir 010_ai.sql
\ir 015_oidc.sql
\ir 030_market.sql
\ir 040_content.sql
\ir 050_media.sql
INSERT INTO server_versions(version) VALUES(1);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=2) AS login_codes \gset
\if :login_codes
\ir 060_telegram_login.sql
INSERT INTO server_versions(version) VALUES(2);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=3) AS model_types \gset
\if :model_types
\ir 070_model_types.sql
INSERT INTO server_versions(version) VALUES(3);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=4) AS preferences \gset
\if :preferences
\ir 080_preferences.sql
\ir 081_trading_guard.sql
INSERT INTO server_versions(version) VALUES(4);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=5) AS delivery_preferences \gset
\if :delivery_preferences
\ir 090_delivery_preferences.sql
INSERT INTO server_versions(version) VALUES(5);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=6) AS workspace_update \gset
\if :workspace_update
\ir 100_rule_prompt.sql
\ir 101_course.sql
\ir 102_automatic_orders.sql
INSERT INTO server_versions(version) VALUES(6);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=7) AS news_channel_update \gset
\if :news_channel_update
\ir 110_channel.sql
\ir 111_news.sql
INSERT INTO server_versions(version) VALUES(7);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=8) AS post_entities \gset
\if :post_entities
\ir 120_post_entities.sql
INSERT INTO server_versions(version) VALUES(8);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=9) AS chat_attachments \gset
\if :chat_attachments
\ir 130_chat_attachments.sql
INSERT INTO server_versions(version) VALUES(9);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=10) AS post_links \gset
\if :post_links
\ir 140_post_links.sql
INSERT INTO server_versions(version) VALUES(10);
\endif

SELECT NOT EXISTS(SELECT FROM server_versions WHERE version=11) AS studio_video \gset
\if :studio_video
\ir 150_studio_video.sql
INSERT INTO server_versions(version) VALUES(11);
\endif
COMMIT;
