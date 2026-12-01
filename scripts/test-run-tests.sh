#!/bin/bash
#
# test-run-tests.sh
#
# scripts/run-tests.sh against a fixture tree: it finds tests by glob, fails on
# a failing one, tells a self-skip from a pass, leaves manual tests out unless
# named, runs serial tests alone and drops docker tests with --no-docker. No docker, ~2s.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNNER="$REPO_DIR/scripts/run-tests.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

errors=0
pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*"; errors=$((errors + 1)); }

mkdir -p "$work/scripts"
t() { printf '#!/bin/bash\n%s\n' "$2" >"$work/scripts/test-$1.sh"; }
t good    'echo fine'
t bad     'echo broken; exit 3'
t skipper 'echo "[SKIP] no thing here"; exit 0'
t partial $'echo "[PASS] one"\necho "[SKIP] other"'
t later   $'# run-tests: manual needs a deployed portal\nexit 1'
t dock    $'# run-tests: docker network\nexit 0'
# The serial test checks that no other test is running next to it.
t alone   $'# run-tests: serial\nsleep 0.2; ls "$RUN_TESTS_LOGS"/*.running 2>/dev/null && exit 1; exit 0'
for n in good bad skipper; do
    sed -i "2i touch \"\$RUN_TESTS_LOGS/$n.running\"; sleep 0.1; rm -f \"\$RUN_TESTS_LOGS/$n.running\"" \
        "$work/scripts/test-$n.sh"
done
export RUN_TESTS_LOGS="$work/logs"
mkdir -p "$RUN_TESTS_LOGS"

run() { RUN_TESTS_ROOT="$work" bash "$RUNNER" --logs "$work/logs" "$@" >"$work/out" 2>&1; }

if run; then fail "exit 0 with a failing test"; else pass "a failing test fails the run"; fi
grep -qE '^bad +FAIL' "$work/out" && pass "bad reported FAIL" || fail "bad not reported FAIL"
grep -qE '^good +ok' "$work/out" && pass "good reported ok" || fail "good not reported ok"
grep -qE '^skipper +SKIP' "$work/out" && pass "a self-skip is SKIP, not ok" || fail "skipper not SKIP"
grep -qE '^partial +part' "$work/out" && pass "some checks skipped is part" || fail "partial not part"
grep -qE '^dock +ok' "$work/out" && pass "docker test ran" || fail "docker test did not run"
grep -qE '^alone +ok' "$work/out" && pass "serial test ran alone" || fail "serial test ran next to another"
grep -q 'not run: later (manual: needs a deployed portal)' "$work/out" \
    && pass "manual test left out, with its reason" || fail "manual test not left out"
grep -q '=== FAIL bad' "$work/out" && grep -q '^broken$' "$work/out" \
    && pass "a failure prints its log" || fail "failure log missing"

if run good skipper; then pass "only the named tests run"; else fail "named run failed"; fi
grep -qE '^(bad|dock|alone) ' "$work/out" && fail "unnamed test ran" || true

run --no-docker good 'do*' || true
grep -q 'not run: dock (docker)' "$work/out" && pass "--no-docker drops docker tests" || fail "--no-docker ran dock"

run later && fail "manual test named should run (and fail)" || pass "a manual test runs when named"

run --list
grep -qE '^dock +docker network$' "$work/out" && pass "--list shows tags" || fail "--list without tags"

if (( errors )); then echo "$errors failure(s)"; exit 1; fi
echo "all passed"
