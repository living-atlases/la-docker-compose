#!/bin/bash
#
# test-ci-host-clean.sh
#
# scripts/ci/host-clean.sh is the CLEAN_MACHINE wipe of a CI host, moved out of the
# Jenkinsfile (#42). It is destructive, so this runs it ONLY against stubs: sudo runs
# nothing for real but `find` (and that only under a temp dir standing in for /data),
# docker and systemctl just record what they were asked. Checks:
#   1. without --yes it refuses and touches nothing;
#   2. a compose dir that says la_env=production makes it refuse;
#   3. with --yes: the compose projects are taken down with their volumes, the three
#      external datastore volumes (mysql, mongodb, i18n) are removed by name, docker is
#      pruned and restarted;
#   4. /data is emptied except lost+found and var-lib-containerd.
# Offline, ~0 s.
#
# Usage: bash scripts/test-ci-host-clean.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLEAN="$REPO_DIR/scripts/ci/host-clean.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

mkdir -p "$T/bin"
# sudo: run `find` for real, but only inside the fake /data; record everything else.
cat > "$T/bin/sudo" <<'STUB'
#!/bin/bash
echo "sudo $*" >> "$CALLS"
if [ "$1" = find ] && [[ "$2" == "$LA_CI_DATA_DIR"* ]]; then exec "$@"; fi
if [ "$1" = docker ]; then exec docker "${@:2}"; fi
exit 0
STUB
cat > "$T/bin/docker" <<'STUB'
#!/bin/bash
echo "docker $* (in $PWD)" >> "$CALLS"
exit 0
STUB
chmod +x "$T/bin/sudo" "$T/bin/docker"
export PATH="$T/bin:$PATH" CALLS="$T/calls" LA_CI_SLEEP=0

fresh_data() {
    rm -rf "$T/data"; : > "$CALLS"
    mkdir -p "$T/data/lost+found" "$T/data/var-lib-containerd/x" "$T/data/docker-compose" \
             "$T/data/solr/data" "$T/data/biocache"
    touch "$T/data/docker-compose/docker-compose.yml" "$T/data/.redeploy-canary"
}
export LA_CI_DATA_DIR="$T/data"

# 1. no --yes
fresh_data
bash "$CLEAN" >/dev/null 2>&1; rc=$?
(( rc == 2 )) || bad "without --yes: exit $rc, want 2"
[[ -s "$CALLS" ]] && bad "without --yes it still ran: $(head -3 "$CALLS")"
[[ -d "$T/data/solr" ]] || bad "without --yes /data was touched"

# 2. production
fresh_data
printf '{\n  "la_env": "production"\n}\n' > "$T/data/docker-compose/.bundle-meta.json"
bash "$CLEAN" --yes >/dev/null 2>&1; rc=$?
(( rc == 3 )) || bad "la_env=production: exit $rc, want 3"
[[ -d "$T/data/solr" ]] || bad "la_env=production: /data was touched"

# 3 + 4. the real thing, against stubs
fresh_data
if ! out="$(bash "$CLEAN" --yes 2>&1)"; then bad "--yes failed: $out"; fi
grep -q "^docker compose down -v (in $T/data/docker-compose)" "$CALLS" || bad "compose project not taken down with -v in its dir"
grep -q '^sudo docker volume rm -f la_mysql-data la_mongodb-data la_ala-i18n-data' "$CALLS" || bad "external datastore volumes not removed by name"
grep -q '^sudo docker system prune -f --volumes' "$CALLS" || bad "docker system not pruned"
grep -q '^sudo systemctl restart docker containerd' "$CALLS" || bad "docker not restarted"
grep -q '^sudo systemctl restart docker.socket' "$CALLS" || bad "docker socket not recreated"
left="$(cd "$T/data" && ls -A | sort | tr '\n' ' ')"
[[ "$left" == "lost+found var-lib-containerd " ]] || bad "/data left with: $left (want lost+found var-lib-containerd)"
[[ -d "$T/data/var-lib-containerd/x" ]] || bad "var-lib-containerd emptied"

if (( fail )); then exit 1; fi
echo "[PASS] host-clean.sh: refuses without --yes and on production, takes the stack and datastores down, keeps lost+found and the containerd cache"
