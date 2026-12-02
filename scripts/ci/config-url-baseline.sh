#!/bin/bash
#
# config-url-baseline.sh TOPOLOGY
#
# The 'Config URL baseline' stage (#42): render the service configs offline from the
# generated inventories and check the URLs they resolve to against the frozen baseline,
# then reject any undeclared ALA service or test host. Nothing is deployed and no host is
# contacted, so it fails in seconds, before a redeploy. Blocking since #382.
#
# A variant that switches services on renders more than the default layout, so it keeps
# its own frozen URLs next to its placement (topologies/<TOPOLOGY>.config-baseline.json).
# Intended changes refresh the baseline in the same commit; the failure says how.
#
# Reads INVENTORY_DIR, and VENV_DIR for ansible (it is not on the agent's PATH: the
# first run of this stage died "unable to parse the inventory" without it).
#
#   LA_CI_REPO   the repository (default: the one this script is in)
set -eu

topology="${1:?usage: $0 TOPOLOGY}"
: "${INVENTORY_DIR:?}" "${VENV_DIR:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$REPO"
export PATH="$VENV_DIR/bin:$PATH"

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
inventories=()
for f in "$INVENTORY_DIR"/*.ini; do inventories+=(--inventory "$f"); done
scripts/render-properties-offline.sh "${inventories[@]}" --no-all-fallback --output "$out"

baseline=config-baseline.json
[ -f "topologies/$topology.config-baseline.json" ] && baseline="topologies/$topology.config-baseline.json"
echo "URL baseline: $baseline"
scripts/config-baseline.py check --from "$out" --baseline "$baseline"
# The baseline only sees CHANGE: a URL already wrong when it was frozen passes it
# forever, which is how spatial-hub's lists.urlUi kept pointing at lists.ala.org.au.
scripts/config-baseline.py ala-hosts --from "$out"
