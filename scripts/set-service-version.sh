#!/usr/bin/env bash
# Change the version of ONE service on a deployed portal, without Ansible and without a
# render (TASK-130). Minutes instead of a full deploy (~25 min of render, then pull and the
# health gate of the whole portal).
#
# Each compose template reads its image from the .env, `image: ${<SVC>_IMAGE:-<default>}`
# (roles/la-compose/defaults/main.yml, docker_service_images). This script writes that one
# line in the host's .env (and the -Dhttp.agent=<svc>/<version> token of the JAVA_OPTS line
# that reads the same inventory variable, so the env matches a fresh render too), then
# `compose pull <svc>` and `compose up -d --no-deps <svc>`, and waits for that service's
# health. No other container is touched.
#
# CONTRACT: the inventory keeps the version. Set the same `<var>=<value>` in the inventory
# (the toolkit's release pin, or the generated inventory): the next full deploy then
# renders the same image and env and recreates nothing. If the inventory still says the
# old version, the next deploy writes the old .env back, and the service goes back to it
# (in production only when recreated: the drift warning names it).
#
# Usage, on the controller (the toolkit, a checkout of this repo), for every host given:
#   set-service-version.sh [--host TARGET]... [--hosts FILE] [--ssh-user U] [--ssh-opts "..."]
#                          [--compose-dir /data/docker-compose] [--timeout 600] [--no-pull]
#                          <inventory var>=<value>
#     --hosts FILE: "<inventory_hostname> <ssh target>" per line, as render.sh writes them.
#     A host that does not run the service is a no-op ("SKIP"), so all of a portal's hosts
#     can be given. Without --host/--hosts it runs on this host, as root.
#   e.g. set-service-version.sh --hosts hosts collectory_version=6.3.1
# Prints, per host, "SET-VERSION host=<h> var=<var> services=<s> image=<ref> rc=<n>".
# Exit: 0 all done or skipped, 1 a host failed, 2 usage (or a variable this cannot change).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TABLE="${LA_SERVICE_IMAGES_TABLE:-$HERE/../roles/la-compose/defaults/main.yml}"
COMPOSE_DIR=/data/docker-compose
TIMEOUT=600
PULL=true
ENV_NAMES=""
KIND=""
TARGETS=()
SSH_OPTS="${LA_BUNDLE_SSH_OPTS:--o BatchMode=yes}"
SSH="${LA_SSH:-ssh}"
ASSIGN=""
ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --host) TARGETS+=("$2 $2"); shift 2 ;;
    --hosts) while read -r ih t; do [ -n "$ih" ] && TARGETS+=("$ih ${t:-$ih}"); done <"$2"; shift 2 ;;
    --ssh-user) SSH_OPTS="$SSH_OPTS -l $2"; shift 2 ;;
    --ssh-opts) SSH_OPTS="$2"; shift 2 ;;
    --compose-dir) COMPOSE_DIR="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --no-pull) PULL=false; shift ;;
    --env) ENV_NAMES="$2"; shift 2 ;;      # internal: resolved by the controller
    --kind) KIND="$2"; shift 2 ;;          # internal: resolved by the controller
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
    *=*) ASSIGN="$1"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$ASSIGN" ] || { echo "usage: $(basename "$0") [options] <inventory var>=<value>" >&2; exit 2; }
VAR="${ASSIGN%%=*}"
VALUE="${ASSIGN#*=}"
[[ $VAR =~ ^[a-z][a-z0-9_]*$ ]] && [ -n "$VALUE" ] && [[ ! $VALUE =~ [[:space:]\$\'\"] ]] ||
  { echo "bad assignment: $ASSIGN" >&2; exit 2; }

# The variable -> .env names and kind, from docker_service_images.
if [ -z "$ENV_NAMES" ]; then
  [ -f "$TABLE" ] || { echo "no $TABLE: give --env/--kind" >&2; exit 2; }
  read -r ENV_NAMES KIND < <(python3 - "$TABLE" "$VAR" <<'PY'
import sys, yaml
rows = [r for r in yaml.safe_load(open(sys.argv[1])).get("docker_service_images", []) if r["var"] == sys.argv[2]]
kinds = {r.get("kind", "tag") for r in rows}
print(",".join(r["env"] for r in rows) or "-", kinds.pop() if len(kinds) == 1 else "mixed")
PY
)
  [ "$ENV_NAMES" != "-" ] || { echo "$VAR sets no image (not in docker_service_images)" >&2; exit 2; }
fi
case "$KIND" in
  tag|image) ;;
  derived) echo "$VAR selects the image repository too (see docker_service_images): change it in the inventory and deploy" >&2; exit 2 ;;
  *) echo "$VAR: unsupported kind '$KIND'" >&2; exit 2 ;;
esac

# ---------------------------------------------------------------- controller: fan out
if [ "${#TARGETS[@]}" -gt 0 ]; then
  rest=()
  skip=0
  for a in "${ARGS[@]}"; do
    if [ "$skip" -gt 0 ]; then skip=$((skip - 1)); continue; fi
    case "$a" in
      --host|--hosts|--ssh-user|--ssh-opts|--env|--kind) skip=1 ;;
      *) rest+=("$a") ;;
    esac
  done
  q=$(printf '%q ' "${rest[@]}" --env "$ENV_NAMES" --kind "$KIND")
  pids=(); names=()
  logs=$(mktemp -d); trap 'rm -rf "$logs"' EXIT
  for t in "${TARGETS[@]}"; do
    ih=${t%% *}; target=${t#* }
    # shellcheck disable=SC2086
    ( $SSH $SSH_OPTS "$target" "sudo bash -s -- $q" <"$0" 2>&1 | sed -u "s/^/[$ih] /" | tee "$logs/$ih"; exit "${PIPESTATUS[0]}" ) &
    pids+=("$!"); names+=("$ih")
  done
  failed=0
  for i in "${!pids[@]}"; do
    rc=0; wait "${pids[$i]}" || rc=$?
    [ "$rc" -eq 0 ] || { failed=$((failed + 1)); echo "SET-VERSION host=${names[$i]} rc=$rc"; }
  done
  echo "Keep the inventory in agreement: $VAR=$VALUE (toolkit: the release/variable of the portal;"
  echo "otherwise: the generated inventory), or the next full deploy brings the old version back."
  [ "$failed" -eq 0 ] || { echo "SET-VERSION FAILED on $failed host(s)"; exit 1; }
  # Every host said SKIP: a wrong host list, or the service is not deployed. Not a success.
  grep -qh 'SET-VERSION .* services=.* rc=0$' "$logs"/* ||
    { echo "SET-VERSION FAILED: no host runs a service of $ENV_NAMES"; exit 1; }
  exit 0
fi

# ---------------------------------------------------------------- on the host
cd "$COMPOSE_DIR" || { echo "no compose dir $COMPOSE_DIR" >&2; exit 1; }
[ -f .env ] || { echo "no $COMPOSE_DIR/.env: deploy this host with Ansible first" >&2; exit 1; }
host=$(hostname)
# Exactly as the deploy calls compose (roles/la-compose/tasks/main.yml): .env, then the
# operator's .env-custom, last wins.
envs="$COMPOSE_DIR/.env"
[ -f .env-custom ] && envs="$envs,$COMPOSE_DIR/.env-custom"
export COMPOSE_ENV_FILES="$envs"
compose() { docker compose "$@"; }

# The services whose image reads one of these variables, among those with a container here.
# Not `config --no-interpolate`: it refuses an included file with a variable in a key or a
# list (la_pipelines' `networks: [${DOCKER_NETWORK:-internal}]`), so it failed on every
# pipelines host. Compose itself resolves, twice: with each variable set to a marker (the
# services whose image comes out as that marker read it), and with each variable set empty
# (the shell wins over the env files, and `:-` takes the default: the template's default).
marks=(); blanks=()
for e in ${ENV_NAMES//,/ }; do
  marks+=("$e=set-version.marker/${e,,}"); blanks+=("$e=")
done
marked=$(env "${marks[@]}" docker compose config --format json)
deflt=$(env "${blanks[@]}" docker compose config --format json)
mapfile -t found < <(python3 -c '
import json, sys
marked, deflt = json.loads(sys.argv[2])["services"], json.loads(sys.argv[3])["services"]
for e in sys.argv[1].split(","):
    for n, s in marked.items():
        if s.get("image") == "set-version.marker/" + e.lower():
            print(n, e, deflt[n]["image"])' "$ENV_NAMES" "$marked" "$deflt")
svcs=(); declare -A env_of=(); declare -A def_of=()
for line in "${found[@]}"; do
  read -r s e d <<<"$line"
  [ -n "$(compose ps -a -q "$s" 2>/dev/null)" ] || continue
  svcs+=("$s"); env_of[$s]=$e; def_of[$s]=$d
done
if [ "${#svcs[@]}" -eq 0 ]; then
  echo "SET-VERSION host=$host var=$VAR SKIP: no service of $ENV_NAMES runs here"
  exit 0
fi

# The new reference per variable: the whole value, or the default's repository + the tag.
declare -A ref_of=()
for s in "${svcs[@]}"; do
  e=${env_of[$s]}
  [ -z "${ref_of[$e]:-}" ] || continue
  if [ "$KIND" = image ]; then ref_of[$e]=$VALUE; else
    ref_of[$e]=$(python3 - "${def_of[$s]}" "$VALUE" <<'PY'
import re, sys
v, tag = sys.argv[1], sys.argv[2]
while True:  # the default compose would resolve: ${X:-d} -> d, nested too
    m = re.search(r"\$\{[A-Za-z0-9_]+:-((?:[^${}]|\$(?!\{))*)\}", v)
    if not m:
        break
    v = v[:m.start()] + m.group(1) + v[m.end():]
v = v.split("@", 1)[0]
head, _, last = v.rpartition("/")
last = last.split(":", 1)[0]
print((head + "/" if head else "") + last + ":" + tag)
PY
)
  fi
done

# Write the .env: the image line(s), and the http.agent token of the JAVA_OPTS lines that the
# template renders from this same variable (docker-compose.env.j2: <key>/<<key>_version>).
cp -p .env .env.set-version.bak
trap 'rm -f "$COMPOSE_DIR/.env.set-version.bak"' EXIT
python3 - .env "$VAR" "$VALUE" "$KIND" "$(for e in "${!ref_of[@]}"; do printf '%s=%s\n' "$e" "${ref_of[$e]}"; done)" <<'PY'
import os, re, sys, tempfile
path, var, value, kind, refs = sys.argv[1:]
refs = dict(l.split("=", 1) for l in refs.splitlines() if l)
lines = open(path).read().splitlines()
seen = set()
for i, l in enumerate(lines):
    k = l.split("=", 1)[0]
    if k in refs:
        lines[i] = f"{k}={refs[k]}"; seen.add(k)
    elif l.startswith(f"# set-service-version.sh: {var}="):
        lines[i] = f"# set-service-version.sh: {var}={value}. Keep the inventory in agreement."
    elif kind == "tag" and re.match(r"^[A-Z0-9_]+_JAVA_OPTS=", l):
        lines[i] = re.sub(r"(-Dhttp\.agent=)([A-Za-z0-9_.-]+)/\S+",
                          lambda m: f"{m.group(1)}{m.group(2)}/{value}"
                          if m.group(2).replace("-", "_") + "_version" == var else m.group(0), l)
new = [k for k in refs if k not in seen]
if new:
    lines += ["", f"# set-service-version.sh: {var}={value}. Keep the inventory in agreement."]
    lines += [f"{k}={refs[k]}" for k in new]
st = os.stat(path)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)))
with os.fdopen(fd, "w") as f:
    f.write("\n".join(lines) + "\n")
os.chmod(tmp, st.st_mode & 0o7777)
try:
    os.chown(tmp, st.st_uid, st.st_gid)
except PermissionError:
    pass
os.replace(tmp, path)
PY

# What compose resolves now must be what was asked: a line in .env-custom would win.
bad=$(compose config --format json | python3 -c '
import json, sys
want = dict(a.split("=", 1) for a in sys.argv[1:])
for n, s in json.load(sys.stdin)["services"].items():
    if n in want and s.get("image") != want[n]:
        print(n, s.get("image"))' $(for s in "${svcs[@]}"; do printf '%s=%s ' "$s" "${ref_of[${env_of[$s]}]}"; done))
if [ -n "$bad" ]; then
  mv .env.set-version.bak .env
  echo "SET-VERSION host=$host var=$VAR rc=1: compose does not resolve the new image (.env-custom sets it?): $bad; .env restored"
  exit 1
fi

result() { echo "SET-VERSION host=$host var=$VAR services=$(IFS=,; echo "${svcs[*]}") image=${ref_of[${env_of[${svcs[0]}]}]} rc=$1"; }
if $PULL; then
  # A wrong tag fails here, before anything changed: put the .env back.
  for i in 1 2 3; do
    compose pull --quiet "${svcs[@]}" && break
    [ "$i" -lt 3 ] || { mv .env.set-version.bak .env; echo "pull failed: .env restored"; result 1; exit 1; }
    sleep "${RETRY_DELAY:-10}"
  done
fi
compose up -d --no-deps "${svcs[@]}"

# Health of these services only: healthy, or running when the image declares no healthcheck.
deadline=$(( $(date +%s) + TIMEOUT ))
while :; do
  pending=()
  for s in "${svcs[@]}"; do
    for c in $(compose ps -a -q "$s"); do
      st=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c")
      case "$st" in "running healthy"|"running none") ;; *) pending+=("$s:$st") ;; esac
    done
  done
  [ "${#pending[@]}" -gt 0 ] || break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "not healthy after ${TIMEOUT}s: ${pending[*]}"; result 1; exit 1
  fi
  sleep 5
done
result 0
