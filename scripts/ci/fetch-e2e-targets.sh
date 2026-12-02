#!/bin/bash
#
# fetch-e2e-targets.sh HOST OUT
#
# Copy the e2e manifest the deployment writes (/data/docker-compose/e2e-targets.json: the
# public URL of every service, from the inventory) from HOST to OUT on the agent (#42). The
# e2e stages read their endpoints from it rather than guess them; each fetches its own copy
# so a stage also runs alone, against a stack that is already up (build 537 aborted on a
# clean workspace because one stage relied on another's copy).
#
#   LA_CI_DATA_DIR   default /data
set -eu

host="${1:?usage: $0 HOST OUT}" out="${2:?usage: $0 HOST OUT}"
src="${LA_CI_DATA_DIR:-/data}/docker-compose/e2e-targets.json"
mkdir -p "$(dirname "$out")"
case "$host" in
  localhost|127.0.0.1) cat "$src" > "$out" ;;
  *) ssh -o BatchMode=yes -o StrictHostKeyChecking=no "$host" "cat $src" > "$out" ;;
esac
[ -s "$out" ] || { echo "fetch-e2e-targets.sh: empty manifest from $host" >&2; exit 1; }
