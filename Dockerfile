# syntax=docker/dockerfile:1
# The upstream compiler targets Linux x86-64 with AVX2.
FROM ubuntu:24.04@sha256:2cdbdced2e493da98397988c0b9d4da21e8d4e4294a9bda51ee17d2df95e246a AS workspace
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN if [ "$(uname -m)" != x86_64 ] || ! grep -qw avx2 /proc/cpuinfo; then \
        echo "Build on a native x86-64 Linux CPU with AVX2" >&2; exit 1; \
    fi
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl diffutils file gawk git lld \
        musl-tools pkg-config python3 unzip xz-utils zip zstd \
    && rm -rf /var/lib/apt/lists/* \
    && test "$(id -u ubuntu)" = 1000 \
    && install -d -o ubuntu -g ubuntu /opt/rattle /home/ubuntu/.cache
# Fetch the Bazel version specified by this Rattle revision.
RUN curl -fsSL --retry 4 https://releases.bazel.build/9.3.1/release/bazel-9.3.1-linux-x86_64 -o /usr/local/bin/bazel \
    && echo '7f775b54bbec487efaf0f49ccda1d2ed02cd34f582edfdd6aeeec76e39ef585c  /usr/local/bin/bazel' | sha256sum -c - \
    && chmod 0755 /usr/local/bin/bazel
ENV HOME=/home/ubuntu RATTLE_HOME=/opt/rattle
USER ubuntu
WORKDIR /opt/rattle
ENV RATTLE_REV=3237c1496bb7566637d2bacf51c67d8c984d4e56
RUN git init -q \
    && git fetch --no-tags --depth=1 https://github.com/anthropics/rattle.git "$RATTLE_REV" \
    && git checkout --detach FETCH_HEAD \
    && test "$(git rev-parse HEAD)" = "$RATTLE_REV" \
    && test "$(cat rattle/.bazelversion)" = "9.3.1" \
    && test -s LICENSE && test -s NOTICE \
    && rm -rf .git && mkdir -p rattle/build

FROM workspace AS bootstrap
USER root
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        clang libssl-dev rsync time \
    && rm -rf /var/lib/apt/lists/*
USER ubuntu
ENV RUSTUP_HOME=/home/ubuntu/.rustup CARGO_HOME=/home/ubuntu/.cargo PATH="/home/ubuntu/.cargo/bin:${PATH}"
WORKDIR /opt/rattle/antt
RUN curl -fsSL --retry 4 https://static.rust-lang.org/rustup/archive/1.29.4/x86_64-unknown-linux-gnu/rustup-init -o /tmp/rustup-init \
    && echo 'dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13  /tmp/rustup-init' | sha256sum -c - \
    && chmod +x /tmp/rustup-init \
    && /tmp/rustup-init -y --no-modify-path --profile minimal --default-toolchain none \
    && rustup toolchain install nightly-2026-08-15 --profile minimal --component clippy,rustfmt --target x86_64-unknown-linux-musl
WORKDIR /opt/rattle/rattle
# Fail before the expensive bootstrap if upstream cannot assemble dependency notices.
# Upstream's notice helper discards Cargo.lock for each scratch manifest.
# Seed each with the AnTT lock so it can still resolve the yanked serde_core 1.0.229.
RUN sed 's|^  rm -f .*Cargo.lock"$|  install -m 644 Cargo.lock "$work/fetch"|' \
        bootstrap/notices.sh > bootstrap/notices-locked.sh \
    && bash bootstrap/notices-locked.sh \
    && test -s build/notices/README.md \
    && test -d build/notices/crates/serde_core-1.0.229
# bootstrap.sh compares the final two compiler builds byte for byte.
RUN ./bootstrap.sh && test -x build/rattle && test -x build/cargo/release/antt

FROM workspace AS toolchain
ARG SOURCE_REVISION=local
LABEL org.opencontainers.image.title="Rattle Toolchain" \
      org.opencontainers.image.description="Community Linux amd64 build of Rattle and AnTT for trusted research projects" \
      org.opencontainers.image.source="https://github.com/ngomes82/rattle-toolchain" \
      org.opencontainers.image.revision="${SOURCE_REVISION}" \
      org.opencontainers.image.version="0.1" \
      io.github.ngomes82.rattle.revision="${RATTLE_REV}"
COPY --from=bootstrap --chown=ubuntu:ubuntu /opt/rattle/rattle/build/notices/ /opt/rattle/rattle/build/notices/
COPY --from=bootstrap --chown=ubuntu:ubuntu /opt/rattle/rattle/build/rattle /opt/rattle/rattle/build/rattle
COPY --from=bootstrap /opt/rattle/rattle/build/cargo/release/antt /usr/local/bin/antt
COPY --chown=ubuntu:ubuntu example/ /opt/rattle/rattle/example/
COPY --chmod=755 scripts/check-antt scripts/check-toolchain /usr/local/bin/
ENV PATH="/opt/rattle/rattle/build:${PATH}"
WORKDIR /opt/rattle/rattle
RUN bazel --batch license > build/notices/bazel.txt && rm -rf /home/ubuntu/.cache/bazel
RUN sha256sum build/rattle /usr/local/bin/antt /usr/local/bin/bazel > /opt/rattle/binaries.sha256
CMD ["bash"]
