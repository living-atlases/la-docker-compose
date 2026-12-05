#!/bin/bash
#
# test-ci-hot-redeploy.sh
#
# The hot redeploy test, moved out of the Jenkinsfile (#42): the host half
# (scripts/ci/host-redeploy-probe.sh) and the verdict (scripts/ci/redeploy-judge.py).
#   redeploy-judge.py on fixture reports:
#     1. a clean report passes; one DOWN probe sample fails, SLOW and BLIP ones do not;
#     2. a lost file canary, a lost MySQL row fail; no la_mysql on the host is fine;
#     3. a container recreated without a reason fails, naming it; the reasons (#22):
#        it was unhealthy before (the redeploy heals it), or its compose definition
#        changed (config-hash label), shown with the old and new hash; a stopped one
#        fails too;
#     4. a report with nothing in it fails (a host that never reported is not a pass);
#   host-redeploy-probe.sh start + finish against a stub docker, curl and sudo, in temp
#   dirs standing in for /data and /tmp:
#     5. the round trip yields a report the judge passes, with probe samples in it;
#     6. a container replaced in between is caught; nothing is left behind afterwards.
# Offline, ~5 s.
#
# Usage: bash scripts/test-ci-hot-redeploy.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JUDGE="$REPO_DIR/scripts/ci/redeploy-judge.py"
PROBE="$REPO_DIR/scripts/ci/host-redeploy-probe.sh"
T="$(mktemp -d)"
trap 'touch "$T/state/redeploy-probe.stop" 2>/dev/null; sleep 0.3; rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

# --- the verdict -------------------------------------------------------------------------
base='before la_cas c1 healthy h1
before la_collectory c2 unhealthy h2
before la_nginx c3 none h3
before la_biocache-hub c4 healthy h4
after la_cas c1 h1
after la_collectory c9 h2
after la_nginx c3 h3
after la_biocache-hub c8 h4new
probe 10:00:00 OK 0
probe 10:00:01 SLOW 28
canary-file present
canary-mysql 1'
judge() { printf '%s\n' "$1" > "$T/r"; python3 "$JUDGE" "$T/r" > "$T/out"; }

judge "$base" || bad "a clean report failed: $(cat "$T/out")"
grep -q 'RECREATED: la_collectory (was unhealthy before' "$T/out" || bad "an unhealthy-before recreate not shown with its reason: $(cat "$T/out")"
grep -q 'RECREATED: la_biocache-hub (its definition changed: config-hash h4 -> h4new)' "$T/out" || bad "a definition change not shown as the reason: $(cat "$T/out")"
grep -q 'containers: 4 before, 2 recreated with a reason, 0 without' "$T/out" || bad "recreate summary: $(cat "$T/out")"
grep -q '0 down (refused/reset) / 0 blip / 1 slow' "$T/out" || bad "probe summary: $(cat "$T/out")"

judge "$base
probe 10:00:02 DOWN 7" && bad "a DOWN probe sample passed"
grep -q '10:00:02 DOWN 7' "$T/out" || bad "the DOWN sample is not shown"

judge "${base/canary-file present/canary-file missing}" && bad "a lost file canary passed"
judge "${base/canary-mysql 1/canary-mysql 0}" && bad "a lost MySQL canary passed"
judge "${base/canary-mysql 1/canary-mysql absent}" || bad "no la_mysql on the host failed"

judge "${base/after la_cas c1 h1/after la_cas c7 h1}" && bad "a healthy container recreated with the same definition passed"
grep -q 'FAIL: container la_cas was recreated without a reason (now c7, was c1, same definition)' "$T/out" || bad "recreate message: $(cat "$T/out")"
judge "${base/after la_cas c1 h1/}" && bad "a healthy container stopped passed"
grep -q 'FAIL: container la_cas was stopped' "$T/out" || bad "stopped message: $(cat "$T/out")"

judge "$base
probe 10:00:03 BLIP 16" || bad "a BLIP (failed once, served on the immediate retry) failed the test: $(cat "$T/out")"
grep -q '0 down (refused/reset) / 1 blip' "$T/out" && grep -q '10:00:03 BLIP 16' "$T/out" ||
  bad "a BLIP is not counted and shown: $(cat "$T/out")"

judge "" && bad "an empty report passed"

# --- the host half, against stubs ---------------------------------------------------------
mkdir -p "$T/bin" "$T/data" "$T/state"
cat > "$T/bin/sudo" <<'STUB'
#!/bin/bash
exec "$@"
STUB
cat > "$T/bin/docker" <<'STUB'
#!/bin/bash
case "$1" in
  ps) case "$*" in *'{{.ID}}'*) cat "$T/containers" ;; *) cut -d' ' -f1 "$T/containers" ;; esac ;;
  inspect) case "$*" in *config-hash*) echo "hash-$4" ;; *) echo healthy ;; esac ;;
  exec) case "$*" in *"SELECT COUNT"*) echo 1 ;; esac ;;
esac
STUB
# curl answers with the exit codes listed in $T/curl-rcs, one per call, then 0.
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
f="$T/curl-rcs"; [ -s "$f" ] || exit 0
rc=$(head -1 "$f"); sed -i 1d "$f"; exit "$rc"
STUB
chmod +x "$T/bin/"*
export T PATH="$T/bin:$PATH" LA_CI_DATA_DIR="$T/data" LA_CI_STATE_DIR="$T/state" \
       LA_CI_PROBE_INTERVAL=0.1 LA_CI_PROBE_SETTLE=0.3
printf 'la_mysql m1\nla_nginx n1\n' > "$T/containers"

bash "$PROBE" start > "$T/start.out" 2>&1 || bad "start failed: $(cat "$T/start.out")"
[[ -f "$T/data/.redeploy-canary" ]] || bad "start: file canary not written"
sleep 0.5
bash "$PROBE" finish > "$T/report" 2>/dev/null || bad "finish failed"
python3 "$JUDGE" "$T/report" > "$T/out" || bad "round trip report failed the judge: $(cat "$T/out")"
grep -q '^probe .* OK 0$' "$T/report" || bad "no probe samples in the report"
grep -qx 'before la_nginx n1 healthy hash-la_nginx' "$T/report" || bad "before snapshot (with config-hash) missing: $(cat "$T/report")"
grep -qx 'after la_nginx n1 hash-la_nginx' "$T/report" || bad "after snapshot (with config-hash) missing: $(cat "$T/report")"
# A graceful reload can drop one HTTP/2 request (curl 16, GOAWAY) while nginx keeps accepting:
# the probe retries at once and logs that as BLIP; a failure that persists stays DOWN (#573).
for case in "16 0:BLIP 16" "16 16:DOWN 16" "7 7:DOWN 7"; do
  rcs=${case%%:*}; want=${case#*:}
  sudo rm -f "$T/state/redeploy-probe.stop" "$T/state/redeploy-probe.log"
  printf '%s\n' $rcs > "$T/curl-rcs"
  bash "$PROBE" start >/dev/null 2>&1; sleep 0.5; bash "$PROBE" finish > "$T/report2" 2>/dev/null
  grep -q "^probe .* $want$" "$T/report2" || bad "curl rcs '$rcs' should log '$want': $(grep '^probe' "$T/report2" | head -3)"
done
: > "$T/curl-rcs"
left="$(ls -A "$T/data" "$T/state" | grep -v '^$' | grep -v ':$' | tr '\n' ' ')"
[[ -z "$left" ]] || bad "left behind after finish: $left"

bash "$PROBE" start >/dev/null 2>&1
printf 'la_mysql m1\nla_nginx n2\n' > "$T/containers"
bash "$PROBE" finish > "$T/report" 2>/dev/null
python3 "$JUDGE" "$T/report" > "$T/out" && bad "nginx replaced between start and finish passed"

if (( fail )); then exit 1; fi
echo "[PASS] hot redeploy: verdict rules on fixtures, host start/finish round trip, replaced container caught, no traces left"
