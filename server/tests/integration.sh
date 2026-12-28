#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
project="atlas-check-$(date +%s)-$$"
compose() {
    docker compose --env-file /dev/null -p "$project" -f tests/compose.yaml "$@"
}
trap 'compose down' EXIT
compose up --build --abort-on-container-exit --exit-code-from check
