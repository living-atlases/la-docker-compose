#!/usr/bin/env bash
# Apply a rendered bundle to THIS host, as root, the way the Ansible deploy
# does (roles/la-compose/tasks/main.yml from the pre-deploy cleanup to config-restart-apply),
# without Ansible.
#
# v1 scope: REDEPLOY of a portal that already runs. Still Ansible's (phase 2): database
# users/grants/password sync and schema migrations (init-databases.yml), the post-up init
# (Solr collections, CAS admin/OIDC, API keys, GeoServer) and the data artifacts (nameindex,
# SDS layers, shapefiles). A new portal, a new service or a rotated password needs Ansible.
#
# Input: --dir DIR from scripts/bundle/render.sh --export: bundle.tgz, excluded.txt,
# host-state/ (root crontab entries and sysctl.d files the render wrote: an explicit
# allowlist), la-compose-apply.sh, recreate-drifted-services.sh and wait-for-health.sh. The apply metadata travels
# inside the bundle (<compose dir>/.bundle-meta.json, from roles/la-compose/tasks/bundle-meta.yml)
# and is checked BEFORE anything on the host changes: format, and that the bundle was
# rendered for --host (the controller applies many hosts at once; a mix-up must not write
# one host's config over another's).
#
# Steps, each timed ("BUNDLE-TIMING host=<h> phase=apply step=<s> seconds=<n>"):
#   prep      the 'nginx' system user/group (tar restores owners by name), host-state
#   restore   delete the files the PREVIOUS bundle wrote that this one neither carries nor
#             excluded (never app data: only paths a bundle wrote), then untar without
#             touching existing dirs' owners/modes (--no-overwrite-dir: apps chown their own
#             dirs at runtime)
#   volumes   create the external volumes that are missing (la-volumes: driver local, no opts)
# From branding on, every step is la-compose-apply.sh (roles/la-compose/files), the same code
# the Ansible deploy runs (#44); this script only maps .bundle-meta.json onto its flags.
#   branding  docker buildx bake the branding targets when an image with the tag the render
#             computed (a hash of its sources and build inputs) is missing, as build-images.yml
#   pull      pinned tags only when missing, mutable tags always (as build-images.yml)
#   predeploy drop compose state metadata, `down` only with force_recreate, restart unhealthy la_*,
#             hash the watched config trees against .config-hashes
#   gate      abort if `up --remove-orphans` would delete a running service (allow_service_removal)
#   up        --no-recreate (or --force-recreate), then recreate drifted containers: one-shots,
#             running ones with recreate_drifted_running, and the services named in
#             recreate_services or --recreate-services (TASK-131; one left drifted fails)
#   restart   nginx -t + reload; restart the services whose config hash changed and that up
#             did not already recreate; persist .config-hashes only after a good up
#   health    wait-for-health.sh with the deploy's knobs and the same outer timeout
#
# Usage: host-apply.sh --dir DIR --host INVENTORY_HOSTNAME [--state-dir /var/lib/la-bundle]
#                      [--recreate-services svc1,svc2]   (wins over the bundle's recreate_services)
set -euo pipefail

DIR=""
EXPECT_HOST=""
STATE_DIR=/var/lib/la-bundle
MARKER=/run/la-compose-deploy.marker
RECREATE_SERVICES=""
RECREATE_SERVICES_SET=false
SYSCTL_DIR="${LA_BUNDLE_SYSCTL_DIR:-/etc/sysctl.d}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="$2"; shift 2 ;;
    --host) EXPECT_HOST="$2"; shift 2 ;;
    --state-dir) STATE_DIR="$2"; shift 2 ;;
    --marker) MARKER="$2"; shift 2 ;;
    --recreate-services) RECREATE_SERVICES="$2"; RECREATE_SERVICES_SET=true; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$DIR" ] && [ -f "$DIR/bundle.tgz" ] || { echo "--dir must hold bundle.tgz" >&2; exit 2; }
[ -n "$EXPECT_HOST" ] || { echo "--host is required" >&2; exit 2; }

host="$(hostname)"
t0=$(date +%s)
# Seconds for people too: "1826" reads better as "30 min 26 s".
human() { [ "$1" -ge 60 ] && echo "$(( $1 / 60 )) min $(( $1 % 60 )) s" || echo "$1 s"; }
timing() { echo "BUNDLE-TIMING host=$host phase=apply step=$1 seconds=$2 ($(human "$2"))"; }
fail() {
  echo "BUNDLE-FAILED host=$host phase=apply step=$1 rc=$2"
  timing total "$(( $(date +%s) - t0 ))"
  exit "$2"
}
# Each step runs in a subshell with errexit ON: `f || rc=$?` would switch errexit off for the
# whole body of f, and a failed tar or `compose up` in the middle of a step would pass.
step() {
  local name="$1" s rc
  shift
  s=$(date +%s)
  echo "==> [$host] apply: $name"
  set +e
  ( set -e; "$@" )
  rc=$?
  set -e
  timing "$name" "$(( $(date +%s) - s ))"
  [ "$rc" -eq 0 ] || fail "$name" "$rc"
}

# The metadata, read from the tarball itself: nothing is written before it checks out.
meta_path=$(tar -tzPf "$DIR/bundle.tgz" | grep '/\.bundle-meta\.json$' || true)
[ "$(printf '%s' "$meta_path" | grep -c .)" -eq 1 ] ||
  { echo "the bundle must carry exactly one .bundle-meta.json (render it with playbooks/bundle-render.yml)"; fail check 1; }
mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"
META="$STATE_DIR/bundle-meta.json"
tar -xzOPf "$DIR/bundle.tgz" "$meta_path" >"$META"
meta() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."): v=v[k]
print(json.dumps(v) if isinstance(v,(list,dict)) else ("true" if v is True else "false" if v is False else v))' "$META" "$1"; }
# A knob an older render did not write: the role's default.
meta_or() { meta "$1" 2>/dev/null || echo "$2"; }
[ "$(meta format)" = 1 ] || { echo "unknown bundle format $(meta format)"; fail check 1; }
[ "$(meta inventory_hostname)" = "$EXPECT_HOST" ] ||
  { echo "this bundle was rendered for $(meta inventory_hostname), not $EXPECT_HOST"; fail check 1; }
COMPOSE_DIR=$(meta compose_dir)
[ "$meta_path" = "$COMPOSE_DIR/.bundle-meta.json" ] || { echo "meta at $meta_path, compose dir $COMPOSE_DIR"; fail check 1; }
# v1 is a redeploy: databases, users and the post-up init are still Ansible's, so a host the
# Ansible deploy never reached gets a stack with empty datastores. Refuse it.
[ -f "$COMPOSE_DIR/docker-compose.yml" ] ||
  { echo "no $COMPOSE_DIR/docker-compose.yml: this host was never deployed with Ansible, which the first deploy still needs"; fail check 1; }

compose() { (cd "$COMPOSE_DIR" && docker compose "$@"); }

# The image GC (docker-housekeeping, #428) skips while a deploy is in progress.
touch "$MARKER"
trap 'rm -f "$MARKER"' EXIT

prep() {
  getent group nginx >/dev/null || groupadd --system nginx
  id nginx >/dev/null 2>&1 || useradd --system --gid nginx --no-create-home --shell /usr/sbin/nologin nginx
  local hs="$DIR/host-state" f
  if [ -f "$hs/crontab-root" ]; then
    # Merge by the "#Ansible: <name>" markers the cron module writes: replace or add each job,
    # leave every other line of root's crontab alone.
    crontab -l 2>/dev/null >"$STATE_DIR/crontab.old" || : >"$STATE_DIR/crontab.old"
    python3 - "$STATE_DIR/crontab.old" "$hs/crontab-root" >"$STATE_DIR/crontab.new" <<'PY'
import sys
def jobs(lines):
    out, name = {}, None
    for l in lines:
        if l.startswith('#Ansible: '):
            name = l[len('#Ansible: '):].strip()
        elif name is not None:
            out[name] = l
            name = None
    return out
old = open(sys.argv[1]).read().splitlines()
new = jobs(open(sys.argv[2]).read().splitlines())
res, skip = [], False
for l in old:
    if skip:
        skip = False
    elif l.startswith('#Ansible: ') and l[len('#Ansible: '):].strip() in new:
        skip = True
    else:
        res.append(l)
for name, job in new.items():
    res += ['#Ansible: ' + name, job]
print('\n'.join(res))
PY
    cmp -s "$STATE_DIR/crontab.old" "$STATE_DIR/crontab.new" || crontab "$STATE_DIR/crontab.new"
  fi
  for f in "$hs"/sysctl.d/*.conf; do
    [ -f "$f" ] || continue
    cmp -s "$f" "$SYSCTL_DIR/$(basename "$f")" && continue
    install -m 0644 "$f" "$SYSCTL_DIR/$(basename "$f")"
    sysctl -p "$SYSCTL_DIR/$(basename "$f")" >/dev/null
  done
}

restore() {
  tar -tzPf "$DIR/bundle.tgz" | grep -v '/$' | sort >"$STATE_DIR/files.new"
  if [ -f "$STATE_DIR/files.applied" ]; then
    # Dropped = in the previous bundle, not in this one, and not under a path this capture
    # excluded (a config dir that grew past --max-mb is not a config dir that went away).
    python3 - "$STATE_DIR/files.applied" "$STATE_DIR/files.new" "$DIR/excluded.txt" <<'PY' >"$STATE_DIR/files.dropped"
import os, sys
prev = set(open(sys.argv[1]).read().splitlines())
new = set(open(sys.argv[2]).read().splitlines())
excl = []
if os.path.exists(sys.argv[3]):
    excl = [l.split(' ', 1)[1] for l in open(sys.argv[3]).read().splitlines() if ' ' in l]
for f in sorted(prev - new):
    if not any(f == e or f.startswith(e.rstrip('/') + '/') for e in excl):
        print(f)
PY
    while IFS= read -r f; do
      if [ -f "$f" ] || [ -L "$f" ]; then rm -f -- "$f"; echo "removed (dropped by the render) $f"; fi
    done <"$STATE_DIR/files.dropped"
  fi
  tar -xzf "$DIR/bundle.tgz" -P --no-overwrite-dir
  mv "$STATE_DIR/files.new" "$STATE_DIR/files.applied"
}

volumes() {
  local v
  compose config --format json | python3 -c '
import json, sys
for k, v in (json.load(sys.stdin).get("volumes") or {}).items():
    if v.get("external"):
        print(v.get("name") or k)' >"$STATE_DIR/volumes"
  while read -r v; do
    docker volume inspect "$v" >/dev/null 2>&1 && continue
    docker volume create --driver local "$v" >/dev/null
    echo "created volume $v"
  done <"$STATE_DIR/volumes"
}

# The steps from here on are the role's too: roles/la-compose/files/la-compose-apply.sh,
# shipped next to this script by render.sh --export. Only the knobs are mapped here, from the
# bundle's metadata onto its flags.
APPLY="$DIR/la-compose-apply.sh"
[ -f "$APPLY" ] || { echo "no $APPLY: export the bundle again with scripts/bundle/render.sh --export"; fail check 1; }
apply_step() { bash "$APPLY" "$1" --compose-dir "$COMPOSE_DIR" --state-dir "$STATE_DIR" "${@:2}"; }
words() { meta "$1" | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin)))'; }
flag() { [ "$(meta_or "$1" false)" = true ] && echo "$2" || true; }

branding() {
  # shellcheck disable=SC2046
  apply_step branding --targets "$(words branding_bake_targets)" --images "$(words branding_images)" $(flag branding_rebuild --rebuild)
}

pull() {
  [ "$(meta pull)" = true ] || { echo "no docker_registry: nothing to pull"; return 0; }
  apply_step pull --policy "$(meta pull_policy)"
}

# The meta's config watch list as the detect step reads it, one "service dir [extra dirs]" per
# line: the same lines config-restart-detect.yml feeds it (scripts/test-i18n-overlay.sh).
watch_lines() {
  meta config_watch | python3 -c '
import json, sys
for e in json.load(sys.stdin): print(e["service"], e["path"], *e.get("extra_paths", []))'
}

# As the role: cleanup, (the role provisions databases here), heal, detect. The epoch is the
# start of this apply: the config was restored after it, so a container started since (heal
# restarted it, say) already reads the new config and is not restarted again.
predeploy() {
  # shellcheck disable=SC2046
  apply_step cleanup $(flag force_recreate --force-recreate)
  # shellcheck disable=SC2046
  apply_step heal $(flag docker_desktop_workaround --desktop-workaround)
  watch_lines | apply_step detect --watch - --epoch "$t0"
}

gate() {
  # shellcheck disable=SC2046
  apply_step gate $(flag allow_service_removal --allow-service-removal)
}

up() {
  if [ "$(meta force_recreate)" = true ]; then apply_step up --force-recreate; return 0; fi
  apply_step up
  local names="$RECREATE_SERVICES" args=()
  if ! $RECREATE_SERVICES_SET; then
    names=$(meta_or recreate_services '[]' | python3 -c 'import json,sys; print(",".join(json.load(sys.stdin)))')
  fi
  [ "$(meta recreate_drifted_running)" = true ] && args+=(--running)
  [ -z "$names" ] || args+=(--only "$names")
  apply_step recreate "${args[@]}"
}

restart() {
  # shellcheck disable=SC2046
  apply_step restart $([ "$(meta_or config_change_restart true)" = true ] || echo --no-restart)
}

health() {
  # shellcheck disable=SC2046
  apply_step health --budget "$(meta health.budget)" --timeout "$(meta health.timeout)" \
    --interval "$(meta health.interval)" --rounds "$(meta health.converge_rounds)" \
    --converge-timeout "$(meta health.converge_timeout)" --settle-waits "$(meta health.converge_settle_waits)" \
    $(flag verbose_health_check --verbose)
}

step prep prep
step restore restore
step volumes volumes
step branding branding
step pull pull
step predeploy predeploy
step gate gate
step up up
step restart restart
step health health
echo "NOTE: not done here, only the regular deploy (Ansible) does them: database users/grants/password sync and"
echo "      schema migrations (init-databases.yml), and the post-up init (Solr collections, CAS admin/OIDC,"
echo "      API keys, GeoServer). A redeploy that adds a service or rotates a password needs the regular deploy."
timing total "$(( $(date +%s) - t0 ))"
