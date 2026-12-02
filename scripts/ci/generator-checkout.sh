#!/bin/bash
#
# generator-checkout.sh BRANCH
#
# The 'Update dependencies' stage (#42): a clean checkout of generator-living-atlas at
# origin/BRANCH in GENERATOR_DIR, cloned from GENERATOR_GIT_URL the first time. Its
# SHA decides whether a build redeploys, and a non-master BRANCH is what the inventories
# are generated with (scripts/ci/regenerate-inventories.sh).
#
# Reads GENERATOR_DIR and GENERATOR_GIT_URL from the job's environment.
set -eu

branch="${1:?usage: $0 BRANCH}"
: "${GENERATOR_DIR:?}" "${GENERATOR_GIT_URL:?}"

if [ ! -d "$GENERATOR_DIR/.git" ]; then
    rm -rf "$GENERATOR_DIR"
    git clone "$GENERATOR_GIT_URL" "$GENERATOR_DIR"
elif [ -d "$GENERATOR_DIR/node_modules" ]; then
    # Aggressively clean node_modules BEFORE git operations (read-only files in it
    # stop `git clean`).
    echo "Pre-cleaning node_modules in generator-living-atlas..."
    chmod -R u+w "$GENERATOR_DIR/node_modules" 2>/dev/null || true
    rm -rf "$GENERATOR_DIR/node_modules"
fi
cd "$GENERATOR_DIR"
git fetch --prune origin
# -f: a tracked file left modified (an npm run, a hand edit on the agent) otherwise
# aborts the checkout, and with it every later build, until someone cleans it by hand.
git checkout -f -B "$branch" "origin/$branch"
git reset --hard "origin/$branch"
git clean -fdx
