#!/bin/bash
#
# test-ci-fast-lane.sh
#
# The fast lane (Jenkinsfile.fast -> scripts/ci-fast-lane.sh, TASK-136) must run
# the same host-free checks as the 'Unit tests' stage of the full Jenkinsfile.
# If a molecule scenario or a check is added there and not here, the fast lane
# goes green on what the full job would catch three hours later. Static, ~0s.
#
# Usage: bash scripts/test-ci-fast-lane.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANE="$REPO_DIR/scripts/ci-fast-lane.sh"
FAST="$REPO_DIR/Jenkinsfile.fast"
FULL="$REPO_DIR/Jenkinsfile"
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

[[ -f "$FAST" ]] || { echo "[FAIL] Jenkinsfile.fast missing"; exit 1; }
[[ -f "$LANE" ]] || { echo "[FAIL] scripts/ci-fast-lane.sh missing"; exit 1; }

# 1. Jenkinsfile.fast delegates to the script, so a local run is the CI run.
grep -q 'bash scripts/ci-fast-lane.sh' "$FAST" || bad "Jenkinsfile.fast does not call scripts/ci-fast-lane.sh"

# 1b. The job holds the file inline: it must check the repo out itself.
grep -qE "git url: 'https://github.com/living-atlases/la-docker-compose(\.git)?', branch: 'main'" "$FAST" \
    || bad "Jenkinsfile.fast has no git checkout of main (the inline job has no SCM of its own)"

# 2. ...and touches no host: no ssh, no inventory, no ansible-playbook of its own.
grep -nE '\bssh\b|ansible-playbook|INVENTORY|TARGET_HOSTS|ala-install-docker-tests' "$FAST" \
    | grep -v '^\s*[0-9]*:\s*//' | grep -q . && bad "Jenkinsfile.fast reaches for hosts or the deploy tree"

# 3. Every molecule scenario the full 'Unit tests' stage runs, the lane runs too.
stage=$(awk "/stage\\('Unit tests'\\)/,/stage\\('Replica failover bench'\\)/" "$FULL")
[[ -n "$stage" ]] || bad "could not find the 'Unit tests' stage in Jenkinsfile"
scenarios=$(grep -oE 'molecule"? test -s [a-z0-9_-]+' <<<"$stage" | awk '{print $NF}' | sort -u)
[[ -n "$scenarios" ]] || bad "no molecule scenarios found in the 'Unit tests' stage"
for s in $scenarios; do
    grep -qE "molecule\"? test -s $s\b" "$LANE" || bad "Jenkinsfile runs molecule scenario '$s', the fast lane does not"
done

# 4. Same runner, same venv recipe, same submodule sync.
for pat in 'scripts/run-tests.sh' 'ansible-constraints.txt' 'submodule update --init --remote ala-install' 'pip" check'; do
    grep -qF -- "$pat" <<<"$stage" || continue   # only what the full stage does
    grep -qF -- "$pat" "$LANE" || bad "Jenkinsfile 'Unit tests' has '$pat', the fast lane does not"
done

# 4b. The lane leaves the docker tests out; the full job is the one that runs them.
grep -q -- '--no-docker' <<<"$stage" && bad "the full 'Unit tests' stage skips docker tests, and so does the fast lane: nobody runs them"
grep -q -- '--no-docker' "$LANE" || bad "the fast lane runs docker tests by default (25 min on the controller, build #2)"

# 5. The Jinja parse runs in the lane (no other CI step runs it).
grep -q 'scripts/check-jinja-syntax.py' "$LANE" || bad "the fast lane does not run check-jinja-syntax.py"

# 6. The script parses and prints its help.
bash -n "$LANE" || bad "ci-fast-lane.sh has a syntax error"
bash "$LANE" --help | grep -q 'Usage:' || bad "ci-fast-lane.sh --help prints no usage"

if (( fail )); then exit 1; fi
echo "[PASS] fast lane covers the 'Unit tests' stage: molecule $(echo $scenarios | tr ' ' ','), run-tests.sh, constraints, submodule, jinja"
