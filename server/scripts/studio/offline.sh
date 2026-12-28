#!/bin/sh
set -eu
mkdir -p build/studio
case "$1" in
    studio-acceptance) set -- python3 -B -m studio.cli all ;;
    studio-doctor|test-studio|test-studio-diversity|studio-demo) set -- make "$1" ;;
    *) exit 2 ;;
esac
docker run --rm --network none -v "$PWD/build/studio:/atlas/build/studio" \
    -e OPENBLAS_NUM_THREADS=1 -e PYTHONPATH=scripts -e STUDIO_NATIVE=1 atlas-check:studio-offline "$@"
