#!/bin/bash
#
# run-playbook.sh --playbook FILE --auto-deploy true|false [--hot]
#
# The host job's ansible-playbook run over the docker_compose group (#42): 'Run Playbooks'
# and the re-run of the 'Hot Redeploy Test' make the same call, and now through this one
# script. Runs on the agent, from the repository.
#
# Inventories: the portal's (lademo-inventory.ini, plus lademo-local-extras.ini and
# lademo-local-passwords.ini when present) and every data hub's next to it
# (scripts/hub-inventory-args.sh: without them la-compose resolves no hub alias and drops
# the hub, build #397).
#
# CI defaults: inventories/testing/ci-defaults.ini always comes after those, so its
# [group:vars] win over the replayed portal's [all:vars] for those services only (the hub
# and biocache-service auth the CI tests by default; see the file).
#
# Inventory overlay: LA_CI_INVENTORY_OVERLAY=<name> adds
# inventories/testing/overlays/<name>.ini as the LAST inventory, so its [group:vars] win over
# the portal's [all:vars] and the CI defaults for those services only (the build parameter
# INVENTORY_OVERLAY; empty, the default, adds nothing). An unknown name is an error, not a
# silent default run.
#
# Extra vars: auto_deploy, plus the JSON object in LA_CI_EXTRA_VARS when set (the skip
# list and the per-build overrides the Jenkinsfile computes; passed in the environment so
# no shell quoting stands between Groovy and ansible).
#
# The log keeps two markers scripts/profile-build-log.py splits the run on: the deploy
# prints "Running playbook against docker_compose", the hot re-run (--hot)
# "[redeploy-test] Re-running". Per-task timings (profile_tasks) are on.
#
# Durations (#22): each run's wall time, failed runs included, is printed as
#   DEPLOY-TIMING run=deploy|hot-redeploy seconds=N rc=R clean_machine=true|false
# and recorded in $WORKSPACE/deploy-timings.txt, which the deploy starts afresh and the
# hot redeploy adds to; scripts/ci/deploy-timings.sh makes the build's summary of it.
#
# Reads VENV_DIR, INVENTORY_DIR, INVENTORY_PARENT_DIR, WORKSPACE (deploy-warnings.txt
# goes there, for the Jenkinsfile's reportDeployWarnings), CLEAN_MACHINE (the build
# parameter, only to label the timing).
#
#   LA_CI_REPO   the repository (default: the one this script is in)
set -eu

playbook="" auto_deploy="" hot=false
while [ $# -gt 0 ]; do
    case "$1" in
        --playbook) playbook=$2; shift ;;
        --auto-deploy) auto_deploy=$2; shift ;;
        --hot) hot=true ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -n "$playbook" ] && [ -n "$auto_deploy" ] || { echo "usage: $0 --playbook FILE --auto-deploy true|false [--hot]" >&2; exit 2; }
: "${VENV_DIR:?}" "${INVENTORY_DIR:?}" "${INVENTORY_PARENT_DIR:?}" "${WORKSPACE:?}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$REPO"

inventory=(-i "$INVENTORY_DIR/lademo-inventory.ini")
for f in lademo-local-extras.ini lademo-local-passwords.ini; do
    if [ -f "$INVENTORY_DIR/$f" ]; then inventory+=(-i "$INVENTORY_DIR/$f"); echo "Found $f"; fi
done
hubs="$(bash scripts/hub-inventory-args.sh "$INVENTORY_PARENT_DIR" "$INVENTORY_DIR")"
if [ -n "$hubs" ]; then
    echo "Data hub inventories: $hubs"
    # shellcheck disable=SC2206  # `-i FILE -i FILE`, paths without spaces
    inventory+=($hubs)
fi
inventory+=(-i "$REPO/inventories/testing/ci-defaults.ini")
overlay="${LA_CI_INVENTORY_OVERLAY:-}"
if [ -n "$overlay" ]; then
    case "$overlay" in
        *[!a-z0-9-]*) echo "INVENTORY_OVERLAY '$overlay': only a-z, 0-9 and -" >&2; exit 2 ;;
    esac
    overlay_file="$REPO/inventories/testing/overlays/$overlay.ini"
    [ -f "$overlay_file" ] || { echo "INVENTORY_OVERLAY '$overlay': no $overlay_file" >&2; exit 2; }
    echo "Inventory overlay: $overlay_file"
    inventory+=(-i "$overlay_file")
fi
extra=(--extra-vars "auto_deploy=$auto_deploy")
if [ -n "${LA_CI_EXTRA_VARS:-}" ] && [ "${LA_CI_EXTRA_VARS}" != "{}" ]; then
    echo "Extra vars: $LA_CI_EXTRA_VARS"
    extra+=(--extra-vars "$LA_CI_EXTRA_VARS")
fi

export PATH="$VENV_DIR/bin:$PATH"
export ANSIBLE_ROLES_PATH="$REPO/ala-install/ansible/roles:$REPO/roles"
export ANSIBLE_FORCE_COLOR=true ANSIBLE_STDOUT_CALLBACK=yaml ANSIBLE_HOST_KEY_CHECKING=False
# Per-task timings in the log and a top-40 at the end; scripts/profile-build-log.py
# reads the same log offline.
export ANSIBLE_CALLBACKS_ENABLED=ansible.posix.profile_tasks,ansible.posix.timer
export PROFILE_TASKS_TASK_OUTPUT_LIMIT=40
export LA_COMPOSE_DEPLOY_WARNINGS="$WORKSPACE/deploy-warnings.txt"
rm -f "$LA_COMPOSE_DEPLOY_WARNINGS"

echo "Ansible version:"
ansible-playbook --version
if $hot; then
    echo "[redeploy-test] Re-running $playbook over the live stack (no clean)..."
else
    echo "Running playbook against docker_compose group (all hosts)..."
fi
timings="$WORKSPACE/deploy-timings.txt"
if $hot; then run=hot-redeploy; else run=deploy; rm -f "$timings"; fi
t0=$(date +%s)
rc=0
ansible-playbook "$playbook" "${inventory[@]}" --limit docker_compose "${extra[@]}" -v || rc=$?
line="run=$run seconds=$(( $(date +%s) - t0 )) rc=$rc clean_machine=${CLEAN_MACHINE:-false}"
echo "$line" >> "$timings"
echo "DEPLOY-TIMING $line"
exit "$rc"
