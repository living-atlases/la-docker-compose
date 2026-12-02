#!/bin/bash
#
# test-ci-host-reset-docker.sh
#
# scripts/ci/host-reset-docker.sh is the pre-deploy wipe of /var/lib/docker on a CI host,
# moved out of the Jenkinsfile (#42). Destructive, so this runs it ONLY against stubs:
# sudo executes nothing, it records the command and answers `docker info` as told.
# Checks:
#   1. without --yes, or on a compose dir that says la_env=production, it refuses and
#      runs nothing;
#   2. the order: docker.socket and docker stopped, /var/lib/docker/* removed, docker
#      started, then waited for;
#   3. docker that answers after a few tries: success, without the last-resort restart;
#   4. docker that never answers: one last restart, the daemon's journal dumped, exit 1.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-host-reset-docker.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESET="$REPO_DIR/scripts/ci/host-reset-docker.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

mkdir -p "$T/bin" "$T/data/docker-compose"
# sudo never runs anything. `docker info` fails until DOCKER_UP_AFTER calls have been made.
cat > "$T/bin/sudo" <<'STUB'
#!/bin/bash
echo "$*" >> "$CALLS"
if [ "$1 $2" = "docker info" ]; then
    n=$(( $(cat "$T/info-calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/info-calls"
    [ "$n" -gt "$DOCKER_UP_AFTER" ]; exit $?
fi
exit 0
STUB
printf '#!/bin/bash\nexit 0\n' > "$T/bin/docker"
chmod +x "$T/bin/sudo" "$T/bin/docker"
export T PATH="$T/bin:$PATH" CALLS="$T/calls" LA_CI_SLEEP=0 LA_CI_DATA_DIR="$T/data" LA_CI_DOCKER_RETRIES=5

run() { : > "$CALLS"; rm -f "$T/info-calls"; DOCKER_UP_AFTER=$1 bash "$RESET" "${@:2}" > "$T/out" 2>&1; }

run 0; rc=$?
(( rc == 2 )) || bad "without --yes: exit $rc, want 2"
[[ -s "$CALLS" ]] && bad "without --yes it ran: $(head -2 "$CALLS")"

printf '{"la_env": "production"}\n' > "$T/data/docker-compose/.bundle-meta.json"
run 0 --yes; rc=$?
(( rc == 3 )) || bad "la_env=production: exit $rc, want 3"
[[ -s "$CALLS" ]] && bad "la_env=production: it ran: $(head -2 "$CALLS")"
rm -f "$T/data/docker-compose/.bundle-meta.json"

run 2 --yes || bad "docker up after 2 tries: failed: $(tail -5 "$T/out")"
order="$(grep -nE '^(systemctl stop docker.socket|systemctl stop docker|rm -rf /var/lib/docker/\*|systemctl start docker|docker info)$' "$CALLS" | head -5 | cut -d: -f2 | tr '\n' '|')"
[[ "$order" == "systemctl stop docker.socket|systemctl stop docker|rm -rf /var/lib/docker/*|systemctl start docker|docker info|" ]] \
    || bad "wrong order: $order"
grep -q '^systemctl restart docker' "$CALLS" && bad "a docker that came up still got the last-resort restart"

run 99 --yes; rc=$?
(( rc == 1 )) || bad "docker never up: exit $rc, want 1"
grep -q '^systemctl restart docker' "$CALLS" || bad "docker never up: no last restart"
grep -q '^journalctl -u docker' "$CALLS" || bad "docker never up: journal not dumped"
(( $(cat "$T/info-calls") == 6 )) || bad "docker info tried $(cat "$T/info-calls") times, want 5 + 1 after the restart"

if (( fail )); then exit 1; fi
echo "[PASS] host-reset-docker.sh: refuses without --yes and on production, stop/wipe/start/wait in order, gives up with the journal"
