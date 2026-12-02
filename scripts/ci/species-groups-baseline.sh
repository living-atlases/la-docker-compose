#!/bin/bash
#
# species-groups-baseline.sh HOST...
#
# The 'Species groups baseline' stage (#42): validate the groups.json the deployment
# ACTUALLY installed for namematching-service against the deployed name index
# (scripts/validate-species-groups.sh). groups.json maps display groups onto taxon names
# that are resolved against the backbone, so a file written for one backbone misclassifies
# on another: ALA's Osteichthyes is, in COL, a clade holding Aves and Mammalia, and every
# bird and mammal came back "Fishes" through 300-odd green builds.
#
# The manifest (namematching's URL) is the same on every host and comes from the first.
# The group file only exists on the host that runs namematching-service, which is not
# the first one in a multi-host layout (#383), so it is looked for on each in turn. No
# host with it: namematching is not deployed in this topology, and that is a pass.
#
# Reads WORKSPACE (files land there). Runs on the agent, from the repository.
#   LA_CI_DATA_DIR   default /data
set -eu

[ $# -ge 1 ] || { echo "usage: $0 HOST..." >&2; exit 2; }
: "${WORKSPACE:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
D="${LA_CI_DATA_DIR:-/data}"
groups_path="$D/ala-namematching-service/config/groups.json"
out="$WORKSPACE/deployed-groups.json"

bash "$REPO/scripts/ci/fetch-e2e-targets.sh" "$1" "$WORKSPACE/e2e-targets.json"
src=""
for h in "$@"; do
    case "$h" in
      localhost|127.0.0.1) [ -f "$groups_path" ] && cp "$groups_path" "$out" && src=$h ;;
      *) ssh -o BatchMode=yes -o StrictHostKeyChecking=no "$h" "cat $groups_path" > "$out" 2>/dev/null \
             && [ -s "$out" ] && src=$h ;;
    esac
    [ -n "$src" ] && break
done
if [ -z "$src" ]; then
    echo "No host carries $groups_path -- namematching-service is not deployed in this topology."
    exit 0
fi
echo "species groups file taken from $src"
cd "$REPO"
# --reference keeps the group names pinned to the role's own file: the occurrence facet
# publishes them as species_group.<Name> i18n codes, and a rename breaks every
# translation keyed on them.
E2E_TARGETS="$WORKSPACE/e2e-targets.json" scripts/validate-species-groups.sh \
    --groups "$out" --reference ala-install/ansible/roles/namematching-service/files/groups.json
