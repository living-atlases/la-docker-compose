#!/bin/bash
#
# test-ci-refresh-known-host.sh
#
# scripts/ci/refresh-known-host.sh (#42, from the 'Clean machines' stage) with stub
# ssh, ssh-keygen and ssh-keyscan. Checks:
#   1. the old key of the name and of the address ssh resolves it to are removed, and
#      both are scanned again into the file given;
#   2. localhost is never touched;
#   3. a host that cannot be scanned does not fail it.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-refresh-known-host.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RK="$REPO_DIR/scripts/ci/refresh-known-host.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

mkdir -p "$T/bin"
cat > "$T/bin/ssh" <<'STUB'
#!/bin/bash
[ "$1" = -G ] && printf 'user ci\nhostname 192.0.2.10\nport 22\n'
STUB
cat > "$T/bin/ssh-keygen" <<'STUB'
#!/bin/bash
echo "keygen $*" >> "$CALLS"
STUB
cat > "$T/bin/ssh-keyscan" <<'STUB'
#!/bin/bash
echo "keyscan $*" >> "$CALLS"
[ -n "${SCAN_FAILS:-}" ] && exit 1
echo "|1|hashed-$2 ssh-ed25519 AAAA"
STUB
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" CALLS="$T/calls" KNOWN_HOSTS="$T/known_hosts"

: > "$CALLS"; : > "$KNOWN_HOSTS"
bash "$RK" ci-host-1.example.org || bad "exit status non-zero"
grep -qx "keygen -f $KNOWN_HOSTS -R ci-host-1.example.org" "$CALLS" || bad "old key of the name not removed"
grep -qx "keygen -f $KNOWN_HOSTS -R 192.0.2.10" "$CALLS" || bad "old key of the resolved address not removed"
grep -q 'hashed-192.0.2.10' "$KNOWN_HOSTS" && grep -q 'hashed-ci-host-1.example.org' "$KNOWN_HOSTS" \
    || bad "both keys not scanned into the file: $(cat "$KNOWN_HOSTS")"

: > "$CALLS"
bash "$RK" localhost || bad "localhost: non-zero"
[[ -s "$CALLS" ]] && bad "localhost was scanned"

SCAN_FAILS=1 bash "$RK" ci-host-1.example.org || bad "an unscannable host failed the step"

if (( fail )); then exit 1; fi
echo "[PASS] refresh-known-host.sh: name and address forgotten and rescanned, localhost untouched, never fails"
