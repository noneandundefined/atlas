FROM debian:trixie-slim AS engine
RUN apt-get update && apt-get install -y --no-install-recommends \
    blender ffmpeg fonts-dejavu-core python3 python3-pil python3-numpy \
    && rm -rf /var/lib/apt/lists/*

FROM engine AS render
WORKDIR /atlas
COPY scripts/studio/ scripts/studio/
COPY examples/studio/ examples/studio/
ENV HOME=/tmp OPENBLAS_NUM_THREADS=1
USER 65532:65532
ENTRYPOINT ["python3", "-B", "-m", "scripts.studio.blender.export"]
