#!/bin/bash
#
# bie-import.sh HOST
#
# The 'BIE Taxonomy Import E2E' on the host that runs la_bie-index (#42): import a tiny
# fixed checklist through bie-index's own API (scripts/e2e-bie-import.sh) and promote it
# live. Nothing else in the deploy chain ever populates the bie index, and /search on an
# empty one answers 200 with totalRecords 0, so every probe stayed green over it
# (living-atlases/la-toolkit#28).
#
# Endpoints come from the deployment's manifest (scripts/ci/fetch-e2e-targets.sh), fetched
# here and not assumed in the workspace (build 537). Credentials come from the inventory's
# local-passwords.ini (scripts/ci/inventory-credential.sh): bie-index's OIDC client and the
# CAS admin. They travel in a 0600 file, never on a command line (argv shows in `ps` on both
# ends, and a random password can hold shell metacharacters); the host reads it as
# KEY=VALUE without evaluating anything, and both copies are removed whatever happens.
#
# Reads INVENTORY_DIR and WORKSPACE. Runs on the agent, from the repository.
set -eu
set +x

host="${1:?usage: $0 HOST}"
: "${INVENTORY_DIR:?}" "${WORKSPACE:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
SSH="-o BatchMode=yes -o StrictHostKeyChecking=no"
pw="$INVENTORY_DIR/lademo-local-passwords.ini"
targets="$WORKSPACE/e2e/e2e-targets.json"
cred() { bash "$REPO/scripts/ci/inventory-credential.sh" "$pw" "$1"; }

bash "$REPO/scripts/ci/fetch-e2e-targets.sh" "$host" "$targets"
[ -f "$pw" ] || { echo "WARN: $pw not found; cannot authenticate the import"; exit 1; }
species_ws="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["services"].get("speciesWs",""))' "$targets")"
cas_base="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("auth",""))' "$targets")"
[ -n "$species_ws" ] || { echo "WARN: speciesWs absent from the manifest; bie-index is not exposed here"; exit 1; }
[ -n "$cas_base" ] || { echo "WARN: auth absent from the manifest; cannot reach the token endpoint"; exit 1; }

envf=$(mktemp)
trap 'rm -f "$envf"' EXIT
chmod 600 "$envf"
cat > "$envf" <<ENVEOF
BIE_CLIENT_ID=$(cred bie_index_client_id)
BIE_CLIENT_SECRET=$(cred bie_index_client_secret)
BIE_ADMIN_USER=$(cred cas_first_admin_email)
BIE_ADMIN_PASS=$(cred admin-password)
BIE_PUBLIC_URL=$species_ws
CAS_TOKEN_URL=$cas_base/oidc/oidcAccessToken
FIXTURE_DIR=/tmp/bie-e2e/bie-taxonomy
ENVEOF

# shellcheck disable=SC2086
ssh $SSH "$host" "mkdir -p /tmp/bie-e2e"
# shellcheck disable=SC2086
scp $SSH "$REPO/scripts/e2e-bie-import.sh" "$host:/tmp/"
# shellcheck disable=SC2086
scp $SSH -r "$REPO/e2e/fixtures/bie-taxonomy" "$host:/tmp/bie-e2e/"
# shellcheck disable=SC2086
scp $SSH "$envf" "$host:/tmp/bie-e2e/env"
bash "$REPO/scripts/ci/on-host.sh" "$host" "$REPO/scripts/ci/host-bie-import.sh"
