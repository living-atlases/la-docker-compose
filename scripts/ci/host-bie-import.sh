#!/bin/bash
#
# host-bie-import.sh
#
# The host half of the bie taxonomy import e2e (#42): export the KEY=VALUE lines of the
# env file scripts/ci/bie-import.sh copied here (read, never sourced: nothing in a value is
# evaluated), remove it whatever happens, and run the import harness, --blocking.
#
#   LA_CI_BIE_DIR   default /tmp/bie-e2e (env file); the harness is /tmp/e2e-bie-import.sh
#                   unless LA_CI_BIE_HARNESS says otherwise
set -eu
set +x

D="${LA_CI_BIE_DIR:-/tmp/bie-e2e}"
trap 'rm -f "$D/env"' EXIT
# case, not `[ -n ] &&`: under set -e a false test as the last statement of the loop body
# aborts the whole script.
while IFS="=" read -r k v; do
    case "$k" in ?*) export "$k=$v" ;; esac
done < "$D/env"
bash "${LA_CI_BIE_HARNESS:-/tmp/e2e-bie-import.sh}" --blocking </dev/null
