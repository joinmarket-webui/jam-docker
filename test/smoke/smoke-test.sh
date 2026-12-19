#!/usr/bin/env bash
#
# End-to-end smoke test against the environment in test/smoke/compose.yml.
# Exercises both images through their nginx proxies: UI, jmwalletd API (incl.
# wallet create/unlock against regtest bitcoind), websocket, orderbook watcher,
# basic authentication and the jam-specific endpoints.
#
# Requires: curl, jq
#
# Optional env vars:
#   STANDALONE_NG_URL         (default: http://127.0.0.1:18080)
#   UI_ONLY_URL               (default: http://127.0.0.1:18081)
#   BASIC_AUTH                credentials of standalone-ng (default: smoke:smoke-test-password)
#   EXPECTED_BACKEND_VERSION  expected joinmarket-ng version (e.g. 0.44.1)
set -uo pipefail

# shellcheck source=../lib.sh
source "$(dirname "$0")/../lib.sh"

STANDALONE_NG_URL="${STANDALONE_NG_URL:-http://127.0.0.1:18080}"
UI_ONLY_URL="${UI_ONLY_URL:-http://127.0.0.1:18081}"
BASIC_AUTH="${BASIC_AUTH:-smoke:smoke-test-password}"
WALLET_PASSWORD="smoke-test-wallet-password"
WALLET_NAME="smoke-$(date +%s)-${RANDOM}.jmdat"

for cmd in curl jq; do
    command -v "${cmd}" > /dev/null || { echo "'${cmd}' is required"; exit 1; }
done

# usage: http <base url> <curl args...>
# Prints the response body followed by a line with the HTTP status code.
# Requests to standalone-ng are sent with basic auth credentials.
http() {
    local base="$1"
    shift
    local auth=()
    if [ "${base}" = "${STANDALONE_NG_URL}" ]; then
        auth=(--user "${BASIC_AUTH}")
    fi
    curl --silent --show-error --max-time 60 "${auth[@]}" \
        --write-out '\n%{http_code}' "$@"
}

status_of() { tail -n 1 <<< "$1"; }
body_of() { sed '$d' <<< "$1"; }

# usage: expect_status <description> <expected status> <response>
expect_status() {
    local actual
    actual="$(status_of "$3")"
    if [ "${actual}" = "$2" ]; then
        pass "$1"
    else
        fail "$1" "expected status $2, got ${actual}"$'\n'"$(body_of "$3" | head -c 500)"
    fi
}

# usage: expect_json <description> <jq filter> <response>
# Passes if the response body is JSON and the filter evaluates to true.
expect_json() {
    local body
    body="$(body_of "$3")"
    if jq --exit-status "$2" > /dev/null 2>&1 <<< "${body}"; then
        pass "$1"
    else
        fail "$1" "filter '$2' not satisfied by:"$'\n'"$(head -c 500 <<< "${body}")"
    fi
}

# Checks shared by both images.
common_checks() {
    local base="$1" res

    res="$(http "${base}" --dump-header - "${base}/")"
    expect_status "GET / serves the UI" 200 "${res}"
    if grep -qi '<div id="root"' <<< "${res}"; then pass "UI index.html is served"; else fail "UI index.html is served"; fi
    if grep -qi '^content-security-policy:' <<< "${res}"; then pass "security headers are set"; else fail "security headers are set"; fi

    res="$(http "${base}" "${base}/api/v1/getinfo")"
    expect_status "GET /api/v1/getinfo (proxied to jmwalletd)" 200 "${res}"
    expect_json "backend is joinmarket-ng" '.backend == "joinmarket-ng"' "${res}"
    if [ -n "${EXPECTED_BACKEND_VERSION:-}" ]; then
        expect_json "backend version is ${EXPECTED_BACKEND_VERSION}" \
            ".version == \"${EXPECTED_BACKEND_VERSION#v}\"" "${res}"
    fi

    res="$(http "${base}" "${base}/api/v1/session")"
    expect_status "GET /api/v1/session" 200 "${res}"

    res="$(http "${base}" "${base}/obwatch/health")"
    expect_status "GET /obwatch/health (proxied to orderbook watcher)" 200 "${res}"

    # A websocket upgrade must be answered with "101 Switching Protocols".
    # curl times out afterwards since the connection stays open; that's expected.
    res="$(http "${base}" --http1.1 --max-time 3 --output /dev/null \
        --header 'Connection: Upgrade' --header 'Upgrade: websocket' \
        --header 'Sec-WebSocket-Version: 13' --header 'Sec-WebSocket-Key: c21va2UtdGVzdC1rZXkxMg==' \
        "${base}/jmws" 2> /dev/null)"
    expect_status "GET /jmws upgrades to a websocket" 101 "${res}"

    res="$(http "${base}" "${base}/jam/api/v0/health")"
    expect_status "GET /jam/api/v0/health" 200 "${res}"

    res="$(http "${base}" "${base}/jam/api/v0/features")"
    expect_status "GET /jam/api/v0/features without token is rejected" 401 "${res}"
}

for url in "${STANDALONE_NG_URL}" "${UI_ONLY_URL}"; do
    if ! curl --silent --max-time 10 --output /dev/null "${url}/jam/api/v0/health"; then
        echo "${url} is not reachable; is the smoke test environment running?"
        exit 1
    fi
done

section "standalone-ng (${STANDALONE_NG_URL})"
common_checks "${STANDALONE_NG_URL}"

res="$(curl --silent --output /dev/null --write-out '%{http_code}' "${STANDALONE_NG_URL}/")"
check_eq "basic auth: request without credentials is rejected" 401 "${res}"
for path in /api/v1/session /api/v1/getinfo /jmws /obwatch/health /jam/api/v0/info /jam/api/v0/log/jmwalletd_stdout.log; do
    res="$(curl --silent --output /dev/null --write-out '%{http_code}' "${STANDALONE_NG_URL}${path}")"
    check_eq "basic auth: ${path} without credentials is rejected" 401 "${res}"
done
res="$(curl --silent --write-out '\n%{http_code}' "${STANDALONE_NG_URL}/jam/api/v0/health")"
expect_status "basic auth: health endpoint is reachable without credentials" 200 "${res}"
expect_json "health endpoint does not expose backend details" '. == {"status": "UP"}' "${res}"

section "wallet lifecycle via standalone-ng"
res="$(http "${STANDALONE_NG_URL}" --header 'Content-Type: application/json' \
    --data "{\"walletname\":\"${WALLET_NAME}\",\"password\":\"${WALLET_PASSWORD}\",\"wallettype\":\"sw-fb\"}" \
    "${STANDALONE_NG_URL}/api/v1/wallet/create")"
expect_status "POST /api/v1/wallet/create" 201 "${res}"
token="$(body_of "${res}" | jq -r '.token // empty' 2> /dev/null)"
auth_header="x-jm-authorization: Bearer ${token}"

res="$(http "${STANDALONE_NG_URL}" --header "${auth_header}" "${STANDALONE_NG_URL}/api/v1/wallet/${WALLET_NAME}/display")"
expect_status "GET /api/v1/wallet/<name>/display" 200 "${res}"
expect_json "wallet display contains accounts" '.walletinfo.accounts | length > 0' "${res}"

res="$(http "${STANDALONE_NG_URL}" --header "${auth_header}" "${STANDALONE_NG_URL}/api/v1/session")"
expect_json "session reports the unlocked wallet" ".session == true and .wallet_name == \"${WALLET_NAME}\"" "${res}"

res="$(http "${STANDALONE_NG_URL}" "${STANDALONE_NG_URL}/jam/api/v0/info")"
expect_status "GET /jam/api/v0/info without token is rejected" 401 "${res}"
res="$(http "${STANDALONE_NG_URL}" --header "${auth_header}" "${STANDALONE_NG_URL}/jam/api/v0/info")"
expect_status "GET /jam/api/v0/info" 200 "${res}"
expect_json "info contains the backend version" '.backend.name == "joinmarket-ng" and .backend.version != ""' "${res}"
res="$(http "${STANDALONE_NG_URL}" --header "${auth_header}" "${STANDALONE_NG_URL}/jam/api/v0/features")"
expect_status "GET /jam/api/v0/features" 200 "${res}"
expect_json "features: logs are enabled" '.features.logs == true' "${res}"

res="$(http "${STANDALONE_NG_URL}" --header "${auth_header}" "${STANDALONE_NG_URL}/jam/api/v0/log/jmwalletd_stdout.log")"
expect_status "GET /jam/api/v0/log/jmwalletd_stdout.log (with token)" 200 "${res}"
res="$(http "${STANDALONE_NG_URL}" "${STANDALONE_NG_URL}/jam/api/v0/log/jmwalletd_stdout.log")"
expect_status "GET /jam/api/v0/log/jmwalletd_stdout.log (without token) is rejected" 401 "${res}"
for path in /jam/api/v0/log/jmwalletd_stdout.log /jam/api/v0/log/nginx/access.log; do
    cache_control="$(curl --silent --max-time 60 --user "${BASIC_AUTH}" --header "${auth_header}" \
        --output /dev/null --dump-header - "${STANDALONE_NG_URL}${path}" \
        | tr -d '\r' | grep -i '^cache-control:' | sed 's/^[^:]*:[[:space:]]*//')"
    check_eq "GET ${path} sends a single Cache-Control header (no-cache)" \
        "no-cache, no-store, must-revalidate" "${cache_control}"
done

res="$(http "${STANDALONE_NG_URL}" --header "${auth_header}" "${STANDALONE_NG_URL}/api/v1/wallet/${WALLET_NAME}/lock")"
expect_status "GET /api/v1/wallet/<name>/lock" 200 "${res}"

section "ui-only (${UI_ONLY_URL})"
common_checks "${UI_ONLY_URL}"

section "wallet lifecycle via ui-only"
res="$(http "${UI_ONLY_URL}" --header 'Content-Type: application/json' \
    --data "{\"password\":\"${WALLET_PASSWORD}\"}" \
    "${UI_ONLY_URL}/api/v1/wallet/${WALLET_NAME}/unlock")"
expect_status "POST /api/v1/wallet/<name>/unlock" 200 "${res}"
token="$(body_of "${res}" | jq -r '.token // empty' 2> /dev/null)"
auth_header="x-jm-authorization: Bearer ${token}"

res="$(http "${UI_ONLY_URL}" --header "${auth_header}" "${UI_ONLY_URL}/api/v1/wallet/${WALLET_NAME}/display")"
expect_status "GET /api/v1/wallet/<name>/display" 200 "${res}"

res="$(http "${UI_ONLY_URL}" --header "${auth_header}" "${UI_ONLY_URL}/jam/api/v0/features")"
expect_status "GET /jam/api/v0/features" 200 "${res}"
expect_json "features: logs are disabled" '.features.logs == false' "${res}"

res="$(http "${UI_ONLY_URL}" --header "${auth_header}" "${UI_ONLY_URL}/api/v1/wallet/${WALLET_NAME}/lock")"
expect_status "GET /api/v1/wallet/<name>/lock" 200 "${res}"

finish
