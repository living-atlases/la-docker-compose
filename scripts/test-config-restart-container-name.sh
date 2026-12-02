#!/usr/bin/env bash
# The apply phase of the config-change restart used to look for the container by the name
# la_<service>. namematching's container is la_namematching_service, so the lookup never
# found it, printed "SKIP no-container" on every deploy, and a corrected groups.json stayed
# on disk while the service kept serving the old groups from memory (#456: every bird still
# tagged "Fishes" after the right file had been deployed). The id must come from compose.
# Runs the real restart step (roles/la-compose/files/la-compose-apply.sh) against a stand-in docker.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"; pass=0; fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }

# The restart is la-compose-apply.sh's restart step (#44), for the role and the bundle alike:
# give it the state a detect step leaves (the changed service, the pre-up epoch) and run it.
APPLY="$ROOT/roles/la-compose/files/la-compose-apply.sh"
mkdir -p "$tmp/cd" "$tmp/state"
# compose knows the real container; its name is NOT la_<service>
cat > "$tmp/bin/docker" <<EOF
#!/bin/bash
echo "\$*" >>"$tmp/calls"
case "\$*" in
  "compose ps -q namematching-service") echo cid-nm ;;
  "inspect -f {{.State.StartedAt}} cid-nm") echo 2020-01-01T00:00:00Z ;;
  "inspect -f {{.State.StartedAt}} la_namematching-service") exit 1 ;;   # the guessed name never existed
  "compose ps -q biocache-service") exit 1 ;;                            # not on this host: "no such service"
  "compose restart"*) ;;
  "ps --filter name=^la_nginx\$ --filter status=running -q") ;;          # no nginx on this host
esac
exit 0
EOF
chmod +x "$tmp/bin/docker"
run() {
  echo "$1" >"$tmp/state/config-changed"; echo 2000000000 >"$tmp/state/preup-epoch"; : >"$tmp/state/config-hashes.now"
  PATH="$tmp/bin:$PATH" bash "$APPLY" restart --compose-dir "$tmp/cd" --state-dir "$tmp/state" 2>&1 | sed "s/^$1: //;s/ (config changed)//"
}

out=$(run namematching-service)
[ "$out" = RESTARTED ] && ok "the container is found through compose, by service name, not by guessing la_<svc>" || bad "namematching: $out"
grep -qx 'compose restart namematching-service' "$tmp/calls" && ok "it restarts the compose service" || bad "no compose restart call"

: > "$tmp/calls"
out=$(run biocache-service)
[ "$out" = "SKIP no-container" ] && ok "a service with no container on this host is skipped" || bad "absent service: $out"
grep -q 'compose restart' "$tmp/calls" && bad "restarted a service that has no container" || ok "and nothing is restarted"

# a container compose up has just recreated is not restarted a second time
sed -i 's/2020-01-01T00:00:00Z/2099-01-01T00:00:00Z/' "$tmp/bin/docker"; : > "$tmp/calls"
out=$(run namematching-service)
[ "$out" = "SKIP recreated-by-compose-up" ] && ok "a container recreated by compose up is left alone" || bad "recreated: $out"

# The task itself must survive Ansible's argument splitting (#457 died on a free-form shell body
# with "unbalanced jinja2 block or quotes", which no shell-level test sees). Run the real task
# against the same stand-in docker: la_x has no container => "SKIP no-container".
if command -v ansible-playbook >/dev/null 2>&1; then
  echo la_x >"$tmp/state/config-changed"; : >"$tmp/state/config-hashes.now"
  cat > "$tmp/pb.yml" <<PB
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    la_compose_apply_cmd: [bash, "$APPLY"]
    la_compose_apply_args: [--compose-dir, "$tmp/cd", --state-dir, "$tmp/state"]
  tasks:
    - ansible.builtin.include_tasks: $ROOT/roles/la-compose/tasks/config-restart-apply.yml
PB
  res=$(PATH="$tmp/bin:$PATH" ANSIBLE_BECOME=false ansible-playbook "$tmp/pb.yml" 2>&1)
  grep -q 'failed at splitting arguments' <<<"$res" && bad "ansible cannot split the restart task" || ok "ansible parses the restart task"
  grep -q 'la_x: SKIP no-container' <<<"$res" && ok "and runs it" || bad "restart task did not run: $res"
else
  echo "skip ansible-playbook not installed"
fi
echo "== $pass passed, $fail failed"; [ "$fail" -eq 0 ]
