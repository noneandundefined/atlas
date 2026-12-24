#!/bin/sh
set -eu
project="atlas-check-$(date +%s)-$$"
compose() {
    docker compose -p "$project" -f tests/compose.yaml "$@"
}
trap 'compose down' EXIT
compose up --build --abort-on-container-exit --exit-code-from check
