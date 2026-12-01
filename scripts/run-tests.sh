#!/bin/bash
#
# run-tests.sh
#
# Runs every scripts/test-*.sh, found by glob: a new test is picked up by being
# there, with no list to add it to (TASK-137: 14 tests sat in scripts/ and
# nothing ran them).
#
# A test declares what it needs in a comment line of its own:
#
#   # run-tests: docker            needs a docker daemon (real containers or compose)
#   # run-tests: network           reaches the internet (pulls images, GitHub...)
#   # run-tests: serial            must not run next to another test
#   # run-tests: manual <reason>   not run unless asked for by name or --all
#
# Tags go on one line, space separated (`# run-tests: docker network`). Every
# test runs in parallel except the serial ones, which run afterwards one at a
# time: the docker tests use their own container names and ran side by side
# without trouble (TASK-137), so give a test `serial` only when it shares a
# fixed name, port or file with another.
# A test that prints "[SKIP]" and no "[PASS]" and exits 0 is reported as
# skipped, not passed; with some of each it is "part" (passed, checks skipped).
#
# Usage:
#   bash scripts/run-tests.sh [options] [NAME...]
#
#   NAME            test names or globs (dependency-gate, 'nginx-*'); default all
#   --venv DIR      molecule venv: exported as VENV_MOLECULE, ANSIBLE_PLAYBOOK,
#                   PYTHON and first in PATH
#   -j N            parallel jobs (default: nproc)
#   --no-docker     skip tests tagged docker
#   --no-network    skip tests tagged network
#   --all           include manual tests
#   --logs DIR      keep each test's output in DIR (default: a temp dir)
#   --list          print the tests and their tags, run nothing
#
# Exits 0 when every test that ran passed (or skipped), 1 otherwise.

set -uo pipefail

# RUN_TESTS_ROOT points the runner at another tree (its own test uses a fixture).
REPO_DIR="${RUN_TESTS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$REPO_DIR" || exit 1

jobs="$(nproc 2>/dev/null || echo 4)"
venv="" no_docker=0 no_network=0 all=0 list=0 logs=""
names=()
while (( $# )); do
    case "$1" in
        --venv) venv="$2"; shift ;;
        -j) jobs="$2"; shift ;;
        --no-docker) no_docker=1 ;;
        --no-network) no_network=1 ;;
        --all) all=1 ;;
        --logs) logs="$2"; shift ;;
        --list) list=1 ;;
        -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) names+=("$1") ;;
    esac
    shift
done

if [[ -n "$venv" ]]; then
    venv="$(cd "$venv" && pwd)" || { echo "venv not found: $venv" >&2; exit 2; }
    export VENV_MOLECULE="$venv" ANSIBLE_PLAYBOOK="$venv/bin/ansible-playbook" \
           PYTHON="$venv/bin/python3" PATH="$venv/bin:$PATH"
fi

tags_of() { sed -n 's/^# run-tests: *//p' "$1" | tr '\n' ' ' | sed 's/ *$//'; }
has_tag() { [[ " $2 " == *" $1 "* ]]; }

selected() {
    local base="$1" n
    (( ${#names[@]} )) || return 0
    for n in "${names[@]}"; do
        n="${n#scripts/}"; n="${n#test-}"; n="${n%.sh}"
        # shellcheck disable=SC2053  # glob match on purpose
        [[ "$base" == $n ]] && return 0
    done
    return 1
}

parallel=() sequential=() skipped=()
for f in scripts/test-*.sh; do
    base="$(basename "$f" .sh)"; base="${base#test-}"
    selected "$base" || continue
    t="$(tags_of "$f")"
    if (( list )); then printf '%-40s %s\n' "$base" "$t"; continue; fi
    if has_tag manual "$t" && (( ! all )) && (( ! ${#names[@]} )); then
        skipped+=("$base (manual: ${t#*manual })"); continue
    fi
    if (( no_docker )) && has_tag docker "$t"; then skipped+=("$base (docker)"); continue; fi
    if (( no_network )) && has_tag network "$t"; then skipped+=("$base (network)"); continue; fi
    if has_tag serial "$t"; then
        sequential+=("$base")
    else
        parallel+=("$base")
    fi
done
(( list )) && exit 0

if (( ${#parallel[@]} + ${#sequential[@]} == 0 )); then
    echo "no test matches: ${names[*]}" >&2
    exit 2
fi

logs="${logs:-$(mktemp -d "${TMPDIR:-/tmp}/run-tests.XXXXXX")}"
mkdir -p "$logs"
rm -f "$logs"/*.log "$logs"/*.rc   # a reused dir must not show a previous run

# One test: its log, then "<rc> <seconds>" in <name>.rc.
run_one() {
    local base="$1" logs="$2" start rc
    start="$(date +%s)"
    RUN_TESTS_CURRENT="$base" bash "scripts/test-$base.sh" </dev/null >"$logs/$base.log" 2>&1
    rc=$?
    echo "$rc $(( $(date +%s) - start ))" >"$logs/$base.rc"
    # One line per finished test, as it finishes: when a CI timeout kills the run,
    # the summary table never prints, and this is all that says what ran and how long.
    echo "  done $base rc=$rc $(( $(date +%s) - start ))s"
}
export -f run_one

total_start="$(date +%s)"
echo "run-tests: ${#parallel[@]} in parallel (-j $jobs), ${#sequential[@]} sequential, logs in $logs"
if (( ${#parallel[@]} )); then
    printf '%s\n' "${parallel[@]}" | xargs -P "$jobs" -I{} bash -c 'run_one "$1" "$2"' _ {} "$logs"
fi
for base in "${sequential[@]}"; do
    run_one "$base" "$logs"
done

passed=0 failed=() skipped_run=()
printf '\n%-40s %-6s %s\n' TEST RESULT SECONDS
for base in "${parallel[@]}" "${sequential[@]}"; do
    read -r rc secs <"$logs/$base.rc" 2>/dev/null || { rc=1; secs=?; }
    if (( rc != 0 )); then
        result=FAIL; failed+=("$base")
    elif grep -q '\[SKIP\]' "$logs/$base.log" && ! grep -q '\[PASS\]' "$logs/$base.log"; then
        result=SKIP; skipped_run+=("$base")
    elif grep -q '\[SKIP\]' "$logs/$base.log"; then
        result=part; passed=$((passed + 1))   # passed, with some checks skipped
    else
        result=ok; passed=$((passed + 1))
    fi
    printf '%-40s %-6s %s\n' "$base" "$result" "$secs"
done

for base in "${failed[@]}"; do
    echo
    echo "=== FAIL $base (last 40 lines of $logs/$base.log) ==="
    tail -n 40 "$logs/$base.log"
done

echo
echo "run-tests: $passed passed, ${#failed[@]} failed, ${#skipped_run[@]} skipped themselves," \
     "${#skipped[@]} not run, $(( $(date +%s) - total_start ))s"
for s in "${skipped[@]}"; do echo "  not run: $s"; done
(( ${#failed[@]} == 0 ))
