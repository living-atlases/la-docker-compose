#!/bin/bash
#
# test-ci-on-host.sh
#
# scripts/ci/on-host.sh sends a script to a CI host (#42). Checks, with a stub ssh that
# records its arguments and runs what it is given on stdin:
#   1. localhost and 127.0.0.1 run the script in place, never through ssh;
#   2. any other host goes through ssh to that host as `bash -s -- ARG...`, with the
#      script itself on stdin, arguments with spaces intact;
#   3. the script's exit status comes back on both paths;
#   4. a missing script is refused before anything runs.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-on-host.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ON_HOST="$REPO_DIR/scripts/ci/on-host.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

mkdir -p "$T/bin"
cat > "$T/bin/ssh" <<'STUB'
#!/bin/bash
# Record argv, then do what real ssh does: join everything after the host with spaces
# into ONE command line and hand it to the remote shell, which splits it again. So an
# argument with a space survives only if on-host.sh quoted it.
printf '%s\n' "$@" > "$SSH_LOG"
while [ $# -gt 0 ]; do case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done
shift   # the host
exec bash -c "$*"
STUB
chmod +x "$T/bin/ssh"
export SSH_LOG="$T/ssh.argv" PATH="$T/bin:$PATH"

cat > "$T/probe.sh" <<'PROBE'
echo "args=$#"
for a in "$@"; do echo "arg=[$a]"; done
exit "${PROBE_RC:-0}"
PROBE

for h in localhost 127.0.0.1; do
    rm -f "$SSH_LOG"
    out="$(bash "$ON_HOST" "$h" "$T/probe.sh" "a b" c)"
    [[ -f "$SSH_LOG" ]] && bad "$h went through ssh"
    grep -qx 'arg=\[a b\]' <<<"$out" && grep -qx 'arg=\[c\]' <<<"$out" || bad "$h: args not passed intact: $out"
done

rm -f "$SSH_LOG"
out="$(bash "$ON_HOST" ci-host-1.example.org "$T/probe.sh" "a b" c)"
[[ -f "$SSH_LOG" ]] || bad "a remote host did not go through ssh"
argv="$(tr '\n' ' ' < "$SSH_LOG" 2>/dev/null)"
[[ "$argv" == *"BatchMode=yes"* ]] || bad "ssh without BatchMode: $argv"
[[ "$argv" == *"ci-host-1.example.org bash -s -- a\\ b c "* ]] || bad "ssh argv is not 'HOST bash -s -- ARG...': $argv"
grep -qx 'arg=\[a b\]' <<<"$out" || bad "remote: the script did not reach the far end on stdin, or args split: $out"

PROBE_RC=7 bash "$ON_HOST" localhost "$T/probe.sh" >/dev/null; rc=$?
(( rc == 7 )) || bad "localhost: exit status $rc, want 7"
PROBE_RC=7 bash "$ON_HOST" ci-host-1.example.org "$T/probe.sh" >/dev/null; rc=$?
(( rc == 7 )) || bad "remote: exit status $rc, want 7"

rm -f "$SSH_LOG"
bash "$ON_HOST" ci-host-1.example.org "$T/nope.sh" 2>/dev/null && bad "a missing script was not refused"
[[ -f "$SSH_LOG" ]] && bad "a missing script still opened ssh"

if (( fail )); then exit 1; fi
echo "[PASS] on-host.sh: localhost in place, remote over ssh bash -s with args intact, exit status kept"
