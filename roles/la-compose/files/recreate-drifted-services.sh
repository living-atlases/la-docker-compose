#!/bin/bash
# Recreate the containers whose compose definition changed.
#
# The deploy runs `docker compose up --no-recreate` so live services are never torn
# down. That also leaves every existing container on its OLD definition:
#  - exited one-shots (branding-init, certs-init...): compose re-runs the same container
#    with the old command, build after build. #422: branding-init gained a
#    `chmod -R a+rX /output`, the rendered compose had it, and the hub's branding volume
#    stayed 0640 (nginx 403). These are always safe to recreate: nothing is running.
#  - running services, with --running only: a changed image, env or mount never
#    applies, and `docker compose restart` does not re-read env either (a Java 17
#    --add-opens in BIOCACHE_HUB_JAVA_OPTS never reached la_biocache-hub). Recreating
#    one takes that service down for its own restart; the caller decides whether that
#    is acceptable (it is not in production, where only the drift warning is given).
#  - the services named with --only a,b (docker_recreate_services, TASK-131): the
#    operator's way to apply a version change in production without recreating the rest.
#    Recreated when drifted, whatever their state, with or without --running. One that is
#    still drifted afterwards (its recreate failed) makes the exit status 3, so the deploy
#    fails instead of ending in a warning.
#
# Only containers whose config-hash label differs from the current definition are
# touched, one-shots only when exited with no restart policy, and --no-deps keeps
# everything else as it is.
#
# Usage (from the compose project directory):
#   recreate-drifted-services.sh [--running] [--only svc1,svc2]
# Prints "recreated <svc>" per service; for each --only name "present <svc>" (it is in this
# project; the callers check across hosts that every name exists somewhere) or "requested
# <svc>: not in this project"; the running services left drifted as WARN lines with the
# exact ways to apply them; and last "recreated N".
# Exit: 0, or 3 when a service named with --only is still drifted.
set -u

running=false
only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --running) running=true; shift ;;
    --only) only=${2:-}; shift 2 ;;
    --only=*) only=${1#--only=}; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
only=" ${only//,/ } "
requested() { [[ $only == *" $1 "* ]]; }

hashes=$(docker compose config --hash '*' 2>/dev/null)
n=0
left=""
while read -r svc want; do
  [ -n "$svc" ] || continue
  cid=$(docker compose ps -a -q "$svc" 2>/dev/null | head -1)
  [ -n "$cid" ] || continue
  read -r status policy have < <(docker inspect -f \
    '{{.State.Status}} {{.HostConfig.RestartPolicy.Name}} {{index .Config.Labels "com.docker.compose.config-hash"}}' \
    "$cid" 2>/dev/null)
  [ -n "$have" ] && [ "$have" != "$want" ] || continue
  if ! requested "$svc"; then
    case "$status" in
      exited)
        case "$policy" in ""|no) ;; *) $running || continue ;; esac ;;
      running|restarting)
        $running || { left="$left $svc"; continue; } ;;
      *) continue ;;
    esac
  fi
  if docker compose up -d --no-deps --force-recreate "$svc" >/dev/null; then
    echo "recreated $svc"
    n=$((n + 1))
  else
    echo "FAILED to recreate $svc" >&2
  fi
done <<<"$hashes"

# The requested names: here or not, and still drifted after all this?
failed=""
for svc in $only; do
  want=$(awk -v s="$svc" '$1==s {print $2}' <<<"$hashes")
  if [ -z "$want" ]; then
    echo "requested $svc: not in this project"
    continue
  fi
  echo "present $svc"
  cid=$(docker compose ps -a -q "$svc" 2>/dev/null | head -1)
  [ -n "$cid" ] || continue
  have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$cid" 2>/dev/null)
  if [ -n "$have" ] && [ "$have" != "$want" ]; then
    echo "requested $svc: still drifted (its recreate failed: see above)"
    failed="$failed $svc"
  fi
done

if [ -n "$left" ]; then
  list=$(echo $left | tr ' ' ',')
  echo "WARN: --no-recreate left changed service definitions unapplied:$left"
  echo "WARN: apply them (each one restarts, nothing else is touched) by deploying with docker_recreate_services=$list:"
  echo "WARN:   ansiblew / la-toolkit deploy line: add it to --extra, e.g. --extra=\"auto_deploy=true docker_recreate_services=$list\""
  echo "WARN:   la-toolkit: or add docker_recreate_services=$list under [all:vars] in the portal's Ansible Extras for that deploy, then remove it"
  echo "WARN:   ansible-playbook: -e docker_recreate_services=$list"
fi
echo "recreated $n"
[ -z "$failed" ] || exit 3
