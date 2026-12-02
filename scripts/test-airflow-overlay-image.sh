#!/usr/bin/env bash
# The Airflow NO-AWS overlay (roles/la-compose/tasks/main.yml, block "Airflow overlay")
# ran `up -d --build` on the pipelines host on every deploy (10 min in #551) and was
# failed_when: false, so a failure never reached the build result. Runs the real overlay
# tasks against a shimmed `docker` that records its argv:
#   1. airflow_overlay_image_repo emptied: the host build is the fallback (`up -d --build`);
#   2. by default (the published livingatlases/la-airflow-overlay): `pull`, then
#      `up -d --no-build`; nothing is ever built;
#   3. a failing pull or up leaves the play green but writes the reason, one line per
#      host, to la_compose_deploy_warnings_file (controller side), which the Jenkinsfile
#      turns into UNSTABLE; the missing-submodule skip goes there too;
#   4. no warnings file configured: nothing is written;
#   5. drift: the published tag is pinned to the Dockerfile's content, so editing the
#      Dockerfile without bumping airflow_overlay_image_version goes red here;
#   6. the deploy (scripts/ci/run-playbook.sh) exports the warnings file, and the
#      Jenkinsfile reads it back after each run.
# ~15s, no Docker, no root.
set -eu
cd "$(dirname "$0")/.."
ROOT="$PWD"
ANSIBLE_PLAYBOOK="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}ansible-playbook"
command -v "$ANSIBLE_PLAYBOOK" >/dev/null || ANSIBLE_PLAYBOOK=ansible-playbook
PY="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}python3"  # needs PyYAML
command -v "$PY" >/dev/null || PY=python3
PYARG='ansible_python_interpreter={{ ansible_playbook_python }}'

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# --- 5. drift guard ----------------------------------------------------------------
# When Dockerfile.airflow changes, make the same change in la-docker-images
# (services/la-airflow-overlay/Dockerfile), bump the version there and in
# airflow_overlay_image_version (roles/la-compose/defaults/main.yml), publish the new tag,
# then update both lines here.
DOCKERFILE_SHA256=a909018a993d2c349666dc169b9e19169dd65ad009ebc4114a4713c69a89b3e0
DOCKERFILE_VERSION=2.10.3-1
# Comments and blank lines are left out: they change no layer, so they need no new tag.
got_sha="$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' overlay/pipelines-airflow/compose/Dockerfile.airflow |
  sha256sum | cut -d' ' -f1)"
got_version="$("$PY" -c 'import yaml,sys; print(yaml.safe_load(open(sys.argv[1]))["airflow_overlay_image_version"])' \
  roles/la-compose/defaults/main.yml 2>/dev/null || echo MISSING)"
[ "$got_version" = "$DOCKERFILE_VERSION" ] ||
  fail "airflow_overlay_image_version is '$got_version', expected $DOCKERFILE_VERSION (see the comment above)"
[ "$got_sha" = "$DOCKERFILE_SHA256" ] ||
  fail "Dockerfile.airflow changed (sha256 $got_sha) without a new airflow_overlay_image_version: bump it, publish the tag and update this test"
pass "the published tag ($DOCKERFILE_VERSION) matches Dockerfile.airflow"

# The compose file names the image (shared by the three Airflow services) from the env.
grep -q 'image: \${AIRFLOW_OVERLAY_IMAGE:-' overlay/pipelines-airflow/compose/docker-compose.airflow.yml ||
  fail "docker-compose.airflow.yml does not take its image from AIRFLOW_OVERLAY_IMAGE"
pass "the overlay compose takes its image from AIRFLOW_OVERLAY_IMAGE"

# --- extract the overlay tasks -------------------------------------------------------
"$PY" - "$ROOT/roles/la-compose/tasks/main.yml" "$tmp/tasks.yml" <<'PY'
import sys, yaml
src, out = sys.argv[1:3]
want = [
    "Airflow: record the overlay skip as a deploy warning",
    "Airflow: pull the published overlay image",
    "Airflow: start the NO-AWS overlay on the pipelines host",
    "Airflow: report overlay start result",
    "Airflow: record the overlay failure as a deploy warning",
]
found = {}
def walk(ts):
    for t in ts or []:
        if not isinstance(t, dict):
            continue
        if t.get("name") in want:
            found[t["name"]] = t
        for k in ("block", "rescue", "always"):
            walk(t.get(k))
walk(yaml.safe_load(open(src)))
missing = [n for n in want if n not in found]
if missing:
    sys.exit("missing overlay tasks in %s: %s" % (src, missing))
open(out, "w").write(yaml.safe_dump([found[n] for n in want], sort_keys=False))
PY

mkdir -p "$tmp/bin" "$tmp/data/overlay/pipelines-airflow/compose"
cat >"$tmp/bin/docker" <<SH
#!/bin/sh
echo "\$* [AIRFLOW_OVERLAY_IMAGE=\${AIRFLOW_OVERLAY_IMAGE:-}]" >>"$tmp/calls"
case "\$*" in
  "image inspect "*) [ -n "\${SHIM_HAVE_IMAGE:-}" ] ;  exit \$? ;;
  "pull "*) [ -z "\${SHIM_FAIL_PULL:-}" ] || { echo "pull access denied for la-airflow-overlay" >&2; exit 1; } ;;
  *" up "*) [ -z "\${SHIM_FAIL_UP:-}" ] || { echo "dependency failed to start: airflow-init" >&2; exit 1; } ;;
esac
exit 0
SH
chmod +x "$tmp/bin/docker"

cat >"$tmp/play.yml" <<YML
- hosts: pipelines-host
  connection: local
  gather_facts: false
  # The role's real defaults (airflow_overlay_image, la_compose_deploy_warnings_file);
  # the -e below win over them.
  vars_files:
    - $ROOT/roles/la-compose/defaults/main.yml
  tasks:
    - ansible.builtin.include_tasks: $tmp/tasks.yml
YML
cat >"$tmp/inv.ini" <<INI
pipelines-host ansible_connection=local
INI
run() {
  : >"$tmp/calls"
  rm -f "$tmp/warnings"
  PATH="$tmp/bin:$PATH" ANSIBLE_LOCALHOST_WARNING=false "$ANSIBLE_PLAYBOOK" -i "$tmp/inv.ini" -e "$PYARG" \
    "$tmp/play.yml" -e ansible_become=false -e "docker_compose_data_dir=$tmp/data" \
    -e '{"airflow_dags_src": {"stat": {"exists": true}}}' "$@" >"$tmp/run.log" 2>&1 ||
    { cat "$tmp/run.log" >&2; fail "playbook failed (the overlay must never fail the deploy)"; }
}
WARN="la_compose_deploy_warnings_file=$tmp/warnings"
IMG="airflow_overlay_image_repo=livingatlases/la-airflow-overlay"

# --- 1. fallback: host build (airflow_overlay_image_repo emptied) ---------------------
run -e "$WARN" -e airflow_overlay_image_repo=
grep -q 'up -d --build' "$tmp/calls" || fail "no image: expected 'up -d --build', got: $(cat "$tmp/calls")"
! grep -q ' pull ' "$tmp/calls" || fail "no image: nothing to pull, got: $(cat "$tmp/calls")"
[ ! -s "$tmp/warnings" ] || fail "no image, overlay up: unexpected warning $(cat "$tmp/warnings")"
pass "with airflow_overlay_image_repo emptied the overlay is still built on the host"

# --- 2. image: pull, then up without building ----------------------------------------
want_img="livingatlases/la-airflow-overlay:$DOCKERFILE_VERSION"
# No -e for the repo: the role's default is the published image (la-docker-images).
run -e "$WARN"
expected="image inspect $want_img [AIRFLOW_OVERLAY_IMAGE=]
pull $want_img [AIRFLOW_OVERLAY_IMAGE=]
compose -f docker-compose.airflow.yml -f docker-compose.airflow.override.yml up -d --no-build [AIRFLOW_OVERLAY_IMAGE=$want_img]"
[ "$(cat "$tmp/calls")" = "$expected" ] || fail "image: expected
$expected
got
$(cat "$tmp/calls")"
[ ! -s "$tmp/warnings" ] || fail "image, overlay up: unexpected warning $(cat "$tmp/warnings")"
pass "by default the deploy pulls livingatlases/la-airflow-overlay and builds nothing"

SHIM_HAVE_IMAGE=1 run -e "$WARN" -e "$IMG"
grep -q '^pull ' "$tmp/calls" && fail "pinned tag already present was pulled again: $(cat "$tmp/calls")"
grep -q 'up -d --no-build' "$tmp/calls" || fail "image present: no up: $(cat "$tmp/calls")"
pass "a pinned tag already on the host is not pulled again"

SHIM_HAVE_IMAGE=1 run -e "$WARN" -e "$IMG" -e la_compose_pull_policy=always
[ "$(sed -n 1p "$tmp/calls")" = "pull $want_img [AIRFLOW_OVERLAY_IMAGE=]" ] ||
  fail "la_compose_pull_policy=always not honoured: $(cat "$tmp/calls")"
pass "la_compose_pull_policy=always re-pulls the overlay image"

# --- 3. failures are recorded, never fatal --------------------------------------------
SHIM_FAIL_PULL=1 run -e "$WARN" -e "$IMG"
grep -q ' up ' "$tmp/calls" && fail "pull failed but up ran anyway: $(cat "$tmp/calls")"
grep -q '^pipelines-host: Airflow overlay .*pull access denied' "$tmp/warnings" 2>/dev/null ||
  fail "a failed pull left no warning: $(cat "$tmp/warnings" 2>/dev/null)"
pass "a failed pull is recorded as a deploy warning with its reason, and up is not attempted"

SHIM_FAIL_UP=1 run -e "$WARN" -e airflow_overlay_image_repo=
grep -q '^pipelines-host: Airflow overlay .*dependency failed to start' "$tmp/warnings" 2>/dev/null ||
  fail "a failed up left no warning: $(cat "$tmp/warnings" 2>/dev/null)"
[ "$(wc -l <"$tmp/warnings")" -eq 1 ] || fail "expected one warning line, got: $(cat "$tmp/warnings")"
pass "a failed up is recorded as one warning line with its reason"

run -e "$WARN" -e '{"airflow_dags_src": {"stat": {"exists": false}}}'
grep -q '^pipelines-host: Airflow overlay .*submodule' "$tmp/warnings" 2>/dev/null ||
  fail "the missing-submodule skip left no warning: $(cat "$tmp/warnings" 2>/dev/null)"
[ ! -s "$tmp/calls" ] || fail "skipped overlay still ran docker: $(cat "$tmp/calls")"
pass "use_airflow without the pipelines-airflow submodule is a warning, not a silent skip"

# --- 4. no warnings file: nothing written ----------------------------------------------
SHIM_FAIL_UP=1 run -e la_compose_deploy_warnings_file=
[ ! -e "$tmp/warnings" ] || fail "warnings written with no file configured"
pass "without la_compose_deploy_warnings_file a failure is only reported in the log"

# --- 6. the Jenkinsfile reads the warnings back ----------------------------------------
"$PY" - "$ROOT/Jenkinsfile" "$ROOT/scripts/ci/run-playbook.sh" <<'PY' || fail "Jenkinsfile does not turn deploy warnings into UNSTABLE"
import re, sys
j = open(sys.argv[1]).read()
rp = open(sys.argv[2]).read()
# Both playbook runs (deploy and hot redeploy) go through scripts/ci/run-playbook.sh (#42),
# which exports the warnings file before ansible-playbook...
calls = [m.start() for m in re.finditer(r"scripts/ci/run-playbook\.sh --playbook", j)]
assert len(calls) >= 2, calls
exp, run = rp.find("export LA_COMPOSE_DEPLOY_WARNINGS="), rp.find('ansible-playbook "$playbook"')
assert 0 <= exp < run, "run-playbook.sh does not export LA_COMPOSE_DEPLOY_WARNINGS before ansible-playbook"
# ...and the Jenkinsfile reads it back after each.
for pos in calls:
    tail = j[pos:pos + 1500]
    assert "reportDeployWarnings(" in tail, "no reportDeployWarnings() after %d" % pos
fn = re.search(r"def reportDeployWarnings\(.*?\n}\n", j, re.S)
assert fn and "unstable(" in fn.group(0), "reportDeployWarnings() must call unstable()"
PY
grep -q "lookup('ansible.builtin.env', 'LA_COMPOSE_DEPLOY_WARNINGS'" roles/la-compose/defaults/main.yml ||
  fail "la_compose_deploy_warnings_file does not default to the LA_COMPOSE_DEPLOY_WARNINGS env"
pass "the Jenkinsfile marks the build UNSTABLE with the recorded deploy warnings"
echo "All checks passed."
