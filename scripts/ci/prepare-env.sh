#!/bin/bash
#
# prepare-env.sh
#
# The 'Prepare environment' stage of the host job (#42): the working dirs, the submodules
# at the commits the deploy uses, the per-host-artifact guard, and the deploy's Ansible
# venv with the pinned Ansible. Runs on the Jenkins agent, from the repository.
#
# Reads the job's environment: BASE_DIR, GENERATOR_DIR, INVENTORY_PARENT_DIR,
# INVENTORY_DIR, VENV_DIR (the deploy venv) and WORKSPACE (the tests' venv is
# $WORKSPACE/.venv-molecule, made by the 'Unit tests' stage).
#
#   LA_CI_REPO   the repository to work in (default: the one this script is in)
set -eu

: "${BASE_DIR:?}" "${GENERATOR_DIR:?}" "${INVENTORY_PARENT_DIR:?}" "${INVENTORY_DIR:?}" "${VENV_DIR:?}" "${WORKSPACE:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$REPO"

echo "Creating base directories..."
mkdir -p "$BASE_DIR" "$GENERATOR_DIR" "$INVENTORY_PARENT_DIR" "$INVENTORY_DIR"

echo "Initializing ala-install submodule..."
git submodule update --init --remote ala-install
echo "ala-install submodule SHA: $(git -C ala-install rev-parse HEAD)"

# Per-host-artifact guard, NOW that ala-install is synced to the deployed commit: the
# Lucene nameindex is per-host and must not be run_once (with it, the index lands on
# host-1 only and hosts -2/-3 crash-loop on FileNotFoundException). Milliseconds; guards
# the one bug class the single-host topology fixtures structurally cannot reach. It ran
# in 'Unit tests' once and checked the previous build's stale checkout (#317).
echo "Checking per-host artifacts (ala-install synced)..."
bash scripts/check-per-host-artifacts.sh
# Disable sparse checkout in case it was left active from a prior build
git -C ala-install config core.sparseCheckout false 2>/dev/null || true
git -C ala-install read-tree -mu HEAD 2>/dev/null || true
echo "ala-install SQL files present: $(ls ala-install/ansible/roles/logger-service/files/db/*.sql 2>/dev/null | wc -l || echo 0)"

# pipelines-airflow submodule: pinned SHA (NO --remote), only needed when use_airflow=true
# (NO-AWS overlay). Soft-fail so it never blocks the stack build when Airflow is disabled.
echo "Initializing pipelines-airflow submodule (pinned SHA)..."
git submodule update --init pipelines-airflow || true
echo "pipelines-airflow submodule SHA: $(git -C pipelines-airflow rev-parse HEAD 2>/dev/null || echo MISSING)"

echo "Setting up Python virtual environment for Ansible..."
[ -d "$VENV_DIR" ] || python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/pip" install --upgrade pip
# The Ansible ala-install upstream supports, the same the tests ran on
# (ansible-constraints.txt). Unpinned, a recreated venv would pull the latest
# ansible-core, which the roles are not tested against (#432).
"$VENV_DIR/bin/pip" install -c ansible-constraints.txt ansible ansible-core
"$VENV_DIR/bin/pip" check

echo "Verifying Ansible installation..."
test -x "$VENV_DIR/bin/ansible-playbook" || { echo "ERROR: ansible-playbook not found in venv"; exit 1; }
"$VENV_DIR/bin/ansible-playbook" --version
# The pin matches the (just synced) ala-install README, and both venvs carry it.
bash scripts/test-ansible-version-pin.sh "$WORKSPACE/.venv-molecule" "$VENV_DIR"

echo "Ansible venv ready at: $VENV_DIR"
