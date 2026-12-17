#!/bin/bash
#
# test-ci-run-playbook.sh
#
# scripts/ci/run-playbook.sh, the one ansible-playbook call of 'Run Playbooks' and of the
# hot redeploy (#42), with a stub ansible-playbook that records its argv and environment.
# Checks:
#   1. the portal inventory, its extras and passwords when present, and every data hub's
#      inventory (#397: without them the hubs are silently dropped);
#   2. --limit docker_compose, auto_deploy, and LA_CI_EXTRA_VARS as one JSON argument
#      (a value with a space intact); an empty or {} LA_CI_EXTRA_VARS adds nothing;
#   3. the roles path, profile_tasks and the deploy-warnings file emptied beforehand;
#   4. the log markers scripts/profile-build-log.py splits on: the deploy's, and with
#      --hot the redeploy's;
#   5. ansible-playbook's exit status is the script's;
#   6. each run's wall time is printed (DEPLOY-TIMING) and recorded in
#      $WORKSPACE/deploy-timings.txt, failed runs too: the deploy starts the file, the
#      hot redeploy adds to it (#22);
#   8. inventories/testing/ci-defaults.ini always follows the portal's and the hubs';
#      LA_CI_INVENTORY_OVERLAY adds inventories/testing/overlays/<name>.ini as the LAST -i,
#      after the CI defaults; an unknown or malformed name fails before ansible runs; empty
#      adds nothing;
#   7. scripts/ci/deploy-timings.sh turns that file into the build's one-line summary.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-run-playbook.sh

set -uo pipefail
# The Jenkinsfile exports these for the real run (a manual INVENTORY_OVERLAY build
# sets LA_CI_INVENTORY_OVERLAY); each check below sets what it tests itself.
unset LA_CI_INVENTORY_OVERLAY LA_CI_EXTRA_VARS

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

P="$T/lademo"; I="$P/lademo-inventories"
mkdir -p "$I" "$P/hub1-inventories" "$T/venv/bin" "$T/ws"
touch "$I/lademo-inventory.ini" "$I/lademo-local-passwords.ini" "$P/hub1-inventories/hub1-inventory.ini"
cat > "$T/venv/bin/ansible-playbook" <<'STUB'
#!/bin/bash
[ "$1" = --version ] && { echo "ansible-playbook [core 2.17.0]"; exit 0; }
printf '%s\n' "$@" > "$ARGV"
env | grep -E '^(ANSIBLE_ROLES_PATH|ANSIBLE_CALLBACKS_ENABLED|LA_COMPOSE_DEPLOY_WARNINGS)=' > "$ENVF"
[ -e "$LA_COMPOSE_DEPLOY_WARNINGS" ] && echo stale-warnings-present >> "$ENVF"
exit "${ANSIBLE_RC:-0}"
STUB
chmod +x "$T/venv/bin/ansible-playbook"
export ARGV="$T/argv" ENVF="$T/env" VENV_DIR="$T/venv" INVENTORY_DIR="$I" INVENTORY_PARENT_DIR="$P" WORKSPACE="$T/ws"
RP="$REPO_DIR/scripts/ci/run-playbook.sh"

echo old > "$T/ws/deploy-warnings.txt"
out="$(LA_CI_EXTRA_VARS='{"skip_services": ["sds static"], "x": 1}' bash "$RP" --playbook playbooks/site.yml --auto-deploy true 2>&1)" \
    || bad "deploy run failed: $out"
want="playbooks/site.yml
-i
$I/lademo-inventory.ini
-i
$I/lademo-local-passwords.ini
-i
$P/hub1-inventories/hub1-inventory.ini
-i
$REPO_DIR/inventories/testing/ci-defaults.ini
--limit
docker_compose
--extra-vars
auto_deploy=true
--extra-vars
{\"skip_services\": [\"sds static\"], \"x\": 1}
-v"
[[ "$(cat "$ARGV")" == "$want" ]] || bad "argv differs:
$(diff <(echo "$want") "$ARGV")"
grep -qx "ANSIBLE_ROLES_PATH=$REPO_DIR/ala-install/ansible/roles:$REPO_DIR/roles" "$ENVF" || bad "roles path: $(cat "$ENVF")"
grep -q 'ANSIBLE_CALLBACKS_ENABLED=.*profile_tasks' "$ENVF" || bad "profile_tasks not enabled"
grep -qx "LA_COMPOSE_DEPLOY_WARNINGS=$T/ws/deploy-warnings.txt" "$ENVF" || bad "deploy warnings file not exported"
grep -q stale-warnings-present "$ENVF" && bad "the previous run's deploy warnings were not removed"
grep -q '^Running playbook against docker_compose' <<<"$out" || bad "deploy marker missing"
grep -q 'redeploy-test' <<<"$out" && bad "the deploy printed the redeploy marker"

for ev in '' '{}'; do
    LA_CI_EXTRA_VARS="$ev" bash "$RP" --playbook playbooks/config-gen.yml --auto-deploy false >/dev/null 2>&1
    (( $(grep -c -- '--extra-vars' "$ARGV") == 1 )) || bad "LA_CI_EXTRA_VARS='$ev' still added an --extra-vars"
done

# 8. the inventory overlay
LA_CI_INVENTORY_OVERLAY=auth-apikey-off bash "$RP" --playbook playbooks/site.yml --auto-deploy true >/dev/null 2>&1 \
    || bad "overlay auth-apikey-off: run failed"
invs="$(grep -A1 -x -- '-i' "$ARGV" | grep -v -x -- '-i' | grep -v -x -- '--')"
[[ "$(tail -2 <<<"$invs")" == "$REPO_DIR/inventories/testing/ci-defaults.ini
$REPO_DIR/inventories/testing/overlays/auth-apikey-off.ini" ]] \
    || bad "the overlay is not the last inventory, right after the CI defaults: $(cat "$ARGV")"
rm -f "$ARGV"
for o in no-such-overlay '../lademo' 'A B'; do
    LA_CI_INVENTORY_OVERLAY="$o" bash "$RP" --playbook playbooks/site.yml --auto-deploy true >/dev/null 2>&1 \
        && bad "overlay '$o' did not fail"
    [ -e "$ARGV" ] && { bad "overlay '$o' still ran ansible-playbook"; rm -f "$ARGV"; }
done
LA_CI_INVENTORY_OVERLAY= bash "$RP" --playbook playbooks/site.yml --auto-deploy true >/dev/null 2>&1
grep -q overlays "$ARGV" && bad "an empty overlay still added an inventory"
grep -qx "$REPO_DIR/inventories/testing/ci-defaults.ini" "$ARGV" || bad "an empty overlay dropped the CI defaults"

out="$(bash "$RP" --playbook playbooks/site.yml --auto-deploy true --hot 2>&1)"
grep -q '^\[redeploy-test\] Re-running playbooks/site.yml over the live stack' <<<"$out" || bad "--hot: redeploy marker missing"
grep -q '^Running playbook against docker_compose' <<<"$out" && bad "--hot printed the deploy marker (the profiler would mix the runs)"

ANSIBLE_RC=4 bash "$RP" --playbook playbooks/site.yml --auto-deploy true >/dev/null 2>&1; rc=$?
(( rc == 4 )) || bad "exit status $rc, want ansible-playbook's 4"

# --- durations (#22) ---
TF="$T/ws/deploy-timings.txt"
echo 'run=stale seconds=1 rc=0' > "$TF"
CLEAN_MACHINE=true bash "$RP" --playbook playbooks/site.yml --auto-deploy true > "$T/out" 2>&1
grep -qE '^DEPLOY-TIMING run=deploy seconds=[0-9]+ rc=0 clean_machine=true$' "$T/out" || bad "deploy timing line: $(grep TIMING "$T/out")"
grep -q stale "$TF" && bad "the deploy did not start a fresh timings file"
ANSIBLE_RC=2 bash "$RP" --playbook playbooks/site.yml --auto-deploy true --hot > "$T/out" 2>&1
grep -qE '^DEPLOY-TIMING run=hot-redeploy seconds=[0-9]+ rc=2' "$T/out" || bad "failed hot redeploy not timed: $(grep TIMING "$T/out")"
(( $(wc -l < "$TF") == 2 )) || bad "timings file: $(cat "$TF")"
printf 'run=deploy seconds=4452 rc=0 clean_machine=true\nrun=hot-redeploy seconds=190 rc=0 clean_machine=true\n' > "$TF"
sum="$(bash "$REPO_DIR/scripts/ci/deploy-timings.sh" "$TF")"
[[ "$sum" == "cold deploy 74m12s, hot redeploy 3m10s" ]] || bad "summary: '$sum'"
printf 'run=deploy seconds=600 rc=0 clean_machine=false\nrun=hot-redeploy seconds=61 rc=2 clean_machine=false\n' > "$TF"
sum="$(bash "$REPO_DIR/scripts/ci/deploy-timings.sh" "$TF")"
[[ "$sum" == "deploy over kept data 10m00s, hot redeploy 1m01s (failed)" ]] || bad "summary without clean machine / failed: '$sum'"
[[ -z "$(bash "$REPO_DIR/scripts/ci/deploy-timings.sh" "$T/none.txt")" ]] || bad "a missing file printed a summary"

if (( fail )); then exit 1; fi
echo "[PASS] run-playbook.sh: all inventories and hubs, extra vars as one argument, env, markers, exit status, durations"
