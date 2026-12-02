#!/bin/bash
#
# test-ci-generator.sh
#
# The two generator stages, moved out of the Jenkinsfile (#42):
#   scripts/ci/generator-checkout.sh, against a real local git origin:
#     1. a first run clones; a later run checks out origin/BRANCH even after the branch
#        moved, and throws away local changes, untracked files and node_modules;
#   scripts/ci/generator-deps.sh, with a stub node whose bundled npm records its calls:
#     2. `npm ci` with a lockfile, `npm install` without, both with --ignore-scripts;
#     3. no yeoman-generator afterwards fails the stage.
# Offline, ~1 s.
#
# Usage: bash scripts/test-ci-generator.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }
g() { git -c user.email=ci@example.org -c user.name=ci -c init.defaultBranch=master "$@" >/dev/null 2>&1; }

# --- checkout --------------------------------------------------------------------------
g init "$T/origin"
echo one > "$T/origin/f"; g -C "$T/origin" add f; g -C "$T/origin" commit -m one
g -C "$T/origin" checkout -b feature; echo feat > "$T/origin/f"; g -C "$T/origin" commit -am feat
g -C "$T/origin" checkout master
export GENERATOR_DIR="$T/gen" GENERATOR_GIT_URL="$T/origin"
bash "$REPO_DIR/scripts/ci/generator-checkout.sh" feature >/dev/null 2>&1 || bad "first run (clone) failed"
[[ "$(cat "$T/gen/f" 2>/dev/null)" == feat ]] || bad "first run: not on origin/feature"

g -C "$T/origin" checkout feature; echo feat2 > "$T/origin/f"; g -C "$T/origin" commit -am feat2
echo dirty > "$T/gen/f"; touch "$T/gen/untracked"; mkdir -p "$T/gen/node_modules/x"; chmod a-w "$T/gen/node_modules/x"
bash "$REPO_DIR/scripts/ci/generator-checkout.sh" feature >/dev/null 2>&1 || bad "second run failed"
[[ "$(cat "$T/gen/f")" == feat2 ]] || bad "second run: not at the new origin/feature tip"
[[ -e "$T/gen/untracked" || -e "$T/gen/node_modules" ]] && bad "untracked files or node_modules survived"

# --- deps ------------------------------------------------------------------------------
mkdir -p "$T/node/bin" "$T/node/lib/node_modules/npm/bin" "$T/g2"
cat > "$T/node/bin/node" <<'STUB'
#!/bin/bash
case "$1" in
  -v) echo v22.0.0 ;;
  -e) echo 1.2.3 ;;
  */npm-cli.js) shift; echo "npm $*" >> "$CALLS"
      [ "$1" = -v ] && echo 10.0.0
      { [ "$1" = ci ] || [ "$1" = install ]; } && [ -z "${NO_YEOMAN:-}" ] && mkdir -p node_modules/yeoman-generator ;;
esac
exit 0
STUB
chmod +x "$T/node/bin/node"
export PATH="$T/node/bin:$PATH" CALLS="$T/calls" GENERATOR_DIR="$T/g2"

: > "$CALLS"; touch "$T/g2/package-lock.json"
bash "$REPO_DIR/scripts/ci/generator-deps.sh" >/dev/null 2>&1 || bad "deps with a lockfile failed"
grep -qx 'npm ci --no-audit --no-fund --ignore-scripts' "$CALLS" || bad "lockfile: not npm ci --ignore-scripts: $(cat "$CALLS")"

: > "$CALLS"; rm -rf "$T/g2/package-lock.json" "$T/g2/node_modules"
bash "$REPO_DIR/scripts/ci/generator-deps.sh" >/dev/null 2>&1 || bad "deps without a lockfile failed"
grep -qx 'npm install --no-audit --no-fund --ignore-scripts' "$CALLS" || bad "no lockfile: not npm install --ignore-scripts"

rm -rf "$T/g2/node_modules"
NO_YEOMAN=1 bash "$REPO_DIR/scripts/ci/generator-deps.sh" >/dev/null 2>&1 && bad "no yeoman-generator did not fail the stage"

if (( fail )); then exit 1; fi
echo "[PASS] generator: clone, then a clean checkout of the moved branch tip; npm ci/install with --ignore-scripts; no yeoman fails"
