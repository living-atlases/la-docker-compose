#!/bin/bash
#
# test-ci-fast-lane.sh
#
# The fast lane (Jenkinsfile.fast -> scripts/ci-fast-lane.sh, TASK-136) must run
# the same host-free checks as the 'Unit tests' stage of the full Jenkinsfile.
# Since #42 that stage calls the same script with --docker, so this pins that
# down: the stage makes the one call and nothing else, and the script runs what
# both need. Otherwise the fast lane goes green on what the full job would catch
# three hours later. Static, ~0s.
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

# 3. The full job's 'Unit tests' stage runs the SAME script, with the docker tests put
#    back (#42): one script for both, so they cannot drift apart. Its shell is that one call.
stage=$(awk "/stage\\('Unit tests'\\)/,/stage\\('Replica failover bench'\\)/" "$FULL")
[[ -n "$stage" ]] || bad "could not find the 'Unit tests' stage in Jenkinsfile"
grep -qE "sh 'bash scripts/ci-fast-lane.sh --docker " <<<"$stage" \
    || bad "the full 'Unit tests' stage does not call scripts/ci-fast-lane.sh --docker"
grep -qE 'molecule"? test -s|scripts/run-tests.sh' <<<"$stage" \
    && bad "the full 'Unit tests' stage runs molecule or run-tests.sh itself again: put it in ci-fast-lane.sh"

# 4. What the lane runs: both molecule scenarios, the test runner, the constraints venv,
#    the submodule sync (#507).
scenarios=$(grep -oE 'molecule"? test -s [a-z0-9_-]+' "$LANE" | awk '{print $NF}' | sort -u | tr '\n' ' ')
for s in unit multihub; do
    [[ " $scenarios" == *" $s "* ]] || bad "the fast lane does not run molecule scenario '$s'"
done
for pat in 'scripts/run-tests.sh' 'ansible-constraints.txt' 'submodule update --init --remote ala-install' 'pip" check'; do
    grep -qF -- "$pat" "$LANE" || bad "the fast lane does not have '$pat'"
done

# 4b. The lane leaves the docker tests out unless asked (the push lane), and --docker puts
#     them back (the full job): somebody runs them.
grep -q -- '--no-docker' "$LANE" || bad "the fast lane runs docker tests by default (25 min on the controller, build #2)"
grep -q -- '--docker) docker_tests=1' "$LANE" || bad "the fast lane has no --docker switch for the full job"

# 5. The Jinja parse runs in the lane (no other CI step runs it).
grep -q 'scripts/check-jinja-syntax.py' "$LANE" || bad "the fast lane does not run check-jinja-syntax.py"

# 5b. The other host-free checks the full job runs (#42): the per-host-artifact guard
#     (runs in 'Prepare environment' after the submodule sync; it needs nothing else) and
#     the Jenkinsfile parse.
grep -q 'scripts/check-per-host-artifacts.sh' "$LANE" || bad "the fast lane does not run check-per-host-artifacts.sh"
grep -q 'scripts/check-jenkinsfile.sh' "$LANE" || bad "the fast lane does not parse the Jenkinsfiles"

# 6. The script parses and prints its help.
bash -n "$LANE" || bad "ci-fast-lane.sh has a syntax error"
bash "$LANE" --help | grep -q 'Usage:' || bad "ci-fast-lane.sh --help prints no usage"

if (( fail )); then exit 1; fi
echo "[PASS] the full 'Unit tests' stage is the fast lane plus --docker: molecule $(echo $scenarios | tr ' ' ','), run-tests.sh, constraints, submodule, jinja"
