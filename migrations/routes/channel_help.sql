-- Compatible with the v56 worker, which already handles /channel help.
-- Match the whole question. A draft about setting up a channel is still a draft.
CREATE OR REPLACE FUNCTION channel_help_request(input text) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text;
    channel text := '(?:(?:мой|свой) )?(?:(?:тг|телеграм|телеграмм|tg|telegram)[ -]?)?канал';
    connect text := '(?:подключить|привязать|добавить|настроить)';
BEGIN
    IF input='/channel help' THEN
        RETURN true;
    END IF;
    IF length(input)>240 OR input ~ '[[:cntrl:]]' THEN
        RETURN false;
    END IF;

    line := regexp_replace(owner_lower(btrim(replace(input,chr(160),' '),' .?!')),' +',' ','g');
    line := regexp_replace(line,'^(?:(?:привет|атлас|бот|пожалуйста|скажи|расскажи|подскажи|объясни|можешь),? )+','');
    line := regexp_replace(line,'(,? пожалуйста)?[.!?]*$','');
    line := regexp_replace(line,' (?:к (?:тебе|боту|атласу)|в (?:боте|телеграме|тг|telegram)|для публикаций)$','');

    RETURN line ~ ('^(?:как (?:мне |можно )?|хочу )?(?:'||
        connect||' '||channel||'|'||channel||' '||connect||')$')
        OR line ~ ('^(?:подключи|привяжи|добавь|настрой) (?:мне )?'||channel||'$')
        OR line ~ ('^'||channel||' как '||connect||'$');
END $$;

CREATE OR REPLACE FUNCTION chat_action(input text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN input NOT LIKE '/%' AND channel_help_request(input) THEN '/channel help'
                ELSE COALESCE(walt_chat_action(input),chat_before_walt_controls(input)) END
$$;
