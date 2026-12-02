#!/bin/bash
#
# test-ci-host-compose-valid.sh
#
# scripts/ci/host-compose-valid.sh, the per-host 'Validate Deployment' (#42), with a stub
# docker: a missing file and a file compose rejects both fail with the host named; a file
# compose accepts passes. Offline, ~0 s.
#
# Usage: bash scripts/test-ci-host-compose-valid.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }
mkdir -p "$T/bin" "$T/data/docker-compose"
printf '#!/bin/bash\ngrep -q broken "$3" && exit 15\nexit 0\n' > "$T/bin/docker"; chmod +x "$T/bin/docker"
export PATH="$T/bin:$PATH" LA_CI_DATA_DIR="$T/data"
V="$REPO_DIR/scripts/ci/host-compose-valid.sh"

out="$(bash "$V" 2>&1)" && bad "missing file passed"
grep -q "not found on $(hostname)" <<<"$out" || bad "missing file: host not named: $out"
echo broken > "$T/data/docker-compose/docker-compose.yml"
out="$(bash "$V" 2>&1)" && bad "a file compose rejects passed"
grep -q 'invalid on' <<<"$out" || bad "invalid file message: $out"
echo services: > "$T/data/docker-compose/docker-compose.yml"
bash "$V" >/dev/null 2>&1 || bad "a valid file failed"

if (( fail )); then exit 1; fi
echo "[PASS] host-compose-valid.sh: missing and invalid fail with the host named, valid passes"
