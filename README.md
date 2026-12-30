<!-- SPDX-FileCopyrightText: 2026 VisorCraft LLC -->
<!-- SPDX-License-Identifier: GPL-3.0-only -->

# CaiShen - container image

This repository builds a ready-to-run container image for
[**CaiShen**](https://github.com/visorcraft/CaiShen), the local-first,
always-encrypted household financial ledger (`caishen host` behind a hardened
TLS `nginx-light` reverse proxy).

The `Dockerfile` is a two-stage build: it clones `visorcraft/CaiShen` (the
`CAISHEN_REF` build arg, pinned to `v1.10.0` by default), compiles the stripped
`caishen` release binary from Rust source, and copies it onto a slim Debian
runtime (`debian:trixie-slim`) running as unprivileged user `10001:10001`. The
encrypted MongrelDB book and encrypted backups live on mounted volumes so a
container can be recreated or upgraded without data loss.

## Quick start

```bash
# 1. Build the image from this repo
make build
# or: podman build --format docker -t caishen .
# or: docker build -t caishen .

# 2. Prepare directories, secrets, and a self-signed TLS certificate
mkdir -p secrets certs backups
chmod 700 secrets certs
chmod 750 backups

# Choose a strong book passphrase (>= 8 Unicode characters) and save it:
printf '%s' 'replace-with-your-passphrase' > secrets/passphrase
# Generate a random legacy bearer token (required for desktop/mobile RPC unless
# you use an allow_rpc entry in CAISHEN_TOKENS_FILE):
openssl rand -hex 32 > secrets/token
chmod 600 secrets/passphrase secrets/token

# Generate a self-signed EC TLS keypair (adjust SANs for your LAN/tailnet):
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -days 365 -subj "/CN=caishen.local" \
  -addext "subjectAltName=DNS:caishen.local,IP:127.0.0.1" \
  -keyout certs/server.key -out certs/server.crt
chmod 600 certs/server.key
chmod 644 certs/server.crt

# Ensure UID/GID 10001 can read secrets/certs and write backups:
# (on Docker/rootful Podman, chown -R 10001:10001 secrets certs backups)

# 3. Create a persistent book volume and run
podman volume create caishen-book
podman run -d --name caishen \
  --user 10001:10001 \
  --read-only \
  --cap-drop ALL \
  --security-opt no-new-privileges:true \
  -p 8443:8443 \
  --tmpfs /run/caishen:rw,noexec,nosuid,nodev,size=16m,mode=1777 \
  --tmpfs /var/lib/nginx:rw,noexec,nosuid,nodev,size=16m,mode=1777 \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=32m,mode=1777 \
  -e CAISHEN_PASSPHRASE_FILE=/run/secrets/passphrase \
  -e CAISHEN_TOKEN_FILE=/run/secrets/token \
  -e CAISHEN_TIME_ZONE=UTC \
  -v caishen-book:/data/book \
  -v ./backups:/data/backups \
  -v ./secrets:/run/secrets:ro \
  -v ./certs:/run/certs:ro \
  --restart unless-stopped \
  caishen
```

> With podman, build with `--format docker` (or `make build`) so the image's
> `HEALTHCHECK` is honored - podman's default OCI image format silently drops it.
> `docker build` always honors `HEALTHCHECK` and needs no flag.

> **Fail-closed secrets:** CaiShen never auto-generates a hidden book passphrase.
> If `CAISHEN_PASSPHRASE_FILE` / `CAISHEN_PASSPHRASE`, authentication secrets, or
> TLS certificate files are missing, empty, or oversized (`> 64 KiB`), the
> container exits nonzero before opening or creating `/data/book`.

## docker-compose

A hardened base compose file is included as [`docker-compose.yml`](docker-compose.yml):

```bash
docker compose up -d
# or: podman compose up -d
```

Optional turnkey TLS overlays are also included:

- [`compose.caddy.yaml`](compose.caddy.yaml) + [`Caddyfile`](Caddyfile) - automatic Let's Encrypt ACME HTTPS
- [`compose.tailscale.yaml`](compose.tailscale.yaml) + [`tailscale-serve.json`](tailscale-serve.json) - private Tailscale Serve (`*.ts.net`) and optional Funnel
- [`compose.cloudflared.yaml`](compose.cloudflared.yaml) - Cloudflare Tunnel with zero inbound ports

## Configuration

`caishen host` rejects CLI secret flags (`--passphrase`, `--token`,
`--oauth-admin-secret`). Pass all secrets via mounted files (`<= 64 KiB`, mode
`0600`) or environment variables. `entrypoint.sh` scrubs secret environment
variables from PID 1 immediately after spawning `caishen host`, and `caishen host`
clears them from its own environment on startup.

| Variable | Required | Default | Notes |
| -------- | -------- | ------- | ----- |
| `CAISHEN_PASSPHRASE_FILE` | Yes* | `/run/secrets/passphrase` | Path to book passphrase file (`<= 64 KiB`, min 8 Unicode chars). Preferred over `CAISHEN_PASSPHRASE`. |
| `CAISHEN_PASSPHRASE` | Yes* | none | Alternative raw env var (*one of `_FILE` or env required). Read once and cleared. |
| `CAISHEN_TOKEN_FILE` | Cond.* | `/run/secrets/token` | Legacy bearer token (`<= 64 KiB`). Full desktop/mobile `/api/v1/*` RPC and default MCP scopes. Optional if `CAISHEN_TOKENS_FILE` or OAuth is set. |
| `CAISHEN_TOKEN` | Cond.* | none | Alternative raw env var for legacy bearer token. Read once and cleared. |
| `CAISHEN_TOKENS_FILE` | No | none | Path to JSON array of SHA-256 hashed scoped tokens (`<= 64 KiB`). Hot-reloaded via `SIGHUP` (`docker kill -s HUP caishen`). Each entry supports optional `"allow_rpc": true` (default `false`) to grant `/api/v1/*` desktop/mobile RPC authority; leave `false` for MCP connector and auditor tokens. |
| `CAISHEN_BOOK_DIR` | No | `/data/book/ledger` | Encrypted `mongreldb-kit` book directory inside the `/data/book` volume (auto-created encrypted if absent/empty; opened and migrated if existing). Keeping the book in a subdirectory lets `mongreldb-kit` write its sibling `.mongreldb-*.lock` file inside `/data/book` under `--read-only` rootfs. |
| `CAISHEN_BACKUP_DIR` | No | `/data/backups` | Host backup root for `POST /api/v1/commands/backup`. |
| `CAISHEN_BIND` | No | `127.0.0.1:8080` | Internal loopback listen address. The binary refuses any non-`127.0.0.1` IP. |
| `CAISHEN_TIME_ZONE` | No | `UTC` | IANA time zone for civil dates (`YYYY-MM-DD`), staleness, and reminders (e.g. `America/Chicago`). |
| `CAISHEN_MCP_DEFAULT_SCOPES` | No | `ledger:read,ledger:write` | CSV default MCP scopes for the legacy token. Opt-in scopes: `ledger:delete`, `ledger:secrets`, `ledger:admin`. |
| `CAISHEN_ALLOWED_ORIGINS` | No | loopback only | CSV exact `Origin` allowlist for browser/remote MCP CORS (`403` on mismatch; absent `Origin` always allowed). |
| `CAISHEN_SESSION_TTL_SECS` | No | `1800` | MCP Streamable HTTP session idle TTL in seconds. |
| `CAISHEN_OAUTH_ISSUER` | No | none | Public HTTPS issuer URL for OAuth 2.1 + PKCE. Requires `CAISHEN_OAUTH_ADMIN_SECRET_FILE`. OAuth tokens never receive `/api/v1/*` RPC access. |
| `CAISHEN_OAUTH_ADMIN_SECRET_FILE` | No | none | Admin consent secret file (`<= 64 KiB`) for `/oauth/authorize`. Never reuse the book passphrase. |
| `CAISHEN_OAUTH_TOKEN_TTL_SECS` | No | `3600` | OAuth 2.1 access token lifetime in seconds (bounded to `60..=86400`). |
| `CAISHEN_TRUST_PROXY_HEADERS` | No | `none` | Client-IP header trust policy for rate limiting (`none`, `x-real-ip`, or `x-forwarded-for`). Leave `none` unless an authoritative trusted proxy strips and rewrites forwarding headers. |
| `CAISHEN_BOOKS_CONFIG` | No | none | JSON array file (`<= 64 KiB`) defining multi-book aliases mounted at `/books/{alias}/mcp`. |
| `CAISHEN_READY_TIMEOUT_TENTHS` | No | `300` | Startup health readiness timeout in tenths of a second (`300` = 30s). |

### Desktop and mobile TLS verification (`trust_public_roots`)

CaiShen desktop and mobile clients default to pinned certificate mode (a PEM
bundle or DER certificate):

- **Mode 1 (self-signed nginx TLS)**: pin `./certs/server.crt` directly on the
  desktop or mobile connection form.
- **Mode 2 (Caddy Let's Encrypt)**, **Mode 3 (Tailscale `*.ts.net`)**, and
  **Mode 4 (Cloudflare Tunnel)**: these present a publicly trusted certificate.
  Opt in to public-CA WebPKI roots (`trust_public_roots`) on the desktop or
  mobile connection form (or pin the CA root PEM).

### Volumes

| Container path | Purpose |
| -------------- | ------- |
| `/data/book` | Encrypted MongrelDB book directory. **Mount as a named volume or host bind to persist data across upgrades.** |
| `/data/backups` | Encrypted backup snapshot destination for `POST /api/v1/commands/backup`. |
| `/run/secrets` | Read-only mount for `passphrase`, `token`, optional `tokens.json`, and optional OAuth admin secret (never back up inside `/data/book`). |
| `/run/certs` | Read-only mount for `server.crt` (`0644`) and `server.key` (`0600`). |

### Ports

| Port | Purpose |
| ---- | ------- |
| `8443` | Hardened TLS 1.2/1.3 `nginx-light` proxy fronting `/api/v1/*`, `/mcp`, `/books/{alias}/mcp`, `/oauth/*`, and `/.well-known/*`. Plaintext HTTP receives an immediate HTTP `400`. |

## TLS deployment modes

1. **Mode 1 - Direct self-signed TLS (`docker-compose.yml`)**: exposes
   `${CAISHEN_PUBLISH_ADDR:-0.0.0.0}:8443:8443` for LAN or VPN/Tailscale access.
   Pin `certs/server.crt` on desktop/mobile clients.
2. **Mode 2 - Caddy Let's Encrypt ACME (`compose.caddy.yaml`)**: terminates
   public HTTPS on `:80`/`:443` and forwards over pinned TLS to `https://caishen:8443`.
   ```bash
   CAISHEN_PUBLISH_ADDR=127.0.0.1 CAISHEN_DOMAIN=ledger.example.com \
     docker compose -f docker-compose.yml -f compose.caddy.yaml up -d
   ```
3. **Mode 3 - Tailscale Serve / optional Funnel (`compose.tailscale.yaml`)**:
   shares the `caishen` network namespace (`TS_USERSPACE=true`, zero `NET_ADMIN`)
   and terminates `*.ts.net` HTTPS directly to `127.0.0.1:8080`. `AllowFunnel`
   defaults to `false`.
   ```bash
   CAISHEN_PUBLISH_ADDR=127.0.0.1 \
     docker compose -f docker-compose.yml -f compose.tailscale.yaml up -d
   ```
4. **Mode 4 - Cloudflare Tunnel (`compose.cloudflared.yaml`)**: outbound-only
   tunnel with zero open inbound router ports, pinning `certs/server.crt` to
   `https://caishen:8443`.
   ```bash
   CAISHEN_PUBLISH_ADDR=127.0.0.1 \
     docker compose -f docker-compose.yml -f compose.cloudflared.yaml up -d
   ```

In Modes 2, 3, and 4, keep `CAISHEN_PUBLISH_ADDR=127.0.0.1` and block inbound
WAN traffic to port `8443` in your host firewall.

## Building a specific release

The `CAISHEN_REF` build arg selects the git ref (branch, tag, or commit) of
`visorcraft/CaiShen` to build:

```bash
# Default build (CaiShen v1.10.0, the release this image tracks)
make build
# or: podman build --format docker -t caishen .
# or: make build-docker

# Override with a different ref (branch, tag, or commit)
make build TAG=edge REF=master
# or: podman build --format docker --build-arg CAISHEN_REF=master -t caishen:edge .
```

`RUST_VERSION` (default `1`) selects the `docker.io/library/rust:${RUST_VERSION}-trixie`
toolchain for the build stage. CaiShen requires Rust >= 1.95.

## Upgrading

The encrypted book lives on `/data/book`, so upgrades are safe when stopped
cleanly:

1. **Always back up `/data/book` while the container is stopped** (never
   hot-copy a live book directory; or trigger `POST /api/v1/commands/backup`
   before stopping).
2. Build or pull the new image, then recreate the container with the same
   `/data/book`, `/data/backups`, `/run/secrets`, and `/run/certs` mounts:

```bash
make build TAG=v1.10.0
podman stop caishen
podman rm caishen
# Recreate with the same volumes and secrets (or: docker compose up -d)
```

`caishen host` applies checksummed schema migrations automatically on startup
before accepting requests.

## Architecture

The **build** stage uses `docker.io/library/rust:1-trixie`, clones
`visorcraft/CaiShen` at `CAISHEN_REF`, and compiles the stripped `caishen`
binary (`CARGO_PROFILE_RELEASE_STRIP=symbols`) with BuildKit Cargo cache mounts.
The **runtime** stage uses `docker.io/library/debian:trixie-slim` with only
`nginx-light` and `ca-certificates`, running as UID/GID `10001:10001`.
`entrypoint.sh` validates fail-closed secrets and TLS files, launches
`caishen host` on `127.0.0.1:8080`, scrubs secret environment variables from
PID 1, waits for `/api/v1/health`, starts `nginx` on `0.0.0.0:8443`, forwards
`SIGHUP` to `caishen host` for zero-downtime `CAISHEN_TOKENS_FILE` reload, and
supervises both processes. The image carries a `HEALTHCHECK` verifying nginx PID
liveness, `:8443` TCP accept, and loopback `/api/v1/health` HTTP `200` (build
with `--format docker` / `make build` so podman keeps it).

## Support

- CaiShen application: [visorcraft/CaiShen](https://github.com/visorcraft/CaiShen)
- Container docs in upstream repo: [container/README.md](https://github.com/visorcraft/CaiShen/blob/master/container/README.md)
- License: CaiShen is GPL-3.0-only. See [`LICENSE`](LICENSE).
