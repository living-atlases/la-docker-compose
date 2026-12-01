#!/usr/bin/env bash
# Image references of every compose template (TASK-130, TASK-139). No hosts, no Docker.
#
# 1. Every `image:` of templates/docker-compose/** reads a .env variable,
#    `${<SVC>_IMAGE:-<the reference rendered from the inventory>}`, and that variable is a
#    row of docker_service_images (roles/la-compose/defaults/main.yml): the row names the
#    inventory variable that sets the version, which is what the production guard and
#    scripts/set-service-version.sh print. The only literals left are pinned one-shot
#    helpers and the locally built branding image. A row no template uses fails too.
# 2. Datastores and i18n do not float: mysql, mongo and ala-i18n render a fixed version.
# 3. The guard (tasks/check-image-pins.yml) on a rendered compose dir: with
#    la_env=production an enabled service that resolves to latest (or to no tag at all)
#    fails the deploy naming the inventory variable; ci warns and goes on; a digest pin
#    counts as pinned; l-a-site-certs is exempt (a dated tag would freeze a 90-day cert);
#    a file the project does not include is not judged.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
PY="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}python3"
command -v "$PY" >/dev/null || PY=python3
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-$(command -v ansible-playbook || echo .venv-molecule/bin/ansible-playbook)}
fail=0

"$PY" - <<'PY' || fail=1
import glob, re, yaml, jinja2
from ansible.plugins.filter.core import FilterModule as Core

defaults = yaml.safe_load(open("roles/la-compose/defaults/main.yml"))
table = defaults.get("docker_service_images") or []
rows = {r["env"]: r for r in table}
fail = 0
def check(ok, msg):
    global fail
    print(("[PASS] " if ok else "[FAIL] ") + msg)
    fail |= not ok

check(len(table) > 30, f"docker_service_images has a row per service image ({len(table)} rows)")
for r in table:
    check({"env", "var"} <= set(r) and r["env"].endswith("_IMAGE"),
          f"row {r} names the .env variable (*_IMAGE) and the inventory variable")

# Pinned helpers and local builds: never pulled by a version anyone changes.
LITERAL_OK = [
    r"^curlimages/curl:\d+\.\d+\.\d+$",                    # one-shot readiness gates
    r"^branding-builder\{\{ inst\.suffix \}\}:",          # built on the host, pull_policy: never
]
wrapped = re.compile(r"^\$\{([A-Z0-9_]+?)(\{\{[^}]*\}\})?_IMAGE:-(.+)\}$")
used = set()
for f in sorted(glob.glob("roles/la-compose/templates/docker-compose/**/*.j2", recursive=True)):
    for n, line in enumerate(open(f), 1):
        m = re.match(r"^\s*image:\s*(.*?)\s*$", line)
        if not m:
            continue
        v, where = m.group(1), f"{f.split('templates/')[1]}:{n}"
        w = wrapped.match(v)
        if w:
            env = w.group(1) + "_IMAGE"
            used.add(env)
            check(env in rows, f"{where}: {env} is a row of docker_service_images")
            if w.group(2):
                check(rows.get(env, {}).get("hub", False),
                      f"{where}: {env} carries the hub suffix and its row says hub: true")
        else:
            check(any(re.match(p, v) for p in LITERAL_OK),
                  f"{where}: literal image without a .env variable: {v}")
for env in rows:
    check(env in used, f"row {env} is used by a template")

# 2. Datastores and i18n render a fixed version with the role defaults alone.
e = jinja2.Environment(loader=jinja2.FileSystemLoader("roles/la-compose/templates/docker-compose"),
                       trim_blocks=True)
for k in ("to_json", "bool"):
    e.filters[k] = Core().filters()[k]
base = {k: v for k, v in defaults.items() if isinstance(v, (str, int, bool, list))}
base.update(i18n={"volume": {"name": "i18n"}}, docker_registry="", data_dir="/data")
def image(tpl, svc, **v):
    raw = yaml.safe_load(e.get_template(tpl).render(**{**base, **v}))["services"][svc]["image"]
    return wrapped.match(raw).group(3) if wrapped.match(raw) else raw
for tpl, svc, want in [
    ("infrastructure/mysql.yml.j2", "mysql", "mysql:8.0.46-debian"),
    ("infrastructure/mongodb.yml.j2", "mongodb", "mongo:7.0.48"),
    ("infrastructure/i18n.yml.j2", "i18n-init", "ala-i18n:0.6.228"),
]:
    try:
        got = image(tpl, svc)
    except Exception as ex:  # a template that needs more context than given
        got = f"render error: {ex}"
    check(got == want, f"{tpl} defaults to {want} (got {got})")
check(image("infrastructure/mysql.yml.j2", "mysql", mysql_image="mysql:8.0.45-debian") == "mysql:8.0.45-debian",
      "mysql_image overrides the mysql reference")
check("sensitive_data_docker_tag" not in defaults,
      "no dead sensitive_data_docker_tag default (the template reads sensitive_data_image)")
raise SystemExit(fail)
PY

# 3. The guard, on a rendered compose dir.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/roles/pins/tasks" "$tmp/cd/services" "$tmp/cd/infrastructure"
ln -s "$repo/roles/la-compose/defaults" "$tmp/roles/pins/defaults"
ln -s "$repo/roles/la-compose/files" "$tmp/roles/pins/files"
if [ -f "$repo/roles/la-compose/tasks/check-image-pins.yml" ]; then
  ln -s "$repo/roles/la-compose/tasks/check-image-pins.yml" "$tmp/roles/pins/tasks/main.yml"
else
  echo "[FAIL] roles/la-compose/tasks/check-image-pins.yml does not exist"; exit 1
fi
cat >"$tmp/play.yml" <<'PLAY'
- hosts: all
  gather_facts: false
  roles: [pins]
PLAY
printf 'localhost ansible_connection=local ansible_become=false ansible_python_interpreter=%s\n' "$(command -v python3)" >"$tmp/inv.ini"

compose() {  # collectory-ref pipelines-ref
  cat >"$tmp/cd/docker-compose.yml" <<'YML'
name: la
include:
  - ./services/collectory.yml
  - ./services/pipelines.yml
  - ./infrastructure/nginx.yml
  - ./infrastructure/mysql.yml
YML
  printf 'services:\n  collectory:\n    image: ${COLLECTORY_IMAGE:-%s}\n' "$1" >"$tmp/cd/services/collectory.yml"
  printf 'services:\n  la_pipelines:\n    image: ${LA_PIPELINES_IMAGE:-%s}\n' "$2" >"$tmp/cd/services/pipelines.yml"
  printf 'services:\n  certs-init:\n    image: ${CERTS_INIT_IMAGE:-livingatlases/l-a-site-certs:latest}\n  nginx:\n    image: ${NGINX_IMAGE:-nginx:1.30}\n' >"$tmp/cd/infrastructure/nginx.yml"
  printf 'services:\n  mysql:\n    image: ${MYSQL_IMAGE:-mysql:8.0.46-debian}\n' >"$tmp/cd/infrastructure/mysql.yml"
  # Not included by docker-compose.yml: a leftover of a service moved away.
  printf 'services:\n  alerts:\n    image: ${ALERTS_IMAGE:-livingatlases/alerts:latest}\n' >"$tmp/cd/services/alerts.yml"
}
guard() {  # label, expect ok|fail, la_env, then grep patterns: +must -must-not
  local label=$1 want=$2 env=$3 rc=0; shift 3
  "$ANSIBLE_PLAYBOOK" -i "$tmp/inv.ini" "$tmp/play.yml" -e docker_compose_data_dir="$tmp/cd" \
    -e la_env="$env" >"$tmp/log" 2>&1 || rc=$?
  local got=ok; [ "$rc" -eq 0 ] || got=fail
  local ok=true p
  [ "$got" = "$want" ] || ok=false
  for p in "$@"; do
    case "$p" in
      +*) grep -q -- "${p#+}" "$tmp/log" || { ok=false; echo "   missing: ${p#+}"; } ;;
      -*) ! grep -q -- "${p#-}" "$tmp/log" || { ok=false; echo "   unexpected: ${p#-}"; } ;;
    esac
  done
  if $ok; then echo "[PASS] guard: $label ($got)"; else
    echo "[FAIL] guard: $label (want $want, got $got)"; tail -25 "$tmp/log"; fail=1; fi
}

compose "livingatlases/collectory:latest" 'livingatlases/la-pipelines:${TAG:-latest}'
guard "production, collectory and pipelines on latest" fail production \
  +collectory_version +COLLECTORY_IMAGE +la_pipelines_docker_tag -alerts_version -la_site_certs_version -mysql_image
guard "ci, the same: warns and goes on" ok ci +WARN +collectory_version -alerts_version
compose "livingatlases/collectory:3.1.0" "livingatlases/la-pipelines:latest@sha256:4d85fd9d06da517f9ce537b79ab42317d3bb3cabe248d1079780a92afb5feb13"
guard "production, collectory pinned and pipelines pinned by digest" ok production -WARN
compose "livingatlases/collectory" "livingatlases/la-pipelines:1.2.3"
guard "production, collectory with no tag at all" fail production +collectory_version -la_pipelines_docker_tag
compose "reg.example:5000/livingatlases/collectory" "livingatlases/la-pipelines:1.2.3"
guard "production, a registry port is not a tag" fail production +collectory_version
exit $fail
