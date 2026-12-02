#!/usr/bin/env bash
# The apply of a rendered compose project on THIS host, one step per call. The one
# implementation of these steps (#44): the Ansible deploy (roles/la-compose/tasks/*.yml) and
# the bundle apply (scripts/bundle/host-apply.sh) both call it, so a fix lands in both paths.
#
# Each caller decides the order and what runs between the steps: the role provisions the
# databases between `cleanup` and `heal` and waits for its data artifacts before `up`;
# host-apply.sh restores the bundle first. The knobs come as flags, not from a file, so a
# caller maps its own variables (inventory vars, .bundle-meta.json) onto them.
#
# Usage: la-compose-apply.sh STEP --compose-dir DIR [--state-dir DIR] [step flags]
#   branding  --targets "t1 t2" --images "img:tag ..." [--rebuild]
#             docker buildx bake the branding targets, unless every image is already there
#             (its tag hashes everything it is built from); a failed bake drops the build
#             cache and bakes once more (a cache DB pointing at gone snapshots).
#   pull      [--policy missing|always]
#             the services that may be pulled (pull_policy never/build are built here, #491),
#             pinned tags per --policy and mutable tags (:latest, no tag) always. 3 retries.
#   cleanup   [--force-recreate]
#             drop compose's state metadata; `down --remove-orphans` only with --force-recreate.
#   heal      [--desktop-workaround]
#             restart the unhealthy la_* containers (resets health, keeps the ID); with
#             --desktop-workaround also rm -f la_nginx (Docker Desktop port binding).
#   detect    [--watch FILE|-] [--epoch N]
#             hash each watched config tree ("service dir [extra dirs...]" per line), compare
#             with <compose dir>/.config-hashes and record the changed services. --epoch: the
#             moment the config was written; a container started after it already has it.
#   gate      [--allow-service-removal]
#             fail if `up --remove-orphans` would delete a running service the project lost.
#   up        [--force-recreate]
#             `up -d --remove-orphans`, --no-recreate unless --force-recreate.
#   recreate  [--running] [--only svc1,svc2]
#             recreate-drifted-services.sh (next to this script); its exit 3 is kept.
#   restart   [--no-restart]
#             nginx -t + graceful reload; restart the services `detect` found changed that `up`
#             did not recreate (unless --no-restart); then persist the new .config-hashes.
#   health    --budget N --timeout N --interval N [--rounds N --converge-timeout N
#             --settle-waits N] [--verbose]
#             wait-for-health.sh (next to this script) under timeout(1).
# State between steps (detect -> restart) lives in --state-dir (default /var/lib/la-compose).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STEP="${1:-}"
[ $# -gt 0 ] && shift
COMPOSE_DIR=""
STATE_DIR=/var/lib/la-compose
TARGETS="" IMAGES="" REBUILD=false POLICY=missing FORCE=false DESKTOP=false WATCH="" EPOCH=""
ALLOW_REMOVAL=false RUNNING=false ONLY="" NO_RESTART=false VERBOSE=false
BUDGET="" HTIMEOUT="" HINTERVAL="" ROUNDS="" CTIMEOUT="" SETTLE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --compose-dir) COMPOSE_DIR="$2"; shift 2 ;;
    --state-dir) STATE_DIR="$2"; shift 2 ;;
    --targets) TARGETS="$2"; shift 2 ;;
    --images) IMAGES="$2"; shift 2 ;;
    --rebuild) REBUILD=true; shift ;;
    --policy) POLICY="$2"; shift 2 ;;
    --force-recreate) FORCE=true; shift ;;
    --desktop-workaround) DESKTOP=true; shift ;;
    --watch) WATCH="$2"; shift 2 ;;
    --epoch) EPOCH="$2"; shift 2 ;;
    --allow-service-removal) ALLOW_REMOVAL=true; shift ;;
    --running) RUNNING=true; shift ;;
    --only) ONLY="$2"; shift 2 ;;
    --no-restart) NO_RESTART=true; shift ;;
    --budget) BUDGET="$2"; shift 2 ;;
    --timeout) HTIMEOUT="$2"; shift 2 ;;
    --interval) HINTERVAL="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --converge-timeout) CTIMEOUT="$2"; shift 2 ;;
    --settle-waits) SETTLE="$2"; shift 2 ;;
    --verbose) VERBOSE=true; shift ;;
    *) echo "la-compose-apply: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$COMPOSE_DIR" ] && [ -d "$COMPOSE_DIR" ] || { echo "la-compose-apply: --compose-dir must be a directory" >&2; exit 2; }

compose() { (cd "$COMPOSE_DIR" && docker compose "$@"); }
retry() {
  # 3 retries, 30 s apart: Docker Hub's token endpoint 500s now and then, and one unretried
  # 500 left a host with no containers at all (build #331).
  local i
  for i in 1 2 3 4; do
    "$@" && return 0
    [ "$i" -lt 4 ] && { echo "retrying in ${RETRY_DELAY:-30}s: $*"; sleep "${RETRY_DELAY:-30}"; }
  done
  return 1
}
state() { mkdir -p "$STATE_DIR"; chmod 0700 "$STATE_DIR"; }

step_branding() {
  [ -n "$TARGETS" ] || { echo "no branding to bake"; return 0; }
  if ! docker buildx version >/dev/null 2>&1; then
    echo "docker buildx is required to build the branding images and is not available"
    echo "(Docker 19.03 or later; on Linux the docker-buildx plugin: https://github.com/docker/buildx)"
    return 1
  fi
  local img missing=""
  for img in $IMAGES; do
    docker image inspect "$img" >/dev/null 2>&1 || missing="$missing $img"
  done
  if ! $REBUILD && [ -n "$IMAGES" ] && [ -z "$missing" ]; then
    echo "branding images up to date: $IMAGES"; return 0
  fi
  echo "baking branding ($TARGETS), missing:${missing:- (no tags given)}$($REBUILD && echo ', rebuild forced')"
  # shellcheck disable=SC2086
  (cd "$COMPOSE_DIR" && docker buildx bake -f docker-bake.hcl $TARGETS) || {
    docker buildx prune -af
    (cd "$COMPOSE_DIR" && docker buildx bake -f docker-bake.hcl $TARGETS)
  }
}

step_pull() {
  local cfg pullable mutable
  cfg=$(compose config --format json)
  pullable=$(printf '%s' "$cfg" | python3 -c '
import json, sys
for n, s in json.load(sys.stdin)["services"].items():
    if "image" in s and s.get("pull_policy") not in ("never", "build"):
        print(n)')
  # With no service named, compose would pull every service, pull_policy: never included.
  [ -n "$pullable" ] || { echo "no pullable service"; return 0; }
  # shellcheck disable=SC2086
  retry compose pull --quiet --policy "$POLICY" $pullable
  [ "$POLICY" = always ] && return 0
  mutable=$(printf '%s' "$cfg" | python3 -c '
import json, re, sys
pat = re.compile(r"(:latest$)|(^[^:@]*$)|(/[^/:@]*$)")
for n, s in json.load(sys.stdin)["services"].items():
    if "image" in s and s.get("pull_policy") not in ("never", "build") and pat.search(s["image"]):
        print(n)')
  # shellcheck disable=SC2086
  [ -z "$mutable" ] || retry compose pull --quiet --policy always $mutable
}

step_cleanup() {
  find "$COMPOSE_DIR" -maxdepth 1 -name '.docker-compose*.yml' -delete || true
  $FORCE || return 0
  local err rc=0
  err=$(compose down --remove-orphans 2>&1) || rc=$?
  printf '%s\n' "$err"
  # Nothing to take down (first deploy) is not a failure.
  if [ "$rc" -ne 0 ] && ! grep -q -e 'No such file or directory' -e 'No such container' <<<"$err"; then
    return "$rc"
  fi
}

step_heal() {
  local sick
  sick=$(docker ps -a --filter health=unhealthy --filter name=la_ --format '{{.Names}}')
  if [ -n "$sick" ]; then
    echo "restarting unhealthy containers (health state reset, IDs kept):" $sick
    echo "$sick" | xargs -r docker restart >/dev/null || true
  fi
  if $DESKTOP; then
    docker rm -f la_nginx >/dev/null 2>&1 && echo "removed la_nginx (docker_desktop_workaround)" || true
  fi
}

# One line per service: "<service> <sha256 of its config tree>". The hash covers file paths
# AND content, so renames, additions and deletions count. Missing dirs are skipped; extra dirs
# (the i18n overlay a service mounts) join the tree when they exist.
hashes() {
  local svc dir extra x dirs
  while read -r svc dir extra; do
    [ -n "$svc" ] && [ -d "$dir" ] || continue
    dirs=("$dir")
    for x in $extra; do [ -d "$x" ] && dirs+=("$x"); done
    printf '%s %s\n' "$svc" "$(find "${dirs[@]}" -type f -print0 | sort -z | xargs -0 -r sha256sum | sha256sum | awk '{print $1}')"
  done
}

step_detect() {
  state
  if [ -z "$WATCH" ] || [ "$WATCH" = - ]; then hashes; else hashes <"$WATCH"; fi >"$STATE_DIR/config-hashes.now"
  echo "${EPOCH:-$(date +%s)}" >"$STATE_DIR/preup-epoch"
  : >"$STATE_DIR/config-changed"
  if [ -f "$COMPOSE_DIR/.config-hashes" ]; then
    local svc h old
    while read -r svc h; do
      # Last line wins, as a dict of the snapshot. No baseline: not restarted (a fresh
      # container already has the current config); it just enters the snapshot.
      old=$(awk -v s="$svc" '$1==s {v=$2} END {print v}' "$COMPOSE_DIR/.config-hashes")
      [ -n "$old" ] && [ "$old" != "$h" ] && echo "$svc" >>"$STATE_DIR/config-changed"
    done <"$STATE_DIR/config-hashes.now"
  fi
  if [ -s "$STATE_DIR/config-changed" ]; then
    echo "Config changed for: $(paste -sd, "$STATE_DIR/config-changed" | sed 's/,/, /g') — will restart after compose up."
  else
    echo "No bind-mounted config changes detected."
  fi
}

step_gate() {
  local running defined gone
  # Into variables first: inside <(...) a failing compose would read as "no services defined"
  # and report every running one as about to be deleted.
  running=$(compose ps --services --status=running)
  defined=$(compose config --services)
  gone=$(comm -23 <(sort -u <<<"$running") <(sort -u <<<"$defined"))
  [ -n "$gone" ] || return 0
  if $ALLOW_REMOVAL; then
    echo "allow_service_removal=true: compose up will remove:" $gone
    return 0
  fi
  cat <<EOF
SAFETY GATE: \`docker compose up --remove-orphans\` would DELETE these currently-running
services, which are missing from the newly generated docker-compose.yml:

  $(echo $gone | sed 's/ /, /g')

Most likely causes: a config-generation bug, a SKIP_SERVICES change, or an incomplete
inventory. Fix the generation and re-run. If the removal is INTENTIONAL, re-run with
  -e allow_service_removal=true
(data on external volumes survives; the containers do not)
EOF
  return 1
}

step_up() {
  # --no-recreate: a plain `up` is not a no-op on an unchanged redeploy (it re-runs exited
  # one-shots and recreates their dependents), so it never recreates or stops an existing
  # container. Drift is applied by `recreate`, config changes by `restart`.
  if $FORCE; then
    compose up -d --remove-orphans --force-recreate
  else
    compose up -d --remove-orphans --no-recreate
  fi
}

step_recreate() {
  local args=()
  $RUNNING && args+=(--running)
  [ -z "$ONLY" ] || args+=(--only "$ONLY")
  (cd "$COMPOSE_DIR" && bash "$HERE/recreate-drifted-services.sh" "${args[@]}")
}

step_restart() {
  [ -f "$STATE_DIR/config-hashes.now" ] && [ -f "$STATE_DIR/preup-epoch" ] ||
    { echo "no detect state in $STATE_DIR: run the detect step before up"; return 1; }
  if [ -n "$(docker ps --filter 'name=^la_nginx$' --filter status=running -q)" ]; then
    docker exec la_nginx nginx -t || {
      echo "nginx -t rejected the regenerated configuration: NOT reloading (the running nginx"
      echo "keeps serving the previous config; the site stays up). Fix the vhost generation and re-run."
      return 1
    }
    docker exec la_nginx nginx -s reload
  fi
  local preup svc cid started
  preup=$(cat "$STATE_DIR/preup-epoch")
  if ! $NO_RESTART && [ -f "$STATE_DIR/config-changed" ]; then
    while read -r svc; do
      [ -n "$svc" ] || continue
      # The id comes from compose, not from the name la_<svc>: namematching's container is
      # la_namematching_service, so the guessed name never existed (#456). A service this
      # project does not have makes `compose ps` exit 1: that is "no container", not a failure.
      cid=$(compose ps -q "$svc" 2>/dev/null | head -1) || cid=""
      if [ -z "$cid" ] || ! started=$(docker inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null); then
        echo "$svc: SKIP no-container"; continue
      fi
      if [ "$(date -d "$started" +%s)" -gt "$preup" ]; then echo "$svc: SKIP recreated-by-compose-up"; continue; fi
      compose restart "$svc"
      echo "$svc: RESTARTED (config changed)"
    done <"$STATE_DIR/config-changed"
  fi
  # Only after a good up: a failed deploy keeps the old baseline, so the restart re-triggers.
  install -m 0644 "$STATE_DIR/config-hashes.now" "$COMPOSE_DIR/.config-hashes"
  rm -f "$STATE_DIR/config-hashes.now" "$STATE_DIR/config-changed"
}

step_health() {
  [ -n "$BUDGET" ] && [ -n "$HTIMEOUT" ] && [ -n "$HINTERVAL" ] ||
    { echo "health needs --budget, --timeout and --interval" >&2; return 2; }
  local args=(--compose-dir "$COMPOSE_DIR" --timeout "$HTIMEOUT" --check-interval "$HINTERVAL")
  $VERBOSE && args+=(--verbose)
  # timeout(1) kills a wedged script; the budget is derived from the same knobs as the
  # script's own worst case, so the belt never cuts a converge round short.
  CONVERGE_ROUNDS="${ROUNDS:-${CONVERGE_ROUNDS:-2}}" CONVERGE_TIMEOUT="${CTIMEOUT:-${CONVERGE_TIMEOUT:-600}}" \
  CONVERGE_SETTLE_WAITS="${SETTLE:-${CONVERGE_SETTLE_WAITS:-2}}" \
    timeout -k 30 "$BUDGET" bash "$HERE/wait-for-health.sh" "${args[@]}"
}

case "$STEP" in
  branding|pull|cleanup|heal|detect|gate|up|recreate|restart|health) "step_$STEP" ;;
  *) echo "usage: la-compose-apply.sh branding|pull|cleanup|heal|detect|gate|up|recreate|restart|health --compose-dir DIR [flags]" >&2; exit 2 ;;
esac
