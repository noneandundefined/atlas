FROM debian:trixie-slim AS engine
RUN apt-get update && apt-get install -y --no-install-recommends \
    nodejs npm chromium-headless-shell fonts-dejavu-core ca-certificates ffmpeg python3 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /atlas/scripts/studio/remotion
COPY scripts/studio/remotion/package*.json ./
RUN npm ci --no-audit --no-fund --ignore-scripts

FROM engine AS render
WORKDIR /atlas
COPY scripts/studio/ scripts/studio/
COPY examples/studio/ examples/studio/
RUN cd scripts/studio/remotion && node bundle.mjs
ENV HOME=/tmp
USER 65532:65532
ENTRYPOINT ["python3", "-B", "-m", "scripts.studio.remotion.export"]
