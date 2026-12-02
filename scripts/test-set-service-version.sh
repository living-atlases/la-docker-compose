#!/usr/bin/env bash
# run-tests: docker network
# scripts/set-service-version.sh (TASK-130): one service's version changes from the .env,
# without a render, and a later full deploy at the same version recreates nothing.
#
# 1. Round trip on the REAL docker-compose.env.j2 (no Docker): render the .env at
#    collectory_version=A, apply the script's .env edit for collectory_version=B, and compare
#    with a fresh render at B. Every *_JAVA_OPTS line must be identical: the template puts
#    -Dhttp.agent=collectory/<version> there, so editing only the image would still change
#    the env at the next deploy, and recreate the service for it. ala_hub's agent reads
#    ala_hub_version, not biocache_hub_version, and must not move.
# 2. On a Docker fixture shaped like the rendered project (image: ${<SVC>_IMAGE:-<default>}):
#    the service moves to the new tag and is healthy, the other container keeps its ID, a
#    fresh render at the new version has the same config-hash as the running container
#    (no recreate, no drift), a host without the service is a no-op, a .env-custom line that
#    wins is caught and the .env restored, and a derived variable is refused.
# 3. The ssh fan-out (with a fake ssh): each host gets the variable resolved by the controller.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
SCRIPT="$repo/scripts/set-service-version.sh"
PY="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}python3"
command -v "$PY" >/dev/null || PY=python3
pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }
[ -x "$SCRIPT" ] || fail "scripts/set-service-version.sh missing or not executable"

tmp=$(mktemp -d)
proj="la_test_setver_$$"
cleanup() { (cd "$tmp/cd" 2>/dev/null && docker compose down -v --remove-orphans >/dev/null 2>&1) || true; rm -rf "$tmp"; }
trap cleanup EXIT

# ---------------------------------------------------------------- 1. .env round trip
"$PY" - "$repo" "$tmp" <<'PY'
import sys
from jinja2 import ChainableUndefined, Environment, FileSystemLoader
repo, tmp = sys.argv[1:]
env = Environment(loader=FileSystemLoader(repo + "/roles/la-compose/templates"), undefined=ChainableUndefined)
env.filters["bool"] = lambda v: str(v).strip().lower() in ("true", "yes", "on", "1")
def render(cv, hv, out):
    s = env.get_template("docker-compose.env.j2").render(
        service_java_opts_dict={"collectory": "-Xmx2g -Xms1g", "ala_hub": "-Xmx2g -Xms1g"},
        docker_services_desc={"collectory": {"artifacts": "collectory", "log_config_filename": "logback.xml"},
                              "ala_hub": {"artifacts": "ala-hub", "log_config_filename": "logback.xml"}},
        service_extra_params={}, mysql_root_password="x", collectory_db_password="x",
        mongodb_root_password="x", mongodb_root_username="x", postgresql_password="x",
        vars={"collectory_version": cv, "ala_hub_version": hv, "biocache_hub_version": hv})
    open(out, "w").write(s)
render("6.3.0", "7.1.0", tmp + "/env-a")
render("6.3.1", "7.1.0", tmp + "/env-b")
PY
mkdir -p "$tmp/cd"
cp "$tmp/env-a" "$tmp/cd/.env"
cat >"$tmp/cd/docker-compose.yml" <<YML
name: $proj
services:
  collectory:
    image: \${COLLECTORY_IMAGE:-alpine:3.20}
    command: ["sleep", "3600"]
YML
# The .env edit alone: --no-pull and no container -> it stops at "no service runs here",
# so run the edit through a service that exists. Cheapest: a fixture compose project.
docker compose -f "$tmp/cd/docker-compose.yml" --env-file "$tmp/cd/.env" config -q 2>/dev/null ||
  fail "fixture compose project does not parse"
( cd "$tmp/cd" && docker compose up -d >/dev/null 2>&1 ) || { docker pull -q alpine:3.20 >/dev/null; (cd "$tmp/cd" && docker compose up -d >/dev/null); }
out=$(bash "$SCRIPT" --compose-dir "$tmp/cd" --env COLLECTORY_IMAGE --kind tag --no-pull --timeout 60 \
  collectory_version=6.3.1 2>&1) || true
"$PY" - "$tmp/cd/.env" "$tmp/env-b" <<'PY' || fail "JAVA_OPTS after the edit differ from a fresh render at the new version"
import sys
def opts(p):
    return {l.split("=", 1)[0]: l.split("=", 1)[1] for l in open(p).read().splitlines()
            if "_JAVA_OPTS=" in l and not l.startswith("#")}
a, b = opts(sys.argv[1]), opts(sys.argv[2])
assert a and a == b, (a, b)
assert "-Dhttp.agent=collectory/6.3.1" in a["COLLECTORY_JAVA_OPTS"], a
assert "-Dhttp.agent=ala_hub/7.1.0" in a["BIOCACHE_HUB_JAVA_OPTS"], a
PY
grep -qx 'COLLECTORY_IMAGE=alpine:6.3.1' "$tmp/cd/.env" || fail "COLLECTORY_IMAGE line not written: $(grep IMAGE "$tmp/cd/.env")"
pass "the .env after the edit has the JAVA_OPTS of a fresh render at the new version (http.agent moved, ala_hub's did not)"
[ "$(stat -c %a "$tmp/cd/.env")" = "$(stat -c %a "$tmp/env-a")" ] || fail ".env mode changed"
# A second change (the revert of a try, as on the CI) rewrites the same lines, comment too.
bash "$SCRIPT" --compose-dir "$tmp/cd" --env COLLECTORY_IMAGE --kind tag --no-pull --timeout 60 \
  collectory_version=6.3.2 >/dev/null 2>&1 || true
[ "$(grep -c '^COLLECTORY_IMAGE=' "$tmp/cd/.env")" = 1 ] && grep -qx 'COLLECTORY_IMAGE=alpine:6.3.2' "$tmp/cd/.env" ||
  fail "second change: $(grep IMAGE "$tmp/cd/.env")"
[ "$(grep -c '^# set-service-version.sh: ' "$tmp/cd/.env")" = 1 ] &&
  grep -q '^# set-service-version.sh: collectory_version=6.3.2\.' "$tmp/cd/.env" ||
  fail "second change left a stale comment: $(grep '^# set-service' "$tmp/cd/.env")"
pass "a second change rewrites the image line and its comment, without adding new ones"
(cd "$tmp/cd" && docker compose down -v >/dev/null 2>&1) || true

# ---------------------------------------------------------------- 2. Docker fixture
write() {  # default tag of a
  # Services in an included file, as the rendered project has them.
  printf 'name: %s\ninclude:\n  - ./services.yml\n' "$proj" >"$tmp/cd/docker-compose.yml"
  cat >"$tmp/cd/services.yml" <<YML
services:
  a:
    image: \${A_SVC_IMAGE:-alpine:$1}
    command: ["sleep", "3600"]
    healthcheck: {test: ["CMD", "true"], interval: 1s, retries: 3}
    stop_grace_period: 1s
  b:
    image: alpine:3.20
    command: ["sleep", "3600"]
    stop_grace_period: 1s
    # As la_pipelines: a variable in an included file's network list does not pass
    # config --no-interpolate, which failed the script on every host that runs pipelines.
    networks:
      - \${FIXTURE_NET:-default}
YML
}
printf 'COMPOSE_PROFILES=full\nA_SVC_JAVA_OPTS=-Xmx1g -Dhttp.agent=a_svc/3.20\n' >"$tmp/cd/.env"
chmod 600 "$tmp/cd/.env"
: >"$tmp/cd/.env-custom"
write 3.20
(cd "$tmp/cd" && docker compose up -d --wait >/dev/null 2>&1) || fail "fixture did not start"
a0=$(cd "$tmp/cd" && docker compose ps -q a); b0=$(cd "$tmp/cd" && docker compose ps -q b)

out=$(bash "$SCRIPT" --compose-dir "$tmp/cd" --env A_SVC_IMAGE --kind tag --timeout 120 a_svc_version=3.21 2>&1) ||
  fail "script failed: $out"
echo "$out" | grep -q "SET-VERSION .*services=a image=alpine:3.21 rc=0" || fail "no SET-VERSION line: $out"
a1=$(cd "$tmp/cd" && docker compose ps -q a)
[ "$a1" != "$a0" ] && [ "$(docker inspect -f '{{.Config.Image}}' "$a1")" = alpine:3.21 ] || fail "a was not moved to alpine:3.21"
[ "$(docker inspect -f '{{.State.Health.Status}}' "$a1")" = healthy ] || fail "a is not healthy"
[ "$(cd "$tmp/cd" && docker compose ps -q b)" = "$b0" ] || fail "b was recreated"
grep -q 'http.agent=a_svc/3.21' "$tmp/cd/.env" || fail "http.agent not moved with the version"
[ "$(stat -c %a "$tmp/cd/.env")" = 600 ] || fail ".env lost its 0600"
pass "the service moves to the new tag and is healthy; the other container keeps its ID"

# A fresh render at the new version: the default says 3.21 and the .env has no image line.
write 3.21
sed -i '/^A_SVC_IMAGE=/d; /^# set-service-version/d' "$tmp/cd/.env"
want=$(cd "$tmp/cd" && COMPOSE_ENV_FILES="$tmp/cd/.env,$tmp/cd/.env-custom" docker compose config --hash a | awk '{print $2}')
have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$a1")
[ "$want" = "$have" ] || fail "a full deploy at the new version would recreate a (config-hash $have -> $want)"
pass "a later deploy at the same version renders the same config-hash: nothing to recreate"

out=$(bash "$SCRIPT" --compose-dir "$tmp/cd" --env NOPE_IMAGE --kind tag nope_version=1 2>&1) || fail "no-op host failed: $out"
echo "$out" | grep -q SKIP || fail "a host without the service did not say SKIP: $out"
pass "a host without the service is a no-op"

echo 'A_SVC_IMAGE=alpine:3.19' >"$tmp/cd/.env-custom"
cp "$tmp/cd/.env" "$tmp/env-before"
if out=$(bash "$SCRIPT" --compose-dir "$tmp/cd" --env A_SVC_IMAGE --kind tag --no-pull a_svc_version=3.20 2>&1); then
  fail "a .env-custom override was not caught: $out"
fi
cmp -s "$tmp/env-before" "$tmp/cd/.env" || fail ".env not restored after the refusal"
[ "$(cd "$tmp/cd" && docker compose ps -q a)" = "$a1" ] || fail "a was touched although the change was refused"
pass "a .env-custom line that wins is caught, the .env restored, nothing touched"
: >"$tmp/cd/.env-custom"

if out=$(bash "$SCRIPT" --compose-dir "$tmp/cd" cassandra_version=5.0.7 2>&1); then fail "derived variable accepted: $out"; fi
echo "$out" | grep -q "full deploy\|inventory and deploy" || fail "derived refusal does not say why: $out"
pass "a variable that also picks the repository (cassandra_version) is refused"
if bash "$SCRIPT" --compose-dir "$tmp/cd" no_such_version=1 >/dev/null 2>&1; then fail "unknown variable accepted"; fi
pass "a variable that sets no image is refused"

# ---------------------------------------------------------------- 3. fan-out
mkdir -p "$tmp/bin"
cat >"$tmp/bin/fake-ssh" <<'SH'
#!/usr/bin/env bash
# fake-ssh [opts...] TARGET "sudo bash -s -- ARGS": record, then run it here without sudo.
while [ "${1#-}" != "$1" ]; do case "$1" in -o|-l) shift 2 ;; *) shift ;; esac; done
target=$1; shift
echo "$target $*" >>"$FAKE_SSH_LOG"
eval "${*/sudo /}"
SH
chmod +x "$tmp/bin/fake-ssh"
printf 'h1 user@h1\nh2 user@h2\n' >"$tmp/hosts"
rc=0; out=$(FAKE_SSH_LOG="$tmp/ssh.log" LA_SSH="$tmp/bin/fake-ssh" bash "$SCRIPT" --hosts "$tmp/hosts" \
  --compose-dir "$tmp/cd" --no-pull --timeout 60 collectory_version=6.3.2 2>&1) || rc=$?
[ "$(wc -l <"$tmp/ssh.log")" = 2 ] && grep -q '^user@h1 .*--env COLLECTORY_IMAGE --kind tag' "$tmp/ssh.log" ||
  fail "fan-out did not reach each host with the resolved variable: $(cat "$tmp/ssh.log")"
echo "$out" | grep -q '^\[h2\] SET-VERSION .*SKIP' || fail "host output not prefixed: $out"
[ "$rc" = 1 ] && echo "$out" | grep -q 'no host runs a service of COLLECTORY_IMAGE' ||
  fail "every host skipping ended rc=$rc, not a failure: $out"
pass "fan-out: every host gets the variable the controller resolved; all hosts skipping is a failure"

printf 'docker_service_images:\n  - {env: A_SVC_IMAGE, var: a_svc_version}\n' >"$tmp/table.yml"
out=$(LA_SERVICE_IMAGES_TABLE="$tmp/table.yml" FAKE_SSH_LOG="$tmp/ssh.log" LA_SSH="$tmp/bin/fake-ssh" bash "$SCRIPT" \
  --host h1 --compose-dir "$tmp/cd" --timeout 120 a_svc_version=3.20 2>&1) || fail "fan-out apply failed: $out"
echo "$out" | grep -q '^\[h1\] SET-VERSION .*services=a image=alpine:3.20 rc=0' || fail "fan-out did not apply: $out"
echo "$out" | grep -q 'a_svc_version=3.20' || fail "the inventory contract is not printed: $out"
pass "fan-out applies where the service runs and prints the inventory contract"

cp "$tmp/cd/.env" "$tmp/env-before"
if out=$(RETRY_DELAY=0 bash "$SCRIPT" --compose-dir "$tmp/cd" --env A_SVC_IMAGE --kind tag a_svc_version=0.0.0-does-not-exist 2>&1); then
  fail "a tag that does not exist was accepted: $out"
fi
cmp -s "$tmp/env-before" "$tmp/cd/.env" || fail ".env not restored after a failed pull"
pass "a failed pull (wrong tag) restores the .env"
