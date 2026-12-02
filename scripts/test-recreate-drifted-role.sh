#!/usr/bin/env bash
# roles/la-compose/tasks/recreate-drifted.yml, the role's half of docker_recreate_services
# (TASK-131), without hosts: the real task file against a fake recreate-drifted-services.sh
# (next to the real la-compose-apply.sh) that records its arguments and answers like the real one.
#   - empty: no --only; production gets no --running, ci does;
#   - "a,b" and a YAML list both reach the script as --only a,b;
#   - the script's exit 3 (a requested service still drifted) fails the play;
#   - a name no host has fails the play; under --limit (part of the portal) it is not judged;
#   - the drift left behind is surfaced as the script's WARN lines.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-$(command -v ansible-playbook || echo .venv-molecule/bin/ansible-playbook)}
pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; [ -f "$tmp/log" ] && tail -30 "$tmp/log" >&2; exit 1; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
[ -f "$repo/roles/la-compose/tasks/recreate-drifted.yml" ] || { fail "tasks/recreate-drifted.yml does not exist"; }
mkdir -p "$tmp/roles/rd/tasks" "$tmp/cd/.la-apply"
ln -s "$repo/roles/la-compose/defaults" "$tmp/roles/rd/defaults"
ln -s "$repo/roles/la-compose/tasks/recreate-drifted.yml" "$tmp/roles/rd/tasks/main.yml"
# The role runs the real applier (la_compose_apply_dir defaults to <compose dir>/.la-apply),
# which runs the recreate-drifted-services.sh next to it: this fake one.
cp "$repo/roles/la-compose/files/la-compose-apply.sh" "$tmp/cd/.la-apply/"
cat >"$tmp/cd/.la-apply/recreate-drifted-services.sh" <<'SH'
#!/bin/bash
echo "ARGS $*" >>"$RD_CALLS"
only=""; while [ $# -gt 0 ]; do [ "$1" = --only ] && only=$2; shift; done
for s in ${only//,/ }; do
  case " $RD_HERE " in *" $s "*) echo "present $s" ;; *) echo "requested $s: not in this project" ;; esac
done
[ -n "${RD_LEFT:-}" ] && echo "WARN: --no-recreate left changed service definitions unapplied: $RD_LEFT"
echo "recreated 0"
exit "${RD_RC:-0}"
SH
cat >"$tmp/play.yml" <<'PLAY'
- hosts: docker_compose
  gather_facts: false
  roles: [rd]
PLAY
printf '[docker_compose]\nh1 ansible_connection=local ansible_become=false ansible_python_interpreter=%s\nh2 ansible_connection=local ansible_become=false ansible_python_interpreter=%s\n' \
  "$(command -v python3)" "$(command -v python3)" >"$tmp/inv.ini"

run() {  # expect ok|fail, extra ansible-playbook args...
  local want=$1 rc=0; shift
  : >"$tmp/calls"
  RD_CALLS="$tmp/calls" "$ANSIBLE_PLAYBOOK" -i "$tmp/inv.ini" "$tmp/play.yml" \
    -e docker_compose_data_dir="$tmp/cd" "$@" >"$tmp/log" 2>&1 || rc=$?
  if [ "$want" = ok ] && [ "$rc" -ne 0 ]; then fail "want ok, play failed: $*"; fi
  if [ "$want" = fail ] && [ "$rc" -eq 0 ]; then fail "want a failure, play passed: $*"; fi
  return 0
}

export RD_HERE="collectory alerts"
run ok -e la_env=production
[ "$(grep -c '^ARGS $' "$tmp/calls")" = 2 ] || fail "production without the variable: $(cat "$tmp/calls")"
run ok -e la_env=ci
grep -qx 'ARGS --running' "$tmp/calls" || fail "ci without the variable: $(cat "$tmp/calls")"
pass "no docker_recreate_services: no --only; --running only outside production"

run ok -e la_env=production -e docker_recreate_services=collectory,alerts
[ "$(grep -cx 'ARGS --only collectory,alerts' "$tmp/calls")" = 2 ] || fail "a,b: $(cat "$tmp/calls")"
run ok -e la_env=production -e '{"docker_recreate_services": ["collectory", " alerts"]}'
[ "$(grep -cx 'ARGS --only collectory,alerts' "$tmp/calls")" = 2 ] || fail "list: $(cat "$tmp/calls")"
pass "\"a,b\" and a YAML list reach the script as --only a,b, in production too"

RD_RC=3 run fail -e la_env=production -e docker_recreate_services=collectory
pass "a requested service still drifted (exit 3) fails the deploy"

run fail -e la_env=production -e docker_recreate_services=collectory,colectory
grep -q 'docker_recreate_services: colectory is not a service of any host' "$tmp/log" || fail "no message for the unknown name"
RD_HERE="" run ok -e la_env=production -e docker_recreate_services=collectory --limit h1
pass "a name no host has fails the deploy; under --limit it is not judged"

RD_LEFT="biocache-hub" run ok -e la_env=production
grep -q 'WARN: --no-recreate left changed service definitions unapplied: biocache-hub' "$tmp/log" ||
  fail "the drift warning is not surfaced"
pass "the drift left behind is surfaced"
