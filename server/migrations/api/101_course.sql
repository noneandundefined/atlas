-- Recognise the six unmodified bundled lessons from the previous release.
-- Fingerprints cover UTF-8 title, body and source separated by LF. The server
-- keeps the old records even when an expanded print edition is requested.
CREATE FUNCTION course_expandable(c courses) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT coalesce(
        NOT (c.metadata ? 'edition') AND c.metadata->'reviewed'='true'::jsonb
        AND jsonb_array_length(c.sources)=1
        AND c.body=(
            SELECT string_agg((s->>'heading') || E'\n' || (s->>'text'), E'\n\n' ORDER BY n)
            FROM jsonb_array_elements(c.metadata->'sections') WITH ORDINALITY AS sections(s,n)
        )
        AND encode(sha256(convert_to(c.title || E'\n' || c.body || E'\n' || (c.sources->>0),'UTF8')),'hex') =
            CASE c.metadata->>'number'
                WHEN '1' THEN '8a56d53fbcd1800685a302407d005b64d943cd35ef5a9eb473a794cad578fe5a'
                WHEN '2' THEN 'f9da2df4b9913eb21421e4bf6212ddd9488bf824b98a767b38878e9ffdc6ce29'
                WHEN '3' THEN '108319b4b2bf0e006646d2e1e05f1336ed8b506a37811efddb780a37f8c2948d'
                WHEN '4' THEN 'f35ba57630dde28586f2d9d91e4a8ae08e6b7ad3ab9b113018274cd5322ea26e'
                WHEN '5' THEN 'e485af1eefbf95361bd8cfeb07eaf0ae8b7b5a94963bdaf557a3cd05516d1084'
                WHEN '6' THEN '65c51c85a04f75097c1f4541349801cfb8e81c183fd176a725afeb2fc133b0aa'
            END,
        false
    )
$$;

CREATE FUNCTION course_reprint(lesson_no bigint) RETURNS jsonb LANGUAGE sql AS $$
    INSERT INTO media_jobs AS j(request_key,kind,spec)
    SELECT 'edition:2:' || c.artifact::text, 'course',
           jsonb_build_object('reprint',c.artifact,'expand',course_expandable(c))
    FROM courses c WHERE c.id=lesson_no AND NOT (c.metadata ? 'edition')
    ON CONFLICT(request_key) DO UPDATE SET
        state=CASE WHEN j.state IN ('failed','cancelled') THEN 'queued' ELSE j.state END,
        attempt=CASE WHEN j.state IN ('failed','cancelled') THEN 0 ELSE j.attempt END
    RETURNING jsonb_build_object('state',state)
$$;
