#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
project=atlas-server-test-$(python3 -c 'import secrets; print(secrets.token_hex(7))')
export ATLAS_SERVER_TAG="$project"
unset ATLAS_DB_PASSWORD
unset ATLAS_TELEGRAM_CODE_LOGIN
unset COMPOSE_PROFILES
dc() {
    docker compose --env-file /dev/null -p "$project" -f compose.yaml -f tests/server.compose.yaml "$@"
}
finish() {
    rc=$?
    if [ "$rc" -ne 0 ]; then
        dc ps -a
        dc logs --tail 10 api init migrate scheduler worker media trade-executor
    fi
    dc down --volumes --remove-orphans
}
trap finish EXIT
dc build api emulator
dc up --no-build --pull missing --wait --wait-timeout 90
if dc run --no-deps --rm migrate psql -X -d postgres -v ON_ERROR_STOP=1 -f /sql/apply.sql; then
    echo "Migration unexpectedly accepted another database" >&2
    exit 1
fi
dc run --no-deps --rm migrate
dc run --no-deps --rm checks python3 -B /checks/server_feed.py
dc run --no-deps --rm checks python3 -B /checks/server_chat_files.py
dc run --no-deps --rm checks
dc stop worker
dc exec -T db psql -X -U atlas -d atlas_server -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO chat(request_id,message,status,started_at) VALUES(gen_random_uuid(),'demo','running',now()-interval '11 minutes');
INSERT INTO notifications(kind,summary,target,delivery,attempted_at)
VALUES ('recovery','demo','recovery_1','sending',now()-interval '11 minutes');
SQL
dc start worker
dc run --no-deps --rm checks python3 -B /checks/server.py recovery
dc stop api worker scheduler media trade-executor
if dc logs api worker scheduler media trade-executor | grep -Eq 'ERROR: (Address|Leak)Sanitizer|runtime error:|atlas-fixture-only|Bearer '; then
    echo "Sanitizer error or credential in application logs" >&2
    exit 1
fi
sh tests/server_private.sh

# The regular demo and private tests must exercise the default login mode first.
# Reuse the isolated test database, with workers still stopped and no published ports.
dc -f tests/server.code.yaml up --no-build --pull never --no-deps --wait --wait-timeout 60 api fixture
dc -f tests/server.code.yaml run --no-deps --rm checks python3 -B /checks/server_code.py
dc -f tests/server.code.yaml stop api fixture
if dc logs api fixture | grep -Eq 'ERROR: (Address|Leak)Sanitizer|runtime error:|Bearer |код входа в Atlas'; then
    echo "Sanitizer error or login data in code test logs" >&2
    exit 1
fi
