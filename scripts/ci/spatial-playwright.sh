#!/bin/bash
#
# spatial-playwright.sh REF HOST
#
# The 'E2E Spatial (Playwright)' run (#42): clone spatial-hub's e2e/ at REF, take the hub's
# URL from the manifest HOST serves, and run the read-only smoke subset (E2E_REMOTE=1) plus
# a real CAS login in the Playwright image matching the version spatial-hub's lockfile pins.
# Credentials as for Cypress: the CAS admin from the inventory's local-passwords.ini, by
# name, never echoed. Results in spatial-e2e/src/e2e/{test-results,playwright-report}.
#
# Reads INVENTORY_DIR and WORKSPACE.
set -eu
set +x

ref="${1:?usage: $0 REF HOST}" host="${2:?usage: $0 REF HOST}"
: "${INVENTORY_DIR:?}" "${WORKSPACE:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
W="$WORKSPACE/spatial-e2e"
pw="$INVENTORY_DIR/lademo-local-passwords.ini"

# A previous run's files are owned by the container's user: remove them from a container.
rm -rf "$W" 2>/dev/null || docker run --rm -v "$WORKSPACE:/w" alpine rm -rf /w/spatial-e2e
mkdir -p "$W"
git clone -q --depth 1 --branch "$ref" https://github.com/living-atlases/spatial-hub.git "$W/src"
bash "$REPO/scripts/ci/fetch-e2e-targets.sh" "$host" "$W/e2e-targets.json"
BASE_URL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["services"]["spatial"].rstrip("/"))' "$W/e2e-targets.json")"
echo "Spatial hub under test: $BASE_URL"
if [ -f "$pw" ]; then
    E2E_USER="$(bash "$REPO/scripts/ci/inventory-credential.sh" "$pw" cas_first_admin_email)"
    E2E_PASSWORD="$(bash "$REPO/scripts/ci/inventory-credential.sh" "$pw" admin-password)"
    export E2E_USER E2E_PASSWORD
else
    echo "WARN: $pw not found; the login specs will fail"
fi
docker run --rm --ipc=host -v "$W/src/e2e:/e2e" -w /e2e \
    -e BASE_URL="$BASE_URL" -e E2E_REMOTE=1 -e CI=1 -e E2E_USER -e E2E_PASSWORD \
    -e PLAYWRIGHT_JUNIT_OUTPUT_NAME=/e2e/test-results/junit.xml \
    mcr.microsoft.com/playwright:v1.64.0-noble \
    sh -c 'rc=0; npm ci && npx playwright test --project=api --project=browser --reporter=list,junit || rc=$?; chown -R $(stat -c %u:%g /e2e) /e2e; exit $rc'
