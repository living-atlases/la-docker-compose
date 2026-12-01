#!/bin/bash
#
# ci-fast-lane.sh
#
# The host-free checks, in one go: what Jenkinsfile.fast runs on every push
# (TASK-136). No inventory, no generator, no deployed host: the repo, its
# ala-install submodule and a local docker daemon are enough. ~5-10 min.
#
# The full job (Jenkinsfile) runs the same checks in its 'Unit tests' stage,
# but only after wiping the three CI hosts and before a ~3.5 h deploy, so a
# broken template used to cost an afternoon to learn about. This lane answers
# in minutes; the full job still proves the deploy.
#
# Steps, in order (the first failure stops the run):
#   1. ala-install submodule synced to its branch tip (same as 'Unit tests':
#      several tests read its roles, and a stale one fails every build, #507)
#   2. molecule venv from ansible-constraints.txt (same ansible as the deploy)
#   3. Jinja parse of every expression in our Ansible files
#   4. molecule unit and multihub
#   5. every scripts/test-*.sh through scripts/run-tests.sh
#
# Usage:
#   bash scripts/ci-fast-lane.sh [--venv DIR] [--logs DIR] [-j N] [--no-submodule]
#
#   --venv DIR       molecule venv, created if missing (default: ./.venv-molecule)
#   --logs DIR       run-tests.sh logs (default: ./run-tests-logs)
#   -j N             run-tests.sh parallel jobs (default: 4, as in Jenkins)
#   --no-submodule   leave ala-install as it is (local runs on a pinned checkout)
#
# Exits non-zero on the first step that fails. Prints the time each step took.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

venv="$REPO_DIR/.venv-molecule"
logs="$REPO_DIR/run-tests-logs"
jobs=4
sync_submodule=1
while (( $# )); do
    case "$1" in
        --venv) venv="$2"; shift ;;
        --logs) logs="$2"; shift ;;
        -j) jobs="$2"; shift ;;
        --no-submodule) sync_submodule=0 ;;
        -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

t0=$SECONDS
current="" step_start=$SECONDS
# step NAME: close the previous step (print its time) and open NAME; no NAME just closes.
step() {
    [[ -n "$current" ]] && echo "=== ${current}: $(( SECONDS - step_start ))s"
    current="${1:-}" step_start=$SECONDS
    [[ -z "$current" ]] || echo "=== ${current}"
}

echo "=== $(nproc) cpus, load $(cut -d' ' -f1-3 /proc/loadavg), run-tests -j $jobs"

if (( sync_submodule )); then
    step "ala-install submodule"
    git submodule update --init --remote ala-install
fi

step "molecule venv"
[[ -d "$venv" ]] || python3 -m venv "$venv"
"$venv/bin/pip" install --quiet --upgrade pip
# Same ansible/ansible-core as the deploy venv: #432 passed every test on 2.20
# and failed the deploy on 2.17.
"$venv/bin/pip" install --quiet -c ansible-constraints.txt \
    molecule ansible-compat ansible ansible-core
"$venv/bin/pip" check
export PATH="$venv/bin:$PATH"
export VENV_MOLECULE="$venv"

step "jinja syntax"
"$venv/bin/python" scripts/check-jinja-syntax.py

step "molecule unit"
"$venv/bin/molecule" test -s unit

step "molecule multihub"
"$venv/bin/molecule" test -s multihub

step "scripts/test-*.sh"
bash scripts/run-tests.sh --venv "$venv" -j "$jobs" --logs "$logs"

step
echo "=== fast lane passed in $(( SECONDS - t0 ))s"
