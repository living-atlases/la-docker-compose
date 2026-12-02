#!/bin/bash
#
# regenerate-inventories.sh TOPOLOGY GENERATOR_BRANCH
#
# The 'Regenerate inventories' stage (#42): replay generator-living-atlas on the agent's
# .yo-rc.json into INVENTORY_DIR, after laying the TOPOLOGY placement over it, then bring
# the replayed base-branding to its current main with its commonui submodule.
#
# TOPOLOGY other than `default`: the la-toolkit-synced .yo-rc.json is backed up ONCE to
# .yo-rc.json.la-toolkit-base, and the variant is derived from that pristine base, so
# repeated alternative builds never compound. The next default build restores the base
# and deletes the backup (re-sync from la-toolkit only while no backup file exists, i.e.
# while the cluster is on the default topology). The extra hosts a variant may use
# (EXTRA_TARGET_HOSTS) are not in the .yo-rc: their address comes from ~/.ssh/config.
#
# GENERATOR_BRANCH other than master: the replay runs the generator checked out in
# GENERATOR_DIR, not the npm release (without it the parameter only changed which SHA
# was looked at).
#
# Reads INVENTORY_PARENT_DIR, INVENTORY_DIR, GENERATOR_DIR, EXTRA_TARGET_HOSTS. npm is
# the one bundled with the `node` on PATH, as in generator-deps.sh.
#
#   LA_CI_REPO   the repository (default: the one this script is in)
set -eu

topology="${1:?usage: $0 TOPOLOGY GENERATOR_BRANCH}"
gen_branch="${2:?usage: $0 TOPOLOGY GENERATOR_BRANCH}"
: "${INVENTORY_PARENT_DIR:?}" "${INVENTORY_DIR:?}" "${GENERATOR_DIR:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
NODE_HOME="$(cd "$(dirname "$(command -v node)")/.." && pwd)"
npm() { node "$NODE_HOME/lib/node_modules/npm/bin/npm-cli.js" "$@"; }

cd "$INVENTORY_PARENT_DIR"

echo "Initializing npm environment in inventory directory..."
[ -f package.json ] || npm init -y >/dev/null 2>&1

echo "Cleaning node_modules and package-lock.json..."
rm -rf node_modules package-lock.json

echo "Installing generator and runner via npm..."
npm install --no-audit --no-fund yo yeoman-environment yeoman-generator generator-living-atlas@latest
if [ "$gen_branch" != "master" ]; then
    echo "Using generator-living-atlas from branch $gen_branch"
    npm install --no-audit --no-fund --no-save "$GENERATOR_DIR"
fi

echo "Verifying installations..."
npm ls yo --depth=0
npm ls generator-living-atlas --depth=0
npm ls yeoman-generator --depth=0
echo "Generator version:"
node -e "console.log('generator-living-atlas:', require('generator-living-atlas/package.json').version)"
node -e "console.log('generator-living-atlas path:', require.resolve('generator-living-atlas/package.json'))"

# Remove the stale branding workspace so the replay writes a pristine tree. --force
# overwrites the files the generator writes but never deletes the ones it no longer
# writes, so a brunch->vite switch would otherwise leave brunch-config.js behind.
echo "Cleaning stale branding workspace before replay..."
rm -rf "$INVENTORY_PARENT_DIR/lademo-branding"

# --- Topology overlay ------------------------------------------------------------------
YORC="$INVENTORY_PARENT_DIR/.yo-rc.json"
YORC_BASE="$INVENTORY_PARENT_DIR/.yo-rc.json.la-toolkit-base"
if [ "$topology" != "default" ]; then
    if [ ! -f "$YORC_BASE" ]; then
        cp "$YORC" "$YORC_BASE"
        echo "Backed up la-toolkit .yo-rc to $YORC_BASE"
    fi
    echo "Applying topology overlay: $topology"
    extra_host_args=()
    for h in ${EXTRA_TARGET_HOSTS:-}; do
        extra_host_args+=(--extra-host "$h:$(ssh -G "$h" | awk '/^hostname /{print $2}')")
    done
    placement="$REPO/topologies/$topology.placement.json"
    python3 "$REPO/scripts/apply-topology.py" apply \
        --base "$YORC_BASE" --placement "$placement" --out "$YORC" "${extra_host_args[@]}"
    echo "Front-proxy routing this variant needs (apply in ansible-extras):"
    python3 "$REPO/scripts/apply-topology.py" proxy-map \
        --base "$YORC_BASE" --placement "$placement" "${extra_host_args[@]}"
elif [ -f "$YORC_BASE" ]; then
    echo "TOPOLOGY=default: restoring la-toolkit .yo-rc from backup"
    mv "$YORC_BASE" "$YORC"
fi
# ---------------------------------------------------------------------------------------

echo "Running generator..."
node ./node_modules/yo/lib/cli.js living-atlas --replay-dont-ask --force

echo "Verifying generated inventory..."
test -f "$INVENTORY_DIR/lademo-inventory.ini" || { echo "ERROR: inventory not generated"; exit 1; }
ls -lh "$INVENTORY_DIR/lademo-inventory.ini"
echo "✓ Inventory generated successfully"

# Refresh base-branding before it is packaged into the branding-builder image. The replay
# clones living-atlases/base-branding at its DEFAULT branch, still `master`, which lacks
# app/spatial/ (the Spatial Portal skin): spatial-hub then falls back to the stock ALA
# layout. Its canonical branch is `main`, so force the clone onto origin/main.
#
# CRITICAL: the replay does NOT initialise base-branding's submodules, so commonui-bs3-2019
# is left an EMPTY gitlink. It ships its build/ COMMITTED (bootstrap, jquery, ala-styles,
# font-awesome...) at the pinned commit, and the branding build only CONSUMES it. Empty, the
# bundle ships without those assets and /brand-2023/css/ala-styles.css is a 404 (unstyled
# site). So check out the pinned submodule: --init (the recorded pin), NOT --remote.
# Non-blocking: a refresh hiccup must never fail the deploy.
BR="$INVENTORY_PARENT_DIR/lademo-branding"
if [ -d "$BR/.git" ]; then
    echo "Refreshing base-branding to origin/main..."
    git -C "$BR" fetch --prune origin main || echo "WARN: fetch origin/main failed (continuing with replayed tree)"
    git -C "$BR" checkout -B main FETCH_HEAD || echo "WARN: checkout main failed (continuing with replayed tree)"
    echo "Initialising commonui-bs3-2019 submodule (ships committed build/ assets)..."
    git -C "$BR" submodule update --init commonui-bs3-2019 || echo "WARN: commonui submodule init failed (branding may miss commonui assets)"
    if [ -f "$BR/commonui-bs3-2019/build/css/ala-styles.css" ]; then
        echo "✓ commonui build/ present (ala-styles.css found)"
    else
        echo "WARN: commonui build/ missing after submodule init — branding bundle will lack commonui assets (ala-styles, jquery, bootstrap)"
    fi
else
    echo "INFO: $BR has no .git; skipping base-branding pull"
fi
