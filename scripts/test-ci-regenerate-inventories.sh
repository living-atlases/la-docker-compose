#!/bin/bash
#
# test-ci-regenerate-inventories.sh
#
# scripts/ci/regenerate-inventories.sh (#42), with a stub node (npm and the yo replay)
# and a stub apply-topology.py in a fixture repo. What it pins down:
#   1. a non-default TOPOLOGY backs the la-toolkit .yo-rc up ONCE and derives the variant
#      from that backup, with each extra host's address from ssh -G;
#   2. a second non-default build keeps the first backup (variants never compound);
#   3. the next default build puts the backup back and removes it;
#   4. GENERATOR_BRANCH other than master installs the checked-out generator over the
#      npm release; master does not;
#   5. a replay that writes no inventory fails the stage;
#   6. a replayed branding tree that is not a git checkout is skipped, not fatal.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-regenerate-inventories.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGEN="$REPO_DIR/scripts/ci/regenerate-inventories.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

R="$T/repo"; mkdir -p "$R/scripts" "$R/topologies" "$T/node/bin" "$T/node/lib/node_modules/npm/bin" "$T/bin"
touch "$R/topologies/2host.placement.json"
cat > "$R/scripts/apply-topology.py" <<'STUB'
import sys
open(sys.argv[0] + ".calls", "a").write(" ".join(sys.argv[1:]) + "\n")
if sys.argv[1] == "apply":
    out = sys.argv[sys.argv.index("--out") + 1]
    base = open(sys.argv[sys.argv.index("--base") + 1]).read()
    open(out, "w").write("variant-of:" + base)
STUB
cat > "$T/node/bin/node" <<'STUB'
#!/bin/bash
case "$1" in
  */npm-cli.js) shift; echo "npm $*" >> "$CALLS" ;;
  ./node_modules/yo/lib/cli.js) echo "replay $(cat .yo-rc.json)" >> "$CALLS"
      [ -n "${NO_INVENTORY:-}" ] || { mkdir -p "$INVENTORY_DIR"; touch "$INVENTORY_DIR/lademo-inventory.ini"; }
      mkdir -p lademo-branding ;;
  -e) echo x ;;
esac
STUB
printf '#!/bin/bash\n[ "$1" = -G ] && echo "hostname 192.0.2.4"\n' > "$T/bin/ssh"
chmod +x "$T/node/bin/node" "$T/bin/ssh"
P="$T/lademo"
export PATH="$T/node/bin:$T/bin:$PATH" CALLS="$T/calls" LA_CI_REPO="$R" \
       INVENTORY_PARENT_DIR="$P" INVENTORY_DIR="$P/lademo-inventories" GENERATOR_DIR="$T/gen" \
       EXTRA_TARGET_HOSTS="ci-host-4.example.org"
mkdir -p "$P"; echo toolkit > "$P/.yo-rc.json"
run() { : > "$CALLS"; rm -f "$R/scripts/apply-topology.py.calls"; bash "$REGEN" "$@" > "$T/out" 2>&1; }

run 2host master || bad "2host: failed: $(tail -3 "$T/out")"
[[ "$(cat "$P/.yo-rc.json.la-toolkit-base" 2>/dev/null)" == toolkit ]] || bad "2host: la-toolkit .yo-rc not backed up"
grep -qx 'replay variant-of:toolkit' "$CALLS" || bad "2host: the replay did not run on the variant of the base"
grep -q -- '--extra-host ci-host-4.example.org:192.0.2.4' "$R/scripts/apply-topology.py.calls" || bad "2host: extra host not passed with its ssh -G address"
grep -q 'npm install --no-audit --no-fund --no-save' "$CALLS" && bad "master: the checked-out generator was installed"
grep -q 'has no .git; skipping base-branding pull' "$T/out" || bad "a non-git branding tree was not skipped"

run 2host feature-x || bad "2host again: failed"
[[ "$(cat "$P/.yo-rc.json.la-toolkit-base")" == toolkit ]] || bad "2host again: backup overwritten (variants compound)"
grep -qx 'replay variant-of:toolkit' "$CALLS" || bad "2host again: the variant was not derived from the pristine base"
grep -qx "npm install --no-audit --no-fund --no-save $T/gen" "$CALLS" || bad "feature-x: the checked-out generator not installed"

run default master || bad "default: failed"
[[ -f "$P/.yo-rc.json.la-toolkit-base" ]] && bad "default: backup left behind"
[[ "$(cat "$P/.yo-rc.json")" == toolkit ]] || bad "default: la-toolkit .yo-rc not restored"
grep -qx 'replay toolkit' "$CALLS" || bad "default: the replay did not run on the restored .yo-rc"

rm -rf "$P/lademo-inventories"
NO_INVENTORY=1 run default master && bad "a replay that wrote no inventory passed"

if (( fail )); then exit 1; fi
echo "[PASS] regenerate-inventories.sh: one backup, variants from the base, restore on default, branch generator, missing inventory fatal"
