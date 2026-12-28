BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=94) AS installed \gset
\if :installed
\else

-- A caption prepared by the scheduler may use Atlas formatting. Captions
-- inherited from legacy news feeds and previously sealed releases remain
-- literal. Determine the format before the public payload is sealed.
CREATE FUNCTION daily_caption_format() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    binding_style jsonb;
    n news_observations;
    heading text;
    body_text text;
    syntax constant text := '*_~#>[]'||chr(96)||chr(92);
BEGIN
    IF NEW.origin<>'daily' OR NEW.send_format IS NOT NULL OR NEW.note IS NOT NULL THEN
        RETURN NEW;
    END IF;
    IF NEW.version>1 THEN
        IF EXISTS (SELECT FROM post_versions previous
            WHERE previous.root_id=NEW.root_id AND previous.version=NEW.version-1 AND previous.send_format='caption'
              AND previous.body=NEW.body AND previous.observation_id=NEW.observation_id) THEN
            NEW.send_format := 'caption';
        END IF;
        RETURN NEW;
    END IF;

    SELECT channel_style_profile(c.space_id) INTO binding_style
      FROM channel_policies c JOIN channel_bindings b USING(space_id,channel_id)
      JOIN jobs j ON j.id=NEW.id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE (c.space_id,c.channel_id)=(NEW.space_id,NEW.channel_id) AND c.mode<>'auto' AND b.bound_by<j.id
        AND u.memory_id=c.space_id AND u.event->>'kind'='edition';
    IF binding_style IS NULL THEN
        RETURN NEW;
    END IF;
    SELECT * INTO n FROM news_observations
      WHERE id=NEW.observation_id AND job_id=NEW.id AND space_id=NEW.space_id
        AND NOT recheck AND kind IN ('api','rss','search');
    IF NOT FOUND OR translate(n.fact,syntax,'')<>n.fact OR translate(n.title,syntax,'')<>n.title THEN
        RETURN NEW;
    END IF;
    heading := CASE WHEN binding_style->>'heading'='market' THEN '**Важное на рынке**'
                    WHEN binding_style->>'heading'='topic' AND n.title<>n.fact THEN n.title END;
    body_text := COALESCE(heading||CASE WHEN binding_style->>'paragraphs'='separate' THEN E'\n\n' ELSE E'\n' END,'')||
                 CASE WHEN binding_style->>'emphasis'='selective' THEN '**'||n.fact||'**' ELSE n.fact END;
    IF NEW.body=body_text AND strpos(body_text,'**')>0 THEN
        NEW.send_format := 'caption';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER edition_caption_before_projection BEFORE INSERT ON post_versions
    FOR EACH ROW EXECUTE FUNCTION daily_caption_format();

-- A text-only request is an instruction about this draft's presentation.
-- Recover it from the validated owner turn, never from the generated copy.
CREATE FUNCTION author_text_edition_format() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.origin='manual' AND NEW.send_format='caption' AND EXISTS (
        SELECT FROM news_observations n JOIN dialogue_posts d ON d.job_id=-n.source_id AND d.space_id=n.space_id
          JOIN memory_turns t ON t.job_id=d.job_id AND t.space_id=d.space_id
          JOIN jobs j ON j.id=d.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          JOIN memory_spaces m ON (m.id,m.generation)=(u.memory_id,u.memory_generation)
        WHERE n.id=NEW.observation_id AND n.kind='dialogue' AND n.space_id=NEW.space_id AND m.id=d.space_id
          AND u.update_id>0 AND u.event->>'assistant_action' IN ('draft','photo_post') AND t.expires_at>now()
          AND owner_lower(t.question) ~ '(^|[^а-яa-z])(без[[:space:]]+(фото(графи[ий])?|картин(ки|ок)|облож(ки|ек)|изображени[яй]|иллюстраци[ий])|только[[:space:]]+текст(ом)?)([^а-яa-z]|$)') THEN
        NEW.send_format := 'article';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER author_text_before_projection BEFORE INSERT ON post_versions
    FOR EACH ROW EXECUTE FUNCTION author_text_edition_format();

ALTER FUNCTION post_preview(post_versions,boolean) RENAME TO preview_before_daily_caption;
CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    preview jsonb := preview_before_daily_caption(v,can_approve);
BEGIN
    IF v.origin='manual' AND v.send_format='article' THEN
        preview := jsonb_set(preview,'{text}',to_jsonb(regexp_replace(preview->>'text',
            '^Текст без фото · -[0-9]+ · ','Текст без фото · канал проекта · ')));
    END IF;
    RETURN preview;
END $$;

ALTER FUNCTION project_post(post_versions) RENAME TO project_before_daily_caption;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    payload jsonb;
BEGIN
    IF v.origin<>'daily' OR v.send_format IS DISTINCT FROM 'caption' THEN
        RETURN project_before_daily_caption(v);
    END IF;
    IF NOT EXISTS (SELECT FROM news_observations n WHERE n.id=v.observation_id
        AND n.space_id=v.space_id AND NOT n.recheck AND n.kind IN ('api','rss','search')) THEN
        RETURN NULL;
    END IF;
    payload := project_before_articles(v);
    RETURN payload||'{"format":"caption"}';
END $$;

INSERT INTO atlas_migrations(version) VALUES(94);
\endif
COMMIT;
