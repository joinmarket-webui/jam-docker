#!/usr/bin/env bash
# scripts in single quotes are executed inside the container (expansion is intended there)
# shellcheck disable=SC2016
#
# Fast, offline checks of a built "standalone-ng" image: metadata, contents and
# the entrypoint's config handling. Services are not started (s6 `/init` is
# replaced by a no-op), so neither bitcoind nor network access is required.
#
# Usage: test-standalone-ng.sh <image>
#
# Optional env vars:
#   EXPECTED_UI_VERSION       expected "ui-version" label (e.g. v2.0.0-beta.4)
#   EXPECTED_BACKEND_VERSION  expected "server-version" label (e.g. 0.44.1)
set -uo pipefail

# shellcheck source=../lib.sh
source "$(dirname "$0")/../lib.sh"

IMAGE="${1:?usage: $0 <image>}"

label() {
    docker image inspect --format "{{ index .Config.Labels \"$1\" }}" "${IMAGE}"
}

# Run a bash script inside the image, with the s6 `/init` replaced by a no-op so
# the entrypoint can be executed without starting any services.
# usage: run_in_image [docker run args...] -- <script>
run_in_image() {
    local args=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        args+=("$1")
        shift
    done
    shift
    docker run --rm --entrypoint /bin/bash "${args[@]}" "${IMAGE}" -c "
        set -euo pipefail
        printf '#!/bin/sh\nexit 0\n' > /init
        # usage: code <curl args...> -- prints the HTTP status code
        code() { curl --silent --output /dev/null --write-out '%{http_code}' \"\$@\"; }
        $1"
}

# Start the image with its real s6 `/init`, with tor-ready replaced by a failing
# startup step, and expect the container to stop (non-zero exit) without
# starting the services that depend on tor.
startup_failure_stops_container() {
    local up container status logs
    up="$(mktemp)"
    echo "exit 1" > "${up}"
    chmod 0644 "${up}"
    container="$(docker run --detach --volume "${up}:/etc/s6-overlay/s6-rc.d/tor-ready/up:ro" "${IMAGE}")"
    status="$(timeout 60 docker wait "${container}")" || status="still running after 60s"
    logs="$(docker logs "${container}" 2>&1)"
    docker rm --force "${container}" > /dev/null
    rm --force "${up}"
    if [ "${status}" = 0 ] || ! [[ "${status}" =~ ^[0-9]+$ ]]; then
        echo "expected the container to exit non-zero, got: ${status}"
        echo "${logs}"
        return 1
    fi
    if grep -q "service nginx-svc successfully started" <<< "${logs}"; then
        echo "nginx was started although tor-ready failed"
        echo "${logs}"
        return 1
    fi
}

section "metadata (${IMAGE})"
ui_version="$(label ui-version)"
server_version="$(label server-version)"
check_neq "label 'ui-version' is set" "" "${ui_version}"
check_neq "label 'server-version' is set" "" "${server_version}"
if [ -n "${EXPECTED_UI_VERSION:-}" ]; then
    check_eq "label 'ui-version' matches" "${EXPECTED_UI_VERSION}" "${ui_version}"
fi
if [ -n "${EXPECTED_BACKEND_VERSION:-}" ]; then
    check_eq "label 'server-version' matches" "${EXPECTED_BACKEND_VERSION}" "${server_version}"
fi
check_neq "HEALTHCHECK is configured" "null" \
    "$(docker image inspect --format '{{ json .Config.Healthcheck }}' "${IMAGE}")"

section "contents"
check "UI is bundled (/app/index.html)" \
    docker run --rm --entrypoint test "${IMAGE}" -s /app/index.html
check "joinmarket-ng packages are importable" \
    docker run --rm --entrypoint /opt/venv/bin/python "${IMAGE}" \
    -c "import jmcore, jmwallet, jmwalletd.app, maker, taker, orderbook_watcher.main, tumbler"
check "tor is installed" \
    docker run --rm --entrypoint tor "${IMAGE}" --version
# s6-rc parses `up` as execline: a shell script there is reduced to an `echo`
# of its own source (which also contains "Tor is ready.", but not as a line).
check "tor-ready waits until tor's SOCKS port accepts connections" \
    run_in_image -- '
        tor -f /etc/tor/torrc > /dev/null &
        output="$(timeout 90 /command/execlineb -P /etc/s6-overlay/s6-rc.d/tor-ready/up)"
        grep -qx "Tor is ready." <<< "${output}" || { echo "tor-ready did not wait for tor:"; echo "${output}"; exit 1; }'
check "a failed startup step stops the container (S6_BEHAVIOUR_IF_STAGE2_FAILS=2)" \
    startup_failure_stops_container
check "s6 run scripts are executable" \
    docker run --rm --entrypoint /bin/bash "${IMAGE}" -c '
        set -e
        for f in /etc/s6-overlay/s6-rc.d/*/run /etc/s6-overlay/s6-rc.d/tor-ready/up; do
            [ -x "$f" ] || { echo "not executable: $f"; exit 1; }
        done'
check "s6 user bundle is defined in user-bundles.d (not deprecated s6-rc.d/user)" \
    docker run --rm --entrypoint /bin/bash "${IMAGE}" -c '
        set -e
        [ ! -e /etc/s6-overlay/s6-rc.d/user ] || { echo "/etc/s6-overlay/s6-rc.d/user exists"; exit 1; }
        for svc in tor tor-ready tor-log jmwalletd-svc jmwalletd-svc-log obwatcher obwatcher-log nginx-svc nginx-svc-log; do
            [ -e "/etc/s6-overlay/user-bundles.d/user/contents.d/${svc}" ] || { echo "not in user bundle: ${svc}"; exit 1; }
        done'
check "backend version is part of /jam/api/v0/info response" \
    docker run --rm --entrypoint grep "${IMAGE}" -qF "\"version\": \"${server_version}\"" /usr/share/jam/info.json

section "entrypoint: defaults"
check "nginx config is valid, no basic auth, listens on :80, self-signed cert created" \
    run_in_image -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx -t
        grep -q "listen 80;" /etc/nginx/conf.d/default.conf
        test -s "${JOINMARKET_DATA_DIR}/ssl/cert.pem"
        test -s "${JOINMARKET_DATA_DIR}/ssl/key.pem"
        nginx
        [ "$(code http://127.0.0.1/)" = 200 ] || { echo "GET /: expected 200 (no basic auth)"; exit 1; }'

check "security headers are set once on all locations, also those adding their own headers" \
    run_in_image -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx
        mapfile -t expected < <(sed -n "s/^add_header \([^ ]*\) .*/\1/p" /etc/nginx/snippets/security-headers.conf)
        [ "${#expected[@]}" -ge 8 ] || { echo "expected at least 8 security headers, found ${#expected[@]}"; exit 1; }
        # "/" and the health endpoint add a Cache-Control header of their own
        for path in / /index.html /jam/api/v0/health /jam/api/v0/info \
            /api/v1/session /jmws /obwatch/; do
            headers="$(curl --silent --output /dev/null --dump-header - "http://127.0.0.1${path}")"
            for header in "${expected[@]}"; do
                count="$(grep -ci "^${header}:" <<< "${headers}" || true)"
                [ "${count}" = 1 ] || { echo "${path}: expected header ${header} once, found ${count}"; echo "${headers}"; exit 1; }
            done
        done'

check "a single Cache-Control header is sent (no-store for html, no-cache for unhashed files, immutable for hashed assets)" \
    run_in_image -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx
        # usage: expect_cache_control <path> <expected value>
        expect_cache_control() {
            values="$(curl --silent --output /dev/null --dump-header - "http://127.0.0.1$1" | tr -d "\r" | sed -n "s/^cache-control: //Ip")"
            [ "${values}" = "$2" ] || { echo "$1: expected a single Cache-Control \"$2\", got:"; echo "${values}"; exit 1; }
        }
        expect_cache_control / "no-cache, no-store, must-revalidate"
        expect_cache_control /index.html "no-cache, no-store, must-revalidate"
        # files from the public dir keep their name across releases and must be revalidated
        expect_cache_control /favicon.svg "no-cache"
        asset="$(cd /app && find assets -type f -name "*.js" | head -n 1)"
        [ -n "${asset}" ] || { echo "no js asset found in /app/assets"; exit 1; }
        expect_cache_control "/${asset}" "public, max-age=31536000, immutable"'

section "entrypoint: basic auth"
check "APP_USER/APP_PASSWORD enable SHA-512 basic auth (health endpoint stays open)" \
    run_in_image -e APP_USER=jam -e 'APP_PASSWORD=s3cret p@ss$!' -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx -t
        grep -q "auth_basic \"JoinMarket WebUI\";" /etc/nginx/conf.d/default.conf
        grep -q "^jam:\$6\\$" /etc/nginx/.htpasswd
        nginx
        [ "$(code http://127.0.0.1/)" = 401 ] || { echo "no credentials: expected 401"; exit 1; }
        [ "$(code -u "jam:wrong" http://127.0.0.1/)" = 401 ] || { echo "wrong password: expected 401"; exit 1; }
        [ "$(code -u "jam:${APP_PASSWORD}" http://127.0.0.1/)" = 200 ] || { echo "valid credentials: expected 200"; exit 1; }
        for path in /api/v1/session /jmws /obwatch/ /jam/api/v0/info; do
            [ "$(code "http://127.0.0.1${path}")" = 401 ] || { echo "${path} without credentials: expected 401"; exit 1; }
        done
        # jmwalletd is not running: expect a failed health probe (500), but not an auth challenge (401)
        [ "$(code http://127.0.0.1/jam/api/v0/health)" = 500 ] || { echo "health: expected 500"; exit 1; }'
check "basic auth fails closed if it cannot be enabled" \
    run_in_image -e APP_USER=jam -e APP_PASSWORD=pass -- '
        sed -i "s/ # replaced by the entrypoint if APP_USER is set//" /etc/nginx/conf.d/default.conf
        ! /usr/local/bin/jam-ng-entrypoint.sh'
check "entrypoint is idempotent on container restart (basic auth stays enabled)" \
    run_in_image -e APP_USER=jam -e APP_PASSWORD=pass -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx -t
        grep -q "auth_basic \"JoinMarket WebUI\";" /etc/nginx/conf.d/default.conf'
check "APP_USER without APP_PASSWORD fails" \
    run_in_image -e APP_USER=jam -- '! /usr/local/bin/jam-ng-entrypoint.sh'

section "entrypoint: overrides"
check "JAM_UI_PORT changes the listen port" \
    run_in_image -e JAM_UI_PORT=8080 -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx -t
        grep -q "listen 8080;" /etc/nginx/conf.d/default.conf
        grep -q "listen \[::\]:8080;" /etc/nginx/conf.d/default.conf
        nginx
        [ "$(code http://127.0.0.1:8080/)" = 200 ] || { echo "GET :8080/: expected 200"; exit 1; }'
check "ORDERBOOK_WATCHER__HTTP_HOST/PORT change the obwatch upstream" \
    run_in_image -e ORDERBOOK_WATCHER__HTTP_HOST=0.0.0.0 -e ORDERBOOK_WATCHER__HTTP_PORT=17000 -- '
        /usr/local/bin/jam-ng-entrypoint.sh
        nginx -t
        grep -q "server 0.0.0.0:17000;" /etc/nginx/conf.d/default.conf'
check "REMOVE_LOCK_FILES=true removes leftover wallet lockfiles" \
    run_in_image -e REMOVE_LOCK_FILES=true -- '
        mkdir -p "${JOINMARKET_DATA_DIR}/wallets"
        touch "${JOINMARKET_DATA_DIR}/wallets/.test.jmdat.lock"
        /usr/local/bin/jam-ng-entrypoint.sh
        test ! -e "${JOINMARKET_DATA_DIR}/wallets/.test.jmdat.lock"'

finish
