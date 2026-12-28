-- Exact API IDs from https://tooken.club/models/. This lookup is independent
-- of billing. Only IDs returned by the connected account enter models.
CREATE TABLE tooken_catalog (
    model text PRIMARY KEY,
    capability text NOT NULL CHECK (capability IN ('text','image','audio','video')),
    display_name text NOT NULL
);

INSERT INTO tooken_catalog(model, capability, display_name) VALUES
    ('chirp-3-hd', 'audio', 'Chirp 3 HD'),
    ('eleven-flash-v2.5', 'audio', 'Eleven Flash v2.5'),
    ('grok-tts', 'audio', 'Grok TTS'),
    ('grok-voice', 'audio', 'Grok Voice'),
    ('grok-voice-tts-1.0', 'audio', 'Grok Voice TTS 1.0'),
    ('kokoro-82m', 'audio', 'Kokoro 82M'),
    ('grok-imagine-video-1.5-lite-480p', 'video', 'Grok Imagine Video 1.5 Lite'),
    ('grok-imagine-video-480p', 'video', 'Grok Imagine Video'),
    ('happywan-720p', 'video', 'HappyWan'),
    ('muse-video-2.0-720p', 'video', 'Muse Video 2.0'),
    ('seedance-2-mini-480p', 'video', 'Seedance 2 Mini'),
    ('veo-3.1-lite-720p', 'video', 'Veo 3.1 Lite'),
    ('gpt-image-2.5-sunburst', 'image', 'GPT Image 2.5 Sunburst'),
    ('gpt-image-2.5', 'image', 'GPT Image 2.5'),
    ('gpt-image-2', 'image', 'GPT Image 2'),
    ('gpt-6.3-astra', 'text', 'GPT-6.3 Astra'),
    ('gpt-6.2-sol', 'text', 'GPT-6.2 Sol'),
    ('gpt-6.1-terra', 'text', 'GPT-6.1 Terra'),
    ('gpt-6-luna', 'text', 'GPT-6 Luna'),
    ('claude-fable-5-2', 'text', 'Claude Fable 5.2'),
    ('claude-opus-5-6', 'text', 'Claude Opus 5.6'),
    ('claude-sonnet-5-6', 'text', 'Claude Sonnet 5.6'),
    ('claude-haiku-5-5', 'text', 'Claude Haiku 5.5'),
    ('deepseek-v4.1-flash-1214', 'text', 'DeepSeek V4.1 Flash 1214'),
    ('deepseek/deepseek-v4.1-flash-1214-uncensored', 'text', 'DeepSeek V4.1 Flash 1214 Uncensored'),
    ('deepseek-v4-pro', 'text', 'DeepSeek V4 Pro'),
    ('gemini-4-hydrogen', 'text', 'Gemini 4 Hydrogen'),
    ('glm-5.3', 'text', 'GLM 5.3'),
    ('glm-5.3-flash', 'text', 'GLM 5.3 Flash'),
    ('kimi-k3.1-pro', 'text', 'Kimi K3.1 Pro'),
    ('minimax-m3.1-flash-preview', 'text', 'MiniMax M3.1 Flash Preview'),
    ('qwen3.8-flash', 'text', 'Qwen 3.8 Flash'),
    ('gpt-6.2-astra', 'text', 'GPT-6.2 Astra'),
    ('gpt-6.1-sol', 'text', 'GPT-6.1 Sol'),
    ('gpt-6-astra', 'text', 'GPT-6 Astra'),
    ('gpt-6-sol', 'text', 'GPT-6 Sol'),
    ('gpt-5.6-terra', 'text', 'GPT-5.6 Terra'),
    ('claude-fable-5-1', 'text', 'Claude Fable 5.1'),
    ('claude-opus-5-5', 'text', 'Claude Opus 5.5'),
    ('claude-opus-5', 'text', 'Claude Opus 5'),
    ('claude-opus-4-5', 'text', 'Claude Opus 4.5'),
    ('claude-sonnet-5-5', 'text', 'Claude Sonnet 5.5'),
    ('claude-sonnet-5', 'text', 'Claude Sonnet 5'),
    ('deepseek-v4.1-flash-1017', 'text', 'DeepSeek V4.1 Flash 1017'),
    ('deepseek/deepseek-v4.1-flash-1017-uncensored', 'text', 'DeepSeek V4.1 Flash 1017 Uncensored'),
    ('gemini-4-argon', 'text', 'Gemini 4 Argon'),
    ('gemini-3.8-flash', 'text', 'Gemini 3.8 Flash');

ALTER TABLE models DROP CONSTRAINT models_capability_check,
    ADD CHECK (capability IN ('text','image','video','audio','unknown')),
    ADD UNIQUE (model, capability);

UPDATE models m SET capability=c.capability
FROM tooken_catalog c WHERE c.model=m.model AND m.capability='unknown';

CREATE FUNCTION text_model_tasks() RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY['chat','analysis','news','signal','post','studio','course']
$$;

CREATE FUNCTION task_capability(task text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE
        WHEN task = ANY(text_model_tasks()) THEN 'text'
        WHEN task IN ('image','audio','video') THEN task
    END
$$;

-- A concurrent catalog refresh must not leave a model assigned to a different
-- output type. Studio is the script writer, distinct from video generation.
ALTER TABLE assignments DROP CONSTRAINT assignments_task_check,
    DROP CONSTRAINT assignments_model_fkey,
    ADD COLUMN required_capability text GENERATED ALWAYS AS (task_capability(task)) STORED NOT NULL;
ALTER TABLE assignments ADD FOREIGN KEY (model, required_capability)
    REFERENCES models(model, capability) ON DELETE CASCADE;

CREATE OR REPLACE FUNCTION reserve_ai(p_task text,p_units integer,p_limit bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    selected text;
    attempt bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(41525802);
    SELECT model INTO selected FROM assignments WHERE task=p_task;
    IF selected IS NULL OR NOT EXISTS(SELECT FROM credentials WHERE name='tooken' AND available) OR
       (SELECT coalesce(sum(reserved),0) FROM ai_usage WHERE at>=current_date)+p_units>p_limit OR
       (SELECT count(*) FROM ai_usage WHERE status='running' AND at>now()-interval '10 minutes')>=3 THEN
        RETURN NULL;
    END IF;
    INSERT INTO ai_usage(task,model,status,reserved) VALUES(p_task,selected,'running',p_units)
      RETURNING id INTO attempt;
    RETURN jsonb_build_object('id',attempt::text,'model',selected);
END $$;
