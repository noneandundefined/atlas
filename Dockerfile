FROM debian:trixie-slim AS tools
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential ca-certificates git pkg-config clang-format-19 python3 \
    libcurl4-openssl-dev libcjson-dev libpq-dev libnghttp2-dev zlib1g-dev libssl-dev \
    postgresql-client && rm -rf /var/lib/apt/lists/*
WORKDIR /atlas
RUN apt-get update && apt-get install -y --no-install-recommends libjansson-dev \
    && rm -rf /var/lib/apt/lists/*

FROM debian:trixie-slim AS emulator
RUN apt-get update && apt-get install -y --no-install-recommends python3 && rm -rf /var/lib/apt/lists/*
COPY deploy/emulator.py deploy/office_fixture.py deploy/channel_fixture.py deploy/market_fixture.py deploy/walt_fixture.py deploy/research_fixture.py /
COPY scripts/key.py /key.py
COPY scripts/provision.py /provision.py
RUN install -d -m 700 -o 65532 -g 65532 /vault /run/telegram /run/atlas-credentials /run/atlas-seal
USER 65532:65532
CMD ["python3", "-B", "/emulator.py"]

FROM tools AS voice
COPY scripts/install_voice.py /tmp/
RUN python3 /tmp/install_voice.py

FROM tools AS builder-base
COPY bootstrap.mk ./
RUN make -f bootstrap.mk bootstrap
RUN apt-get update && apt-get install -y --no-install-recommends libyaml-dev && rm -rf /var/lib/apt/lists/*
COPY deploy/media-packages.txt /tmp/packages
RUN apt-get update && xargs apt-get install -y --no-install-recommends espeak-ng </tmp/packages && rm -rf /var/lib/apt/lists/*

FROM builder-base AS media-tools
COPY --from=voice /opt/atlas-voice /opt/atlas-voice
FROM media-tools AS builder
COPY . .
RUN make build examples

FROM debian:trixie-slim AS runtime-base
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl libcurl4t64 libcjson1 libpq5 libnghttp2-14 zlib1g libssl3t64 libjansson4 libyaml-0-2 \
    && rm -rf /var/lib/apt/lists/*
COPY deploy/media-packages.txt /tmp/packages
RUN apt-get update && xargs apt-get install -y --no-install-recommends </tmp/packages && rm -rf /var/lib/apt/lists/*

FROM runtime-base AS runtime
COPY --from=builder /atlas/.deps/libchttpx/libchttpx.so /usr/local/lib/
RUN ldconfig
COPY --from=builder /atlas/build/gateway /atlas/build/worker /atlas/build/scheduler /atlas/build/trade-executor /atlas/build/telegram-poll /usr/local/bin/
WORKDIR /atlas
COPY --from=voice /opt/atlas-voice /opt/atlas-voice
COPY deploy/local-providers.json deploy/local-providers.json
COPY deploy/materials.json deploy/office.json deploy/
COPY scripts/materials.py scripts/comparisons.py scripts/layouts.py scripts/lessons.py scripts/media_sandbox.py scripts/feeds.py scripts/research.py scripts/
COPY --from=builder /atlas/build/modules/ build/modules/
COPY examples/policy.json examples/policy.json
RUN install -d -m 700 -o 65532 -g 65532 /vault
USER 65532:65532
CMD ["gateway"]
