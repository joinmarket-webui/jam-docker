# shellcheck shell=bash
#
# Shared helpers for the image tests.

TESTS_RUN=0
TESTS_FAILED=0

pass() {
    TESTS_RUN=$((TESTS_RUN + 1))
    printf '  \033[32mok\033[0m   %s\n' "$1"
}

fail() {
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '  \033[31mFAIL\033[0m %s\n' "$1"
    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" | sed 's/^/       | /'
    fi
}

section() {
    printf '\n== %s\n' "$1"
}

# check <description> <command...>
# Runs the command; passes if it exits with 0. Output is shown on failure.
check() {
    local description="$1"
    shift
    local output
    if output="$("$@" 2>&1)"; then
        pass "${description}"
    else
        fail "${description}" "${output}"
    fi
}

# check_eq <description> <expected> <actual>
check_eq() {
    if [ "$2" = "$3" ]; then
        pass "$1"
    else
        fail "$1" "expected: '$2'"$'\n'"actual:   '$3'"
    fi
}

# check_neq <description> <unexpected> <actual>
check_neq() {
    if [ "$2" != "$3" ]; then
        pass "$1"
    else
        fail "$1" "unexpected value: '$3'"
    fi
}

# Print a summary and exit non-zero if any test failed.
finish() {
    printf '\n%d checks, %d failed\n' "${TESTS_RUN}" "${TESTS_FAILED}"
    [ "${TESTS_FAILED}" -eq 0 ]
}
