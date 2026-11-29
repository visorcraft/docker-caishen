#!/bin/bash
# SPDX-FileCopyrightText: 2026 VisorCraft LLC
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

CAISHEN_HOST_BIN="${CAISHEN_HOST_BIN:-/usr/local/bin/caishen}"
CAISHEN_NGINX_BIN="${CAISHEN_NGINX_BIN:-nginx}"
CAISHEN_NGINX_CONF="${CAISHEN_NGINX_CONF:-/etc/caishen/nginx.conf}"
CAISHEN_TLS_CERT_FILE="${CAISHEN_TLS_CERT_FILE:-/run/certs/server.crt}"
CAISHEN_TLS_KEY_FILE="${CAISHEN_TLS_KEY_FILE:-/run/certs/server.key}"
CAISHEN_BIND="${CAISHEN_BIND:-127.0.0.1:8080}"
CAISHEN_READY_TIMEOUT_TENTHS="${CAISHEN_READY_TIMEOUT_TENTHS:-300}"

if ! [[ "$CAISHEN_BIND" =~ ^127\.0\.0\.1:0*([1-9][0-9]{0,4})$ ]] || (( BASH_REMATCH[1] > 65535 )); then
    echo "caishen entrypoint error: expected CAISHEN_BIND on 127.0.0.1 with port 1..65535" >&2
    exit 1
fi
HOST_PORT="${BASH_REMATCH[1]}"
CAISHEN_BIND="127.0.0.1:$HOST_PORT"

check_secret_file() (
    file_var="$1"
    label="$2"
    file_path="${!file_var}"
    if [ ! -f "$file_path" ] || [ ! -r "$file_path" ]; then
        echo "caishen entrypoint error: unreadable or non-regular $file_var ($label)" >&2
        exit 1
    fi
    byte_len="$(head -c 65537 < "$file_path" | wc -c)"
    if [ "$byte_len" -gt 65536 ]; then
        echo "caishen entrypoint error: $file_var ($label) exceeds maximum secret file size of 65536 bytes" >&2
        exit 1
    fi
    cleaned="$(head -c 65536 < "$file_path" | tr -d '\r\n[:space:]')"
    if [ -z "$cleaned" ]; then
        echo "caishen entrypoint error: empty $file_var ($label)" >&2
        exit 1
    fi
)

check_secret() (
    file_var="$1"
    env_var="$2"
    label="$3"
    file_path="${!file_var:-}"
    env_val="${!env_var:-}"

    if [ -n "$file_path" ]; then
        check_secret_file "$file_var" "$label"
        exit
    fi

    cleaned="$(printf '%s' "$env_val" | tr -d '\r\n[:space:]')"
    if [ -z "$cleaned" ]; then
        echo "caishen entrypoint error: missing or empty $label (set $file_var or $env_var)" >&2
        exit 1
    fi
)

probe_host_health() {
    local status_line=""
    exec 3<>/dev/tcp/127.0.0.1/"$HOST_PORT" || return 1
    printf 'GET /api/v1/health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n' >&3 || {
        exec 3>&- 3<&-
        return 1
    }
    IFS= read -r status_line <&3 || true
    exec 3>&- 3<&-
    case "$status_line" in
        "HTTP/1."*" 200 "*) return 0 ;;
        *) return 1 ;;
    esac
}

check_secret CAISHEN_PASSPHRASE_FILE CAISHEN_PASSPHRASE passphrase
for var in CAISHEN_TOKEN_FILE CAISHEN_TOKEN CAISHEN_TOKENS_FILE CAISHEN_OAUTH_ISSUER CAISHEN_OAUTH_ADMIN_SECRET_FILE; do
    if ! [[ "${!var:-}" =~ [^[:space:]] ]]; then
        unset "$var"
    fi
done

if [[ -n ${CAISHEN_TOKEN_FILE:-} || -n ${CAISHEN_TOKEN:-} ]]; then
    check_secret CAISHEN_TOKEN_FILE CAISHEN_TOKEN token
fi
if [[ -n ${CAISHEN_TOKENS_FILE:-} ]]; then
    check_secret_file CAISHEN_TOKENS_FILE tokens
fi
if [[ -n ${CAISHEN_OAUTH_ISSUER:-} || -n ${CAISHEN_OAUTH_ADMIN_SECRET_FILE:-} ]]; then
    if [[ -z ${CAISHEN_OAUTH_ISSUER:-} || -z ${CAISHEN_OAUTH_ADMIN_SECRET_FILE:-} ]]; then
        echo "caishen entrypoint error: OAuth requires both CAISHEN_OAUTH_ISSUER and CAISHEN_OAUTH_ADMIN_SECRET_FILE" >&2
        exit 1
    fi
    check_secret_file CAISHEN_OAUTH_ADMIN_SECRET_FILE "OAuth admin secret"
elif [[ -z ${CAISHEN_TOKEN_FILE:-} && -z ${CAISHEN_TOKEN:-} && -z ${CAISHEN_TOKENS_FILE:-} ]]; then
    echo "caishen entrypoint error: configure a legacy token, tokens file, or OAuth" >&2
    exit 1
fi

if [[ ! -f $CAISHEN_TLS_CERT_FILE || ! -r $CAISHEN_TLS_CERT_FILE || ! -f $CAISHEN_TLS_KEY_FILE || ! -r $CAISHEN_TLS_KEY_FILE ]]; then
    echo "caishen entrypoint error: missing or unreadable TLS certificate/key" >&2
    exit 1
fi

HOST_PID=""
NGINX_PID=""
CLEANED_UP=0
STOPPING=0

cleanup() {
    if [ "$CLEANED_UP" -eq 1 ]; then
        return 0
    fi
    CLEANED_UP=1
    if [ -n "$NGINX_PID" ]; then
        kill -TERM "$NGINX_PID" 2>/dev/null || true
    fi
    if [ -n "$HOST_PID" ]; then
        kill -TERM "$HOST_PID" 2>/dev/null || true
    fi
    if [ -n "$NGINX_PID" ]; then
        wait "$NGINX_PID" 2>/dev/null || true
    fi
    if [ -n "$HOST_PID" ]; then
        wait "$HOST_PID" 2>/dev/null || true
    fi
}

on_signal() {
    STOPPING=1
    cleanup
    exit 0
}

on_hup() {
    if [ -n "$HOST_PID" ] && kill -0 "$HOST_PID" 2>/dev/null; then
        kill -HUP "$HOST_PID" 2>/dev/null || true
    fi
}

trap on_hup HUP
trap on_signal INT TERM
trap cleanup EXIT

# Launch caishen host on loopback only; secrets are passed only via file/env, never CLI args.
"$CAISHEN_HOST_BIN" host \
    --book-dir "${CAISHEN_BOOK_DIR:-/data/book/ledger}" \
    --backup-dir "${CAISHEN_BACKUP_DIR:-/data/backups}" \
    --bind "$CAISHEN_BIND" \
    --time-zone "${CAISHEN_TIME_ZONE:-UTC}" &
HOST_PID="$!"

# Immediately remove secret env vars from PID 1 BEFORE waiting or launching nginx so
# neither PID 1 nor nginx retains CAISHEN_PASSPHRASE or CAISHEN_TOKEN.
unset CAISHEN_PASSPHRASE CAISHEN_TOKEN CAISHEN_PASSPHRASE_FILE CAISHEN_TOKEN_FILE CAISHEN_TOKENS_FILE CAISHEN_OAUTH_ADMIN_SECRET_FILE CAISHEN_OAUTH_ADMIN_SECRET

# Wait briefly for caishen host to finish migrations and pass /api/v1/health on 127.0.0.1:8080,
# exiting nonzero immediately on startup error or readiness timeout.
READY=0
i=0
while [ "$i" -lt "$CAISHEN_READY_TIMEOUT_TENTHS" ]; do
    if ! kill -0 "$HOST_PID" 2>/dev/null; then
        STATUS=0
        wait "$HOST_PID" || STATUS=$?
        if [ "$STATUS" -eq 0 ]; then
            STATUS=1
        fi
        exit "$STATUS"
    fi
    if probe_host_health 2>/dev/null; then
        READY=1
        break
    fi
    sleep 0.1 || true
    i=$((i + 1))
done

if [ "$READY" -ne 1 ]; then
    echo "caishen entrypoint error: caishen host did not pass /api/v1/health on $CAISHEN_BIND before timeout" >&2
    exit 1
fi

if ! kill -0 "$HOST_PID" 2>/dev/null; then
    STATUS=0
    wait "$HOST_PID" || STATUS=$?
    if [ "$STATUS" -eq 0 ]; then
        STATUS=1
    fi
    exit "$STATUS"
fi

# Validate nginx configuration and TLS files before launching the proxy.
"$CAISHEN_NGINX_BIN" -t -c "$CAISHEN_NGINX_CONF" -e /dev/stderr

"$CAISHEN_NGINX_BIN" -c "$CAISHEN_NGINX_CONF" -e /dev/stderr -g "daemon off;" &
NGINX_PID="$!"

# Supervise BOTH caishen host and nginx: if either exits or crashes, clean up the peer
# and exit nonzero so container restart policies trigger.
while true; do
    STATUS=0
    # Bash can omit already-finished jobs from wait -n after an interrupted wait.
    for pid in "$HOST_PID" "$NGINX_PID"; do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" || STATUS=$?
            break 2
        fi
    done
    wait -n -p EXITED_PID "$HOST_PID" "$NGINX_PID" || STATUS=$?
    if [ "$STOPPING" -eq 1 ]; then
        exit 0
    fi
    if [ -n "${EXITED_PID:-}" ]; then
        break
    fi
    if [ "$STATUS" -eq 127 ]; then
        STATUS=1
        break
    fi
done
if [ "$STATUS" -eq 0 ]; then
    STATUS=1
fi
cleanup
exit "$STATUS"
