#!/usr/bin/env bash
# scripts in single quotes are executed inside the container (expansion is intended there)
# shellcheck disable=SC2016
#
# Fast, offline checks of a built "ui-only" image: metadata, contents and the
# entrypoint's config templating. No backend is required.
#
# Usage: test-ui-only.sh <image>
#
# Optional env vars:
#   EXPECTED_UI_VERSION  expected "ui-version" label (e.g. v2.0.0-beta.4)
set -uo pipefail

# shellcheck source=../lib.sh
source "$(dirname "$0")/../lib.sh"

IMAGE="${1:?usage: $0 <image>}"

BACKEND_ENV=(
    --env JAM_JMWALLETD_HOST=localhost
    --env JAM_JMWALLETD_API_PORT=28183
    --env JAM_JMOBWATCH_PORT=8000
)

# Print the rendered nginx config. Templates are only rendered by the image's
# entrypoint if the command is `nginx`, hence `nginx -T`.
# usage: rendered_config [docker run args...]
rendered_config() {
    docker run --rm "${BACKEND_ENV[@]}" "$@" "${IMAGE}" nginx -T 2> /dev/null
}

# usage: config_contains <config> <fixed string>...
config_contains() {
    local config="$1" needle
    shift
    for needle in "$@"; do
        grep -qF -- "${needle}" <<< "${config}" || { echo "missing: ${needle}"; return 1; }
    done
}

section "metadata (${IMAGE})"
ui_version="$(docker image inspect --format '{{ index .Config.Labels "ui-version" }}' "${IMAGE}")"
check_neq "label 'ui-version' is set" "" "${ui_version}"
if [ -n "${EXPECTED_UI_VERSION:-}" ]; then
    check_eq "label 'ui-version' matches" "${EXPECTED_UI_VERSION}" "${ui_version}"
fi
check_neq "HEALTHCHECK is configured" "null" \
    "$(docker image inspect --format '{{ json .Config.Healthcheck }}' "${IMAGE}")"

section "contents"
check "UI is bundled (/app/index.html)" \
    docker run --rm --entrypoint test "${IMAGE}" -s /app/index.html

section "entrypoint"
check "renders a valid nginx config from the template" \
    docker run --rm "${BACKEND_ENV[@]}" "${IMAGE}" nginx -t
check "uses defaults for websocket port/path and obwatch host" \
    config_contains "$(rendered_config)" \
    "server localhost:28183;" \
    "proxy_pass https://jmwalletd_ws_backend/api/v1/ws;" \
    "server localhost:8000;"
check "applies websocket and obwatch overrides" \
    config_contains "$(rendered_config \
        --env JAM_JMWALLETD_WEBSOCKET_PORT=28283 \
        --env JAM_JMWALLETD_WEBSOCKET_PATH=/jmws \
        --env JAM_JMOBWATCH_HOST=127.0.0.1)" \
    "server localhost:28283;" \
    "proxy_pass https://jmwalletd_ws_backend/jmws;" \
    "server 127.0.0.1:8000;"
check "fails if required env vars are missing" \
    bash -c "! docker run --rm '${IMAGE}' nginx -t"

section "runtime"
container="$(docker run --detach "${BACKEND_ENV[@]}" "${IMAGE}")"
# shellcheck disable=SC2064
trap "docker rm --force '${container}' > /dev/null" EXIT
check "serves the UI and the health endpoint (with security headers)" \
    docker exec "${container}" sh -c '
        set -e
        ready=false
        for i in $(seq 1 20); do
            if wget -q -O /dev/null http://127.0.0.1/jam/api/v0/health; then ready=true; break; fi
            sleep 0.5
        done
        [ "${ready}" = true ] || { echo "nginx did not become ready"; exit 1; }
        wget -q -O - http://127.0.0.1/jam/api/v0/health | grep -q "\"UP\"" || { echo "health: unexpected body"; exit 1; }
        wget -q -O - http://127.0.0.1/ | grep -q "<div id=\"root\"" || { echo "GET /: UI not served"; exit 1; }
        wget -q -S -O /dev/null http://127.0.0.1/ 2>&1 | grep -qi "Content-Security-Policy" || { echo "GET /: CSP header missing"; exit 1; }'
check "a single Cache-Control header is sent (no-store for html, no-cache for unhashed files, immutable for hashed assets)" \
    docker exec "${container}" sh -c '
        set -e
        # usage: expect_cache_control <path> <expected value>
        expect_cache_control() {
            values="$(wget -q -S -O /dev/null "http://127.0.0.1$1" 2>&1 | tr -d "\r" | sed -n "s/^ *cache-control: //Ip")"
            [ "${values}" = "$2" ] || { echo "$1: expected a single Cache-Control \"$2\", got:"; echo "${values}"; exit 1; }
        }
        expect_cache_control / "no-cache, no-store, must-revalidate"
        expect_cache_control /index.html "no-cache, no-store, must-revalidate"
        # files from the public dir keep their name across releases and must be revalidated
        expect_cache_control /favicon.svg "no-cache"
        asset="$(cd /app && find assets -type f -name "*.js" | head -n 1)"
        [ -n "${asset}" ] || { echo "no js asset found in /app/assets"; exit 1; }
        expect_cache_control "/${asset}" "public, max-age=31536000, immutable"'

finish
