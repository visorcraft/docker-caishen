# syntax=docker/dockerfile:1
# SPDX-FileCopyrightText: 2026 VisorCraft LLC
# SPDX-License-Identifier: GPL-3.0-only
#
# CaiShen container image (`caishen host` behind a hardened TLS nginx proxy).
#
# Contains NO book data, NO passphrase, NO bearer token, and NO TLS keys.
# Compatible with both Podman and Docker.
#
# Build args:
#   CAISHEN_REF   git ref (branch, tag, or commit) of visorcraft/CaiShen.
#                 Default "v1.11.0" (the CaiShen release this image tracks).
#   RUST_VERSION  Rust toolchain version for the build stage. Default "1"
#                 (selects docker.io/library/rust:1-trixie; CaiShen requires
#                 Rust >= 1.95).
#
# Build (use the docker image format so the HEALTHCHECK is honored; podman's
# default OCI format drops it):
#   make build                              # or:
#   podman build --format docker -t caishen .
#   docker build -t caishen .
#
# Build a different ref:
#   make build TAG=edge REF=master          # or:
#   podman build --format docker --build-arg CAISHEN_REF=master -t caishen:edge .
#
# See README.md for docker-compose, TLS modes, secrets, and full configuration.

ARG RUST_VERSION=1
ARG CAISHEN_REF=v1.11.0

# ---- build stage: clone CaiShen and compile the stripped host binary --------
FROM docker.io/library/rust:${RUST_VERSION}-trixie AS build
ARG CAISHEN_REF

WORKDIR /src
RUN git clone --depth 1 --branch "${CAISHEN_REF}" https://github.com/visorcraft/CaiShen.git /src/caishen

WORKDIR /src/caishen
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,target=/src/caishen/target,sharing=locked \
    CARGO_PROFILE_RELEASE_STRIP=symbols cargo build --release -p caishen-host --bin caishen \
    && install -Dm755 /src/caishen/target/release/caishen /out/caishen

# ---- runtime stage: slim Debian image with nginx-light + caishen host -------
FROM docker.io/library/debian:trixie-slim AS runtime
LABEL org.opencontainers.image.title="CaiShen" \
      org.opencontainers.image.source="https://github.com/visorcraft/CaiShen" \
      org.opencontainers.image.licenses="GPL-3.0-only"

RUN groupadd --gid 10001 caishen \
    && useradd --uid 10001 --gid 10001 --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin caishen \
    && apt-get update \
    && apt-get install -y --no-install-recommends nginx-light ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /data/book /data/backups /run/secrets /run/certs /etc/caishen /run/caishen /var/log/nginx /var/lib/nginx \
    && chown -R 10001:10001 /data/book /data/backups /run/caishen /var/log/nginx /var/lib/nginx \
    && chmod 750 /data/book /data/backups /run/caishen

COPY --from=build /out/caishen /usr/local/bin/caishen
COPY nginx.conf /etc/caishen/nginx.conf
COPY entrypoint.sh /usr/local/bin/entrypoint.sh

RUN chmod 755 /usr/local/bin/caishen /usr/local/bin/entrypoint.sh \
    && chmod 644 /etc/caishen/nginx.conf

ENV CAISHEN_BOOK_DIR=/data/book/ledger \
    CAISHEN_BACKUP_DIR=/data/backups \
    CAISHEN_BIND=127.0.0.1:8080 \
    CAISHEN_TIME_ZONE=UTC

# Run both caishen host and nginx as dedicated unprivileged user `caishen` (UID/GID 10001).
USER 10001:10001

VOLUME ["/data/book", "/data/backups"]

# Only the TLS proxy port is exposed; caishen host itself listens strictly on 127.0.0.1:8080.
EXPOSE 8443

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD ["bash", "-c", "[ -r /run/caishen/nginx.pid ] && read -r pid </run/caishen/nginx.pid && kill -0 \"$pid\" && exec 4<>/dev/tcp/127.0.0.1/8443 && exec 4>&- 4<&- && exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /api/v1/health HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n' >&3 && IFS= read -r line <&3 && exec 3>&- 3<&- && case \"$line\" in 'HTTP/1.'*' 200 '*) exit 0;; *) exit 1;; esac"]

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
