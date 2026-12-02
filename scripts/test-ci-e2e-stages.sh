#!/bin/bash
#
# test-ci-e2e-stages.sh
#
# The e2e stage scripts moved out of the Jenkinsfile (#42), against stub ssh, scp, docker
# and git in a fixture repo whose harnesses are stubs too, and a fixture
# local-passwords.ini with example values. What each pins down:
#   species-groups-baseline.sh  the group file is taken from the host that HAS it, not
#                               the first one (#383); no host with it is a pass;
#   host-airflow-ingest.sh      the medium dataset when it downloads, the fixture when it
#                               does not; --blocking either way (#338);
#   bie-import.sh               credentials reach the host only in the copied env file,
#                               never on a command line; no passwords file or no speciesWs
#                               fails; host-bie-import.sh exports the file and removes it;
#   cypress-smoke.sh            the run is marked first; credentials passed to docker by
#                               name only; the pull retried once after removing the image;
#   publish-e2e-results.sh      only results newer than the run's mark are published;
#   collect-hub-logs.sh         never fails, and drops the files of absent containers;
#   spatial-playwright.sh       clones REF, the hub URL from the manifest, login by name.
# Offline, ~1 s.
#
# Usage: bash scripts/test-ci-e2e-stages.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

# Fixture repo: the real scripts/ci, stub harnesses.
R="$T/repo"; mkdir -p "$R/scripts" "$R/e2e/fixtures/dr-test" "$R/e2e/fixtures/bie-taxonomy" "$T/bin" "$T/ws/e2e" "$T/inv"
ln -s "$REPO_DIR/scripts/ci" "$R/scripts/ci"
for s in validate-species-groups.sh e2e-airflow-ingest.sh e2e-airflow-lib.sh fetch-medium-dwca.sh e2e-bie-import.sh; do
    printf '#!/bin/bash\necho "%s $* E2E_TARGETS=${E2E_TARGETS:-}" >> "$CALLS"\n' "$s" > "$R/scripts/$s"
done
cat > "$T/inv/lademo-local-passwords.ini" <<'INI'
cas_first_admin_email = admin@example.org
bie_index_client_id = bie-client
bie_index_client_secret = bie-Secret-Example
# random password: Adm1n-Example-Pass
INI
echo '{"auth": "https://auth.example.org/cas", "services": {"speciesWs": "https://species-ws.example.org", "spatial": "https://spatial.example.org/"}}' > "$T/targets.json"

# ssh: `cat X` serves the fixture manifest or a host's groups file; `bash -s` runs stdin
# locally (what on-host.sh sends); `docker ...` runs the stub docker; mkdir is only recorded.
cat > "$T/bin/ssh" <<'STUB'
#!/bin/bash
args=("$@"); while [ $# -gt 0 ]; do case "$1" in -o) shift 2 ;; *) break ;; esac; done
host=$1; shift; cmd="$*"
echo "ssh $host $cmd" >> "$CALLS"
case "$cmd" in
  *e2e-targets.json) cat "$T/targets.json" ;;
  *groups.json) [ -f "$T/groups-on-$host" ] && cat "$T/groups-on-$host" || exit 1 ;;
  mkdir*) ;;
  docker*) eval "$cmd" ;;
  "bash -s --"*) eval "LA_CI_INGEST_DIR=$T/ingest LA_CI_BIE_DIR=$T/bie LA_CI_BIE_HARNESS=$T/repo/scripts/e2e-bie-import.sh bash -s -- ${cmd#bash -s --}" ;;
esac
STUB
cat > "$T/bin/scp" <<'STUB'
#!/bin/bash
echo "scp $*" >> "$CALLS"
for a in "$@"; do case "$a" in */tmp.*|/tmp/*) [ -f "$a" ] && { mkdir -p "$T/bie"; cp "$a" "$T/bie/env"; cp -p "$a" "$T/bie-env-seen"; } ;; esac; done
STUB
cat > "$T/bin/docker" <<'STUB'
#!/bin/bash
echo "docker $*" >> "$CALLS"
case "$1" in
  pull) n=$(( $(cat "$T/pulls" 2>/dev/null || echo 0) + 1 )); echo $n > "$T/pulls"; [ "$n" -gt "${PULL_FAILS:-0}" ] ;;
  run) env | grep -E '^(CYPRESS_|E2E_)' | sort > "$T/docker-env" ;;
  logs) [ "$4" = la_bie-hub ] && { echo "Error: No such container: la_bie-hub"; exit 1; }; echo "hub log line" ;;
esac
STUB
printf '#!/bin/bash\necho "git $*" >> "$CALLS"\nmkdir -p "${@: -1}/e2e"\n' > "$T/bin/git"
chmod +x "$T/bin/"* "$R/scripts/"*.sh
export T PATH="$T/bin:$PATH" CALLS="$T/calls" LA_CI_REPO="$R" WORKSPACE="$T/ws" INVENTORY_DIR="$T/inv"
C="$REPO_DIR/scripts/ci"
reset() { : > "$CALLS"; rm -f "$T/pulls" "$T/docker-env"; }

# --- species groups ----------------------------------------------------------------------
reset; echo '{"Birds":[]}' > "$T/groups-on-ci-host-2.example.org"
bash "$C/species-groups-baseline.sh" ci-host-1.example.org ci-host-2.example.org ci-host-3.example.org > "$T/out" 2>&1 || bad "species groups: failed: $(tail -3 "$T/out")"
grep -q 'taken from ci-host-2.example.org' "$T/out" || bad "species groups: not taken from the host that has it"
grep -q "^validate-species-groups.sh --groups $T/ws/deployed-groups.json --reference ala-install/ansible/roles/namematching-service/files/groups.json E2E_TARGETS=$T/ws/e2e-targets.json" "$CALLS" \
    || bad "species groups: validator not called on the deployed file with --reference: $(grep validate "$CALLS")"
grep -q 'ssh ci-host-3' "$CALLS" && bad "species groups: kept looking after finding it"
reset; rm -f "$T"/groups-on-*
bash "$C/species-groups-baseline.sh" ci-host-1.example.org ci-host-2.example.org > "$T/out" 2>&1 || bad "species groups: no host with the file failed"
grep -q 'not deployed in this topology' "$T/out" || bad "species groups: no-file message missing"

# --- airflow ingest (agent copy + host half) -------------------------------------------------
mkdir -p "$T/ingest"; cp "$R/scripts/e2e-airflow-ingest.sh" "$T/ingest/"
printf '#!/bin/bash\n[ -n "${NO_MEDIUM:-}" ] && exit 1; echo /tmp/medium.zip\n' > "$T/ingest/fetch-medium-dwca.sh"
reset
bash "$C/airflow-ingest.sh" ci-host-2.example.org true > "$T/out" 2>&1 || bad "airflow: failed: $(tail -3 "$T/out")"
grep -q "^scp .*e2e-airflow-ingest.sh .*e2e-airflow-lib.sh .*fetch-medium-dwca.sh ci-host-2.example.org:/tmp/ingest-e2e/" "$CALLS" || bad "airflow: harness not copied"
grep -q "^scp .*-r .*fixtures/dr-test ci-host-2.example.org:/tmp/ingest-e2e/" "$CALLS" || bad "airflow: fixture not copied"
grep -q '^e2e-airflow-ingest.sh --blocking' "$CALLS" || bad "airflow: harness not run --blocking"
reset
LA_CI_INGEST_DIR="$T/ingest" NO_MEDIUM=1 bash "$C/host-airflow-ingest.sh" true > "$T/out" 2>&1 || bad "airflow: fallback run failed"
grep -q 'falling back to the 8-record fixture' "$T/out" || bad "airflow: fallback not announced"

# --- bie import ----------------------------------------------------------------------------
reset; mkdir -p "$T/bie"
bash "$C/bie-import.sh" ci-host-3.example.org > "$T/out" 2>&1 || bad "bie: failed: $(tail -3 "$T/out")"
grep -q -e 'bie-Secret-Example' -e 'Adm1n-Example-Pass' "$CALLS" && bad "bie: a credential appeared on a command line"
grep -q -e 'bie-Secret-Example' -e 'Adm1n-Example-Pass' "$T/out" && bad "bie: a credential was printed"
grep -q '^e2e-bie-import.sh --blocking' "$CALLS" || bad "bie: harness not run --blocking"
[[ -f "$T/bie/env" ]] && bad "bie: the host's env file was not removed"
grep -qx 'CAS_TOKEN_URL=https://auth.example.org/cas/oidc/oidcAccessToken' "$T/bie-env-seen" || bad "bie: token URL not in the env file"
grep -qx 'BIE_ADMIN_PASS=Adm1n-Example-Pass' "$T/bie-env-seen" && grep -qx 'BIE_CLIENT_SECRET=bie-Secret-Example' "$T/bie-env-seen" \
    || bad "bie: credentials not in the env file"
[[ "$(stat -c %a "$T/bie-env-seen")" == 600 ]] || bad "bie: env file mode $(stat -c %a "$T/bie-env-seen"), want 600"
env_seen=$(LA_CI_BIE_DIR="$T/bie2" bash -c 'mkdir -p "$LA_CI_BIE_DIR"; printf "A=1\nB=x=y\n\n" > "$LA_CI_BIE_DIR/env"; LA_CI_BIE_HARNESS=/dev/null bash '"$C"'/host-bie-import.sh; ls "$LA_CI_BIE_DIR"' 2>&1)
[[ -z "$env_seen" ]] || bad "host-bie-import.sh left its env file: $env_seen"
mv "$T/inv/lademo-local-passwords.ini" "$T/pw.bak"
reset; bash "$C/bie-import.sh" ci-host-3.example.org >/dev/null 2>&1 && bad "bie: no passwords file passed"
mv "$T/pw.bak" "$T/inv/lademo-local-passwords.ini"
cp "$T/targets.json" "$T/t.bak"; echo '{"auth": "https://auth.example.org/cas", "services": {}}' > "$T/targets.json"
reset; bash "$C/bie-import.sh" ci-host-3.example.org >/dev/null 2>&1 && bad "bie: no speciesWs in the manifest passed"
mv "$T/t.bak" "$T/targets.json"

# --- cypress ---------------------------------------------------------------------------------
reset; PULL_FAILS=1 ENABLE_AUTH_TESTS=false RUN_LISTS_SEED=true BIE_HAS_DATA=true \
    bash "$C/cypress-smoke.sh" ci-host-1.example.org > "$T/out" 2>&1 || bad "cypress: failed: $(tail -3 "$T/out")"
[[ -f "$T/ws/e2e/.run-started" ]] || bad "cypress: run not marked"
grep -q '^docker rmi -f cypress/browsers:latest' "$CALLS" || bad "cypress: a failed pull did not remove the image and retry"
run="$(grep '^docker run' "$CALLS")"
grep -q -e 'Adm1n-Example-Pass' -e 'admin@example.org' <<<"$run" && bad "cypress: a credential on the docker command line"
for want in '-e CYPRESS_LADEMO_PASSWORD ' '-e CYPRESS_ENABLE_AUTH_TESTS=false' '-e CYPRESS_ENABLE_MUTATION_TESTS=true' '-e CYPRESS_BIE_HAS_DATA=true' "rm -rf /e2e/results; npm ci && npx cypress run"; do
    [[ "$run" == *"$want"* ]] || bad "cypress: docker run lacks '$want'"
done
grep -qx 'CYPRESS_LADEMO_PASSWORD=Adm1n-Example-Pass' "$T/docker-env" || bad "cypress: login password not in the environment (lists seed on)"
grep -qx 'CYPRESS_DOWNLOAD_EMAIL=admin@example.org' "$T/docker-env" || bad "cypress: download email not set"
reset; ENABLE_AUTH_TESTS=false RUN_LISTS_SEED=false bash "$C/cypress-smoke.sh" ci-host-1.example.org >/dev/null 2>&1
grep -q '^CYPRESS_LADEMO_PASSWORD=.' "$T/docker-env" && bad "cypress: login password set with auth and lists both off"

# --- results, logs ------------------------------------------------------------------------------
E="$T/pub"; mkdir -p "$E/results"; touch "$E/results/old.xml"; sleep 1.1; touch "$E/.run-started"; sleep 1.1; touch "$E/results/new.xml"
bash "$C/publish-e2e-results.sh" "$E" >/dev/null
[[ "$(ls "$E/results-fresh")" == new.xml ]] || bad "publish: published $(ls "$E/results-fresh" | tr '\n' ' ')"
rm -f "$E/.run-started"; bash "$C/publish-e2e-results.sh" "$E" >/dev/null
[[ -z "$(ls "$E/results-fresh")" ]] || bad "publish: without a run mark it still published"

reset; bash "$C/collect-hub-logs.sh" "$T/logs" ci-host-1.example.org || bad "logs: failed"
[[ -f "$T/logs/ci-host-1.example.org-la_biocache-hub.log" ]] || bad "logs: present container's log missing"
[[ -f "$T/logs/ci-host-1.example.org-la_bie-hub.log" ]] && bad "logs: absent container left a file"

# --- spatial ---------------------------------------------------------------------------------------
reset; bash "$C/spatial-playwright.sh" test/e2e-playwright ci-host-1.example.org > "$T/out" 2>&1 || bad "spatial: failed: $(tail -3 "$T/out")"
grep -q '^git clone -q --depth 1 --branch test/e2e-playwright https://github.com/living-atlases/spatial-hub.git' "$CALLS" || bad "spatial: REF not cloned"
grep -q '^docker run .*-e BASE_URL=https://spatial.example.org -e E2E_REMOTE=1' "$CALLS" || bad "spatial: hub URL (trailing / stripped) not passed: $(grep '^docker run' "$CALLS")"
grep -q 'Adm1n-Example-Pass' "$CALLS" && bad "spatial: password on a command line"
grep -qx 'E2E_PASSWORD=Adm1n-Example-Pass' "$T/docker-env" || bad "spatial: login password not in the environment"

if (( fail )); then exit 1; fi
echo "[PASS] e2e stages: groups from the right host, ingest fallback, bie credentials only in a removed file, cypress/spatial by name, fresh results only, logs never fatal"
