#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export ATLAS_TEST_TAG=studio-local
project="atlas-studio-test-$(date +%s)-$$"
compose() {
    docker compose --env-file /dev/null -p "$project" -f tests/compose.yaml "$@"
}
trap 'compose down' EXIT
compose build emulator check
compose up -d --wait db emulator
compose run --no-deps --rm -T check sh -ec '
    (cd migrations/telegram && sed "/103_video_transport.sql/,$ d" apply.sql | psql -Xq -v ON_ERROR_STOP=1)
    make -s migrate
    make -s migrate
    psql -Xq -v ON_ERROR_STOP=1 -f tests/studio_metrics.sql
    psql -Xq -v ON_ERROR_STOP=1 -f tests/studio_settings.sql
    psql -Xq -v ON_ERROR_STOP=1 -f tests/studio_sources.sql
    psql -Xq -v ON_ERROR_STOP=1 -f tests/studio_explainer.sql
    python3 -Bu tests/studio_transport.py
    python3 -Bu tests/studio_chat.py
    PYTHONPATH=scripts python3 -B tests/studio_archive_test.py --database
'
