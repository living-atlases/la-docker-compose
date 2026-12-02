#!/bin/bash
#
# cypress-smoke.sh HOST
#
# The Cypress run of 'E2E Smoke Tests' (#42), on the agent's docker, against the portal
# whose manifest HOST serves. Marks the run's start first (e2e/.run-started) so only the
# results this run writes are published (scripts/ci/publish-e2e-results.sh): #422/#423
# republished a stale 53/53.
#
# Credentials from the inventory's local-passwords.ini, passed to the container by NAME,
# never echoed:
#   CYPRESS_DOWNLOAD_EMAIL        always: the offline-download spec only needs a
#                                 registered address, not a login;
#   CYPRESS_LADEMO_USERNAME/_PASSWORD  with ENABLE_AUTH_TESTS or RUN_LISTS_SEED (the
#                                 lists mutation spec logs in either way).
# The root-owned results of earlier runs are removed INSIDE the container (the jenkins
# user cannot), so a run that writes nothing publishes nothing instead of the last one.
# The image is pulled again once after removing the local copy when the pull fails: the
# agent's docker corrupted a layer before (#423) and Cypress then never ran.
#
# Reads ENABLE_AUTH_TESTS, RUN_LISTS_SEED (true|false), BIE_HAS_DATA (set by a successful
# bie import), INVENTORY_DIR and WORKSPACE.
set -eu
set +x

host="${1:?usage: $0 HOST}"
: "${INVENTORY_DIR:?}" "${WORKSPACE:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
auth="${ENABLE_AUTH_TESTS:-false}" lists="${RUN_LISTS_SEED:-false}"
pw="$INVENTORY_DIR/lademo-local-passwords.ini"
cred() { bash "$REPO/scripts/ci/inventory-credential.sh" "$pw" "$1"; }

touch "$WORKSPACE/e2e/.run-started"
bash "$REPO/scripts/ci/fetch-e2e-targets.sh" "$host" "$WORKSPACE/e2e/e2e-targets.json"

[ -f "$pw" ] && CYPRESS_DOWNLOAD_EMAIL="$(cred cas_first_admin_email)" && export CYPRESS_DOWNLOAD_EMAIL
if [ "$auth" = true ] || [ "$lists" = true ]; then
    if [ -f "$pw" ]; then
        CYPRESS_LADEMO_USERNAME="$(cred cas_first_admin_email)"
        CYPRESS_LADEMO_PASSWORD="$(cred admin-password)"
        export CYPRESS_LADEMO_USERNAME CYPRESS_LADEMO_PASSWORD
        [ -n "$CYPRESS_LADEMO_PASSWORD" ] || echo "WARN: admin password not found in comments of $pw; login test will fail"
    else
        echo "WARN: $pw not found; login test will fail"
    fi
fi

image=cypress/browsers:latest
if ! docker pull -q "$image" >/dev/null 2>&1; then
    echo "WARN: pulling $image failed; removing the local copy and retrying"
    docker rmi -f "$image" >/dev/null 2>&1 || true
    docker pull -q "$image"
fi
docker run --rm -v "$WORKSPACE/e2e:/e2e" -w /e2e \
    -e CYPRESS_TARGET_ENV=lademo -e CYPRESS_TARGETS_FILE=/e2e/e2e-targets.json \
    -e CYPRESS_LADEMO_USERNAME -e CYPRESS_LADEMO_PASSWORD -e CYPRESS_DOWNLOAD_EMAIL \
    -e CYPRESS_ENABLE_AUTH_TESTS="$auth" -e CYPRESS_ENABLE_MUTATION_TESTS="$lists" \
    -e CYPRESS_BIE_HAS_DATA="${BIE_HAS_DATA:-false}" \
    "$image" sh -c 'rm -rf /e2e/results; npm ci && npx cypress run'
