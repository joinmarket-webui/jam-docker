#!/usr/bin/env bash
#
# Start the smoke test environment, wait until it is healthy, run the smoke
# test and tear everything down again. Logs are printed if anything fails.
#
# Usage: run.sh <standalone-ng image> <ui-only image>
#
# Optional env vars:
#   KEEP_RUNNING=true          do not tear down the environment afterwards
#   WAIT_TIMEOUT_SECONDS       max time to wait for healthy services (default: 300)
#   EXPECTED_BACKEND_VERSION   passed on to smoke-test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export STANDALONE_NG_IMAGE="${1:?usage: $0 <standalone-ng image> <ui-only image>}"
export UI_ONLY_IMAGE="${2:?usage: $0 <standalone-ng image> <ui-only image>}"
WAIT_TIMEOUT_SECONDS="${WAIT_TIMEOUT_SECONDS:-300}"

compose() {
    docker compose --file "${SCRIPT_DIR}/compose.yml" "$@"
}

print_logs() {
    echo "::group::docker compose ps"
    compose ps --all || true
    echo "::endgroup::"
    echo "::group::docker compose logs"
    compose logs --no-color --tail 200 || true
    echo "::endgroup::"
}

cleanup() {
    local status=$?
    if [ "${status}" -ne 0 ]; then
        print_logs
    fi
    if [ "${KEEP_RUNNING:-false}" != "true" ]; then
        compose down --volumes --remove-orphans > /dev/null 2>&1 || true
    fi
    exit "${status}"
}
trap cleanup EXIT

# usage: wait_healthy <service>
# `docker compose up --wait` cannot be used: it fails as soon as the (one-shot)
# regtest initializer exits, even though it exits successfully.
wait_healthy() {
    local service="$1" container state health
    local deadline=$((SECONDS + WAIT_TIMEOUT_SECONDS))
    container="$(compose ps --quiet "${service}")"
    echo -n "Waiting for '${service}' to become healthy..."
    while true; do
        state="$(docker inspect --format '{{ .State.Status }}' "${container}")"
        health="$(docker inspect --format '{{ if .State.Health }}{{ .State.Health.Status }}{{ else }}none{{ end }}' "${container}")"
        if [ "${health}" = "healthy" ]; then
            echo " done."
            return 0
        fi
        if [ "${state}" = "exited" ] || [ "${state}" = "dead" ]; then
            echo " container ${state}."
            return 1
        fi
        if [ "${SECONDS}" -ge "${deadline}" ]; then
            echo " timed out (state: ${state}, health: ${health})."
            return 1
        fi
        echo -n "."
        sleep 2
    done
}

compose down --volumes --remove-orphans > /dev/null 2>&1 || true
compose up --detach --build standalone-ng ui-only

wait_healthy standalone-ng
wait_healthy ui-only

# nginx access logs are disabled: provoke an error log entry (unknown basic
# auth user) so that the nginx label check below has a line to look for
curl --silent --output /dev/null --user "invalid:invalid" \
    "http://127.0.0.1:${STANDALONE_NG_PORT:-18080}/" || true

"${SCRIPT_DIR}/smoke-test.sh"

# all s6 services in standalone-ng write labelled lines to the container output
echo "== standalone-ng: container output"
output="$(compose logs --no-color --no-log-prefix standalone-ng)"
for label in jmwalletd obwatcher tor nginx; do
    if grep --quiet "^\[${label}\] " <<< "${output}"; then
        echo "  ok    ${label} output is part of the container output"
    else
        echo "  FAIL  ${label} output is missing from the container output"
        exit 1
    fi
done

# nginx access logs are disabled for privacy: the requests of the smoke test
# must not show up (an access log line ends the request with a status code).
# only nginx output is checked: jmwalletd's http server (uvicorn) still writes
# its own access log lines, which can not be configured yet (upstream).
access_log_pattern='HTTP/[0-9.]+" [0-9]{3} '
nginx_output="$(grep '^\[nginx\] ' <<< "${output}" || true)"
if grep --quiet --extended-regexp "${access_log_pattern}" <<< "${nginx_output}"; then
    echo "  FAIL  standalone-ng: nginx output contains access log lines"
    exit 1
fi
echo "  ok    standalone-ng: nginx output contains no access log lines"
ui_only_output="$(compose logs --no-color --no-log-prefix ui-only)"
if grep --quiet --extended-regexp "${access_log_pattern}" <<< "${ui_only_output}"; then
    echo "  FAIL  ui-only: container output contains access log lines"
    exit 1
fi
echo "  ok    ui-only: container output contains no access log lines"
