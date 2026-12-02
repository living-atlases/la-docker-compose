#!/bin/bash
#
# test-ci-prepare-env.sh
#
# scripts/ci/prepare-env.sh, the host job's 'Prepare environment' (#42), against a
# fixture repo with stub git, pip and checks. What it pins down, each a past red build:
#   1. the per-host-artifact guard runs AFTER ala-install is synced to its branch tip,
#      never on the previous build's checkout (#317);
#   2. the deploy venv installs Ansible from ansible-constraints.txt, then `pip check`
#      (#432: tests on 2.20, deploy on 2.17);
#   3. the version-pin check runs on both venvs, the tests' and the deploy's;
#   4. a failing guard fails the stage;
#   5. a missing pipelines-airflow submodule does not.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-prepare-env.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

R="$T/repo"; mkdir -p "$R/scripts" "$T/bin" "$T/venv/bin"
for s in check-per-host-artifacts.sh test-ansible-version-pin.sh; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit ${%s_RC:-0}\n' "$s" "$(tr a-z.- A-Z__ <<<"${s%.sh}")" > "$R/scripts/$s"
done
cat > "$T/bin/git" <<'STUB'
#!/bin/bash
echo "git $*" >> "$CALLS"
[[ "$*" == "submodule update --init pipelines-airflow" ]] && exit 1
[[ "$*" == *"rev-parse HEAD" ]] && echo 0123abc
exit 0
STUB
printf '#!/bin/bash\necho "pip $*" >> "$CALLS"\n' > "$T/venv/bin/pip"
printf '#!/bin/bash\necho "ansible-playbook $*" >> "$CALLS"\n' > "$T/venv/bin/ansible-playbook"
chmod +x "$T/bin/git" "$T/venv/bin/"*
export PATH="$T/bin:$PATH" CALLS="$T/calls" LA_CI_REPO="$R"
export BASE_DIR="$T/base" GENERATOR_DIR="$T/base/gen" INVENTORY_PARENT_DIR="$T/base/lademo" \
       INVENTORY_DIR="$T/base/lademo/inv" VENV_DIR="$T/venv" WORKSPACE="$T/ws"

: > "$CALLS"
out="$(bash "$REPO_DIR/scripts/ci/prepare-env.sh" 2>&1)" || bad "failed: $(tail -5 <<<"$out")"
line() { grep -nF -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
sync=$(line 'git submodule update --init --remote ala-install'); guard=$(line 'check-per-host-artifacts.sh')
[[ -n "$sync" && -n "$guard" ]] && (( sync < guard )) || bad "per-host guard not after the ala-install sync (sync line ${sync:-none}, guard ${guard:-none})"
grep -qxF 'pip install -c ansible-constraints.txt ansible ansible-core' "$CALLS" || bad "Ansible not installed from ansible-constraints.txt"
inst=$(line 'pip install -c ansible-constraints.txt'); chk=$(line 'pip check')
[[ -n "$chk" ]] && (( inst < chk )) || bad "pip check missing or before the install"
grep -qxF "test-ansible-version-pin.sh $T/ws/.venv-molecule $T/venv" "$CALLS" || bad "version pin not checked on both venvs"
[[ -d "$INVENTORY_DIR" && -d "$GENERATOR_DIR" ]] || bad "working dirs not created"
grep -q 'pipelines-airflow submodule SHA' <<<"$out" || bad "a failing pipelines-airflow init stopped the stage"

: > "$CALLS"
CHECK_PER_HOST_ARTIFACTS_RC=1 bash "$REPO_DIR/scripts/ci/prepare-env.sh" >/dev/null 2>&1 && bad "a failing per-host guard did not fail the stage"
grep -q '^pip install' "$CALLS" && bad "it went on to the venv after the guard failed"

if (( fail )); then exit 1; fi
echo "[PASS] prepare-env.sh: guard after the sync, constraints + pip check, pin on both venvs, guard failure fatal"
