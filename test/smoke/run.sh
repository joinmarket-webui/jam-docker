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
    # s6 services in standalone-ng log to files, not to stdout
    for log in jmwalletd obwatcher tor nginx/error.log; do
        echo "::group::standalone-ng: /var/log/jam-ng/${log}"
        compose exec -T standalone-ng sh -c \
            "if [ -d '/var/log/jam-ng/${log}' ]; then tail -n 200 '/var/log/jam-ng/${log}/current'; else tail -n 200 '/var/log/jam-ng/${log}'; fi" || true
        echo "::endgroup::"
    done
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

"${SCRIPT_DIR}/smoke-test.sh"
