#!/bin/bash
#
# test-ci-config-url-baseline.sh
#
# scripts/ci/config-url-baseline.sh (#42), in a fixture repo whose renderer and
# config-baseline.py are stubs. Checks:
#   1. every generated inventory is passed to the offline render, with ansible from the
#      deploy venv first on PATH;
#   2. the default topology checks config-baseline.json, a variant with its own file
#      checks that one, a variant without one falls back to the default;
#   3. the ala-hosts check runs too, and a failing check fails the stage.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-config-url-baseline.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

R="$T/repo"; mkdir -p "$R/scripts" "$R/topologies" "$T/inv" "$T/venv/bin"
touch "$R/config-baseline.json" "$R/topologies/2host.config-baseline.json" "$T/inv/a.ini" "$T/inv/b.ini"
printf '#!/bin/bash\necho "render $* PATH0=${PATH%%%%:*}" >> "$CALLS"\n' > "$R/scripts/render-properties-offline.sh"
printf '#!/bin/bash\necho "baseline $*" >> "$CALLS"\n[ "$1" = "${FAIL_ON:-}" ] && exit 1\nexit 0\n' > "$R/scripts/config-baseline.py"
chmod +x "$R/scripts/"*
export CALLS="$T/calls" LA_CI_REPO="$R" INVENTORY_DIR="$T/inv" VENV_DIR="$T/venv"
run() { : > "$CALLS"; bash "$REPO_DIR/scripts/ci/config-url-baseline.sh" "$1" >/dev/null 2>&1; }

run default || bad "default: failed"
grep -q -- "--inventory $T/inv/a.ini --inventory $T/inv/b.ini --no-all-fallback --output " "$CALLS" || bad "inventories not all passed to the render: $(cat "$CALLS")"
grep -q "PATH0=$T/venv/bin" "$CALLS" || bad "the deploy venv is not first on PATH"
grep -q 'baseline check --from .* --baseline config-baseline.json$' "$CALLS" || bad "default: not checked against config-baseline.json"
grep -q '^baseline ala-hosts --from ' "$CALLS" || bad "ala-hosts check did not run"

run 2host || bad "2host: failed"
grep -q -- '--baseline topologies/2host.config-baseline.json$' "$CALLS" || bad "2host: its own baseline not used"
run 1host || bad "1host: failed"
grep -q -- '--baseline config-baseline.json$' "$CALLS" || bad "1host (no own file): did not fall back to the default baseline"

FAIL_ON=check run default && bad "a failing URL check did not fail the stage"
FAIL_ON=ala-hosts run default && bad "a failing ala-hosts check did not fail the stage"

if (( fail )); then exit 1; fi
echo "[PASS] config-url-baseline.sh: all inventories, venv on PATH, variant baseline or default, both checks fatal"
