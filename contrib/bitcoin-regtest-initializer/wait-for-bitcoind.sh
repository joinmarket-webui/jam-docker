#!/bin/sh
# shellcheck shell=busybox
set -Eeuo pipefail

# shellcheck source=contrib/bitcoin-regtest-initializer/wait-for-blocks.sh
source /usr/local/bin/wait-for-blocks.sh 0
