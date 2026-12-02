#!/bin/bash
#
# test-ci-e2e-helpers.sh
#
# The small helpers the e2e stages share since #42:
#   scripts/ci/inventory-credential.sh, on a fixture local-passwords.ini (example values):
#     1. an ini key, with spaces around `=` and a trailing comment;
#     2. the admin password from the generator's "random password:" comment;
#     3. a missing key or file prints nothing and does not fail; a key is not matched
#        as the suffix of another (bie_index_client_id vs xbie_index_client_id);
#   scripts/ci/fetch-e2e-targets.sh:
#     4. localhost reads the file in place, a host goes through ssh; an empty manifest fails;
#   scripts/ci/host-running.sh with a stub docker:
#     5. running is 0, stopped or absent is 1.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-e2e-helpers.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
C="$REPO_DIR/scripts/ci"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

cat > "$T/pw.ini" <<'INI'
[all:vars]
xbie_index_client_id = wrong-one
cas_first_admin_email =  admin@example.org   # the CAS admin
bie_index_client_id=client-123
# random password: s3cr3t-Example!   (for cas_first_admin_email)
INI
v() { bash "$C/inventory-credential.sh" "$@"; }
[[ "$(v "$T/pw.ini" cas_first_admin_email)" == admin@example.org ]] || bad "ini key with spaces/comment: '$(v "$T/pw.ini" cas_first_admin_email)'"
[[ "$(v "$T/pw.ini" bie_index_client_id)" == client-123 ]] || bad "key matched as a suffix of another: '$(v "$T/pw.ini" bie_index_client_id)'"
[[ "$(v "$T/pw.ini" admin-password)" == 's3cr3t-Example!' ]] || bad "admin password from the comment: '$(v "$T/pw.ini" admin-password)'"
out="$(v "$T/pw.ini" nope)" && [[ -z "$out" ]] || bad "a missing key printed or failed"
out="$(v "$T/none.ini" cas_first_admin_email)" && [[ -z "$out" ]] || bad "a missing file printed or failed"

mkdir -p "$T/bin" "$T/data/docker-compose"
echo '{"services":{}}' > "$T/data/docker-compose/e2e-targets.json"
printf '#!/bin/bash\necho "ssh $*" >> "$T/calls"\neval "${@: -1}"\n' > "$T/bin/ssh"
printf '#!/bin/bash\n[ "$4" = la_up ] && echo true || { [ "$4" = la_down ] && echo false; exit ${RC:-1}; }\n' > "$T/bin/docker"
chmod +x "$T/bin/"*
export T PATH="$T/bin:$PATH" LA_CI_DATA_DIR="$T/data"

bash "$C/fetch-e2e-targets.sh" localhost "$T/out/a.json" || bad "localhost fetch failed"
cmp -s "$T/out/a.json" "$T/data/docker-compose/e2e-targets.json" || bad "localhost: copy differs"
[[ -f "$T/calls" ]] && bad "localhost went through ssh"
bash "$C/fetch-e2e-targets.sh" ci-host-1.example.org "$T/out/b.json" || bad "remote fetch failed"
grep -q '^ssh .*ci-host-1.example.org cat ' "$T/calls" || bad "remote fetch not over ssh"
: > "$T/data/docker-compose/e2e-targets.json"
bash "$C/fetch-e2e-targets.sh" localhost "$T/out/c.json" 2>/dev/null && bad "an empty manifest passed"

bash "$C/host-running.sh" la_up || bad "a running container reported as not running"
bash "$C/host-running.sh" la_down && bad "a stopped container reported as running"
bash "$C/host-running.sh" la_absent && bad "an absent container reported as running"

if (( fail )); then exit 1; fi
echo "[PASS] e2e helpers: credentials from the ini and its comment, manifest fetch, running check"
