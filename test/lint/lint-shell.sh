#!/usr/bin/env bash
#
# Copyright (c) 2018-2021 The Bitcoin Core developers
# Distributed under the MIT software license, see the accompanying
# file COPYING or http://www.opensource.org/licenses/mit-license.php.
#
# Check for shellcheck warnings in shell scripts.
#
# The linter runs from a pinned container image, so that local runs and CI
# report the same findings regardless of the installed shellcheck version.

export LC_ALL=C

SHELLCHECK_IMAGE="docker.io/koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149"

# Disabled warnings:
disabled=(
    SC2034 # parsedval appears unused. Verify use (or export if used externally).
)

if ! command -v docker > /dev/null; then
    echo "ERROR: docker is required to run shellcheck (${SHELLCHECK_IMAGE})." >&2
    exit 1
fi

repo_root="$(git rev-parse --show-toplevel)"
cd "${repo_root}" || exit 1

SHELLCHECK_CMD=(docker run --rm --network none --volume "${repo_root}:/mnt:ro" --workdir /mnt "${SHELLCHECK_IMAGE}"
    --external-sources --check-sourced --source-path=SCRIPTDIR)
EXCLUDE="--exclude=$(IFS=','; echo "${disabled[*]}")"
# Print tracked files that are shell scripts: ending in .sh, starting with a
# sh/bash shebang (e.g. s6 run scripts) or declaring a shell for shellcheck.
list_shell_scripts() {
    local file first_line
    git ls-files -- '*.sh'
    git grep --files-with-matches -e '^# shellcheck shell='
    while IFS= read -r -d '' file; do
        [ -f "${file}" ] || continue
        IFS= read -r first_line < "${file}" || true
        if [[ "${first_line}" =~ ^\#!.*[/\ ](ba|da)?sh([[:space:]]|$) ]]; then
            echo "${file}"
        fi
    done < <(git ls-files -z)
}

mapfile -t FILES < <(list_shell_scripts | sort --unique)
if ! "${SHELLCHECK_CMD[@]}" "$EXCLUDE" "${FILES[@]}"; then
    exit 1
fi

echo "shellcheck: no findings in ${#FILES[@]} files."
