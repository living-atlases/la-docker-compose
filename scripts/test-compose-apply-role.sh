#!/usr/bin/env bash
# The role's half of #44: the real tasks that call roles/la-compose/files/la-compose-apply.sh
# (apply-tools.yml, the cleanup and up tasks of main.yml, heal, gate, branding, pull, health),
# extracted by name and run through Ansible with the real role defaults against a shimmed
# `docker` and wait-for-health.sh. scripts/test-compose-apply.sh covers the steps themselves;
# this one, that the argv the role builds reaches them as meant:
#   1. production: no `down`, `up --no-recreate`, the health wait with the default knobs and
#      budget; the applier and its helpers were copied to <compose dir>/.la-apply;
#   2. docker_force_recreate (outside production): `down`, then `up --force-recreate`;
#   3. branding with images missing bakes the targets; empty lists survive the argv;
#   4. the gate stops the play on a lost running service, and allow_service_removal lets it by.
# ~20 s, no Docker, no root.
set -u
cd "$(dirname "$0")/.."
repo=$PWD
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-$(command -v ansible-playbook || echo .venv-molecule/bin/ansible-playbook)}
PY="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}python3"  # needs PyYAML
command -v "$PY" >/dev/null || PY=python3
pass=0 failed=0
ok() { printf '[PASS] %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf '[FAIL] %s\n' "$*" >&2; failed=$((failed + 1)); }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# role_path/../../scripts/wait-for-health.sh is what apply-tools.yml copies: the shim.
mkdir -p "$tmp/roles/ap/tasks" "$tmp/scripts" "$tmp/bin" "$tmp/cd"
ln -s "$repo/roles/la-compose/defaults" "$tmp/roles/ap/defaults"
ln -s "$repo/roles/la-compose/files" "$tmp/roles/ap/files"
cat >"$tmp/scripts/wait-for-health.sh" <<EOF
#!/bin/sh
echo "health \$* rounds=\$CONVERGE_ROUNDS ct=\$CONVERGE_TIMEOUT sw=\$CONVERGE_SETTLE_WAITS" >>"$tmp/calls"
EOF
cat >"$tmp/bin/docker" <<EOF
#!/bin/bash
echo "\$*" >>"$tmp/calls"
case "\$*" in
  "compose config --format json") echo '{"services": {"app": {"image": "example/app:1.0"}}}' ;;
  "compose config --services") echo app ;;
  "compose ps --services --status=running") cat "$tmp/running" ;;
  "image inspect "*) exit 1 ;;
esac
exit 0
EOF
chmod +x "$tmp/bin/docker" "$tmp/scripts/wait-for-health.sh"

"$PY" - "$repo/roles/la-compose/tasks" "$tmp/roles/ap/tasks/main.yml" <<'PY' || { echo "[FAIL] could not extract the role's tasks" >&2; exit 1; }
import sys, yaml
src, out = sys.argv[1:3]
def walk(tasks):
    for t in tasks or []:
        yield t
        for k in ("block", "rescue", "always"):
            yield from walk(t.get(k))
def named(f, *names):
    found = {t.get("name"): t for t in walk(yaml.safe_load(open(f"{src}/{f}")))}
    missing = [n for n in names if n not in found]
    if missing:
        sys.exit(f"{f}: no task named {missing}")
    return [found[n] for n in names]
def strip(t):  # the deploy-flow gates (auto_deploy, render_only...) are not under test
    t = dict(t); t.pop("when", None); return t
tasks = list(yaml.safe_load(open(f"{src}/apply-tools.yml")))
tasks += named("main.yml", "Clean up compose state before redeployment (down only with docker_force_recreate)")
tasks += yaml.safe_load(open(f"{src}/pre-deploy-container-cleanup.yml"))
tasks += yaml.safe_load(open(f"{src}/validate-service-consistency.yml"))
tasks += named("build-images.yml", "Bake the site-specific branding images", "Pull Docker images")
tasks += named("main.yml", "Start Docker Compose services")
tasks += named("validate-post-deploy.yml", "Run health check with custom timeout")
open(out, "w").write(yaml.safe_dump([strip(t) for t in tasks], sort_keys=False))
PY
cat >"$tmp/play.yml" <<'PLAY'
- hosts: localhost
  connection: local
  gather_facts: false
  roles: [ap]
PLAY
run() {  # expect ok|fail, extra ansible-playbook args...
  local want=$1 rc=0; shift
  : >"$tmp/calls"
  PATH="$tmp/bin:$PATH" ANSIBLE_ROLES_PATH="$tmp/roles" ANSIBLE_LOCALHOST_WARNING=false RETRY_DELAY=0 \
    "$ANSIBLE_PLAYBOOK" -i localhost, "$tmp/play.yml" -e ansible_become=false \
    -e 'ansible_python_interpreter={{ ansible_playbook_python }}' -e docker_compose_data_dir="$tmp/cd" \
    -e docker_registry=docker.io -e '{"services_enabled": ["branding"]}' "$@" >"$tmp/log" 2>&1 || rc=$?
  if [ "$want" = ok ] && [ "$rc" -ne 0 ]; then bad "want ok, play failed ($*): $(tail -20 "$tmp/log")"; return 1; fi
  if [ "$want" = fail ] && [ "$rc" -eq 0 ]; then bad "want a failure, play passed: $*"; return 1; fi
  return 0
}
called() { grep -qx -- "$1" "$tmp/calls"; }
echo app >"$tmp/running"

if run ok -e la_env=production -e '{"branding_bake_targets": ["branding"], "branding_images": ["branding-builder:abc"]}'; then
  [ -x "$tmp/cd/.la-apply/la-compose-apply.sh" ] && [ -f "$tmp/cd/.la-apply/recreate-drifted-services.sh" ] &&
    [ -f "$tmp/cd/.la-apply/wait-for-health.sh" ] && ok "apply-tools.yml copies the applier and its helpers" ||
    bad "the applier is not in $tmp/cd/.la-apply"
  called 'compose up -d --remove-orphans --no-recreate' && ! grep -q 'down\|force-recreate' "$tmp/calls" &&
    ok "production: no down, up --no-recreate" || bad "production up: $(cat "$tmp/calls")"
  called "health --compose-dir $tmp/cd --timeout 720 --check-interval 5 rounds=4 ct=900 sw=2" &&
    ok "health: wait-for-health.sh with the role's default knobs" || bad "health: $(grep health "$tmp/calls")"
  called 'buildx bake -f docker-bake.hcl branding' && ok "branding: a missing image is baked" ||
    bad "branding: $(grep buildx "$tmp/calls")"
  called 'compose pull --quiet --policy missing app' && ok "pull: the pullable services, --policy missing" ||
    bad "pull: $(grep pull "$tmp/calls")"
fi
run ok -e la_env=ci -e docker_force_recreate=true &&
  called 'compose down --remove-orphans' && called 'compose up -d --remove-orphans --force-recreate' &&
  ok "docker_force_recreate: down, then up --force-recreate" || bad "force: $(cat "$tmp/calls")"
run ok -e la_env=ci && ! grep -q buildx "$tmp/calls" &&
  ok "branding: empty target and image lists survive the argv" || bad "empty branding: $(grep -i branding "$tmp/log" | tail -5)"
printf 'app\nold\n' >"$tmp/running"
run fail -e la_env=ci && grep -q 'SAFETY GATE' "$tmp/log" && ! grep -q 'compose up' "$tmp/calls" &&
  ok "gate: a lost running service stops the play before up" || bad "gate: $(grep -c . "$tmp/calls")"
run ok -e la_env=ci -e allow_service_removal=true && called 'compose up -d --remove-orphans --no-recreate' &&
  ok "gate: allow_service_removal lets it by" || bad "gate allowed"

echo "== $pass passed, $failed failed"
[ "$failed" -eq 0 ]
