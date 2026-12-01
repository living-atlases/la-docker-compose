#!/usr/bin/env bash
# run-tests: docker network
# bie_index_argument_blocking (defaults/main.yml) bounds the page-size arguments of the species
# web service at nginx. This renders the default list through nginx_vhost's own location
# fragment, loads it into a real nginx (`nginx -t` must accept the regexes), and probes it:
# ordinary pages pass, anything that is not a plain small number gets a 403, percent-encoded
# and signed values included. It also checks that the ala-install bie-index role hands the
# list to the /search and catch-all locations, the two that take these arguments.
#
# ~5s, needs Docker and the ala-install submodule; no cluster.
set -eu
cd "$(dirname "$0")/.."

FRAGMENT=ala-install/ansible/roles/nginx_vhost/templates/fragment_73_location.j2
BIE_TASKS=ala-install/ansible/roles/bie-index/tasks/main.yml
[ -f "$FRAGMENT" ] || { echo "[FAIL] ala-install is not checked out"; exit 1; }

PY=.venv-molecule/bin/python3
[ -x "$PY" ] || PY=python3
IMAGE="${NGINX_IMAGE:-nginx:1.30}"
NAME="la_test_bie_arg_bounds_$$"
WORK="$(mktemp -d)"
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

"$PY" - "$WORK" "$FRAGMENT" "$BIE_TASKS" <<'PY'
import re
import sys

import yaml
from jinja2 import ChainableUndefined, Environment, FileSystemLoader

work, fragment, bie_tasks = sys.argv[1:4]

def fail(msg):
    print(f"[FAIL] {msg}", file=sys.stderr)
    sys.exit(1)

rules = yaml.safe_load(open("roles/la-compose/defaults/main.yml"))["bie_index_argument_blocking"]
if {r["field"] for r in rules} != {"rows", "pagesize", "limit", "start"}:
    fail(f"unexpected fields: {rules}")

# The role must pass the list on the locations these arguments reach.
tasks = yaml.safe_load(open(bie_tasks))
vhost = next((t for t in tasks if t.get("name") == "add nginx vhost if configured"), None)
if vhost is None:
    fail("bie-index nginx vhost task not found")
paths = {p["path"]: p for p in vhost["vars"]["nginx_paths"]}
for path in ("{{bie_index_context_path}}/search", "{{bie_index_context_path}}"):
    if "bie_index_argument_blocking" not in str(paths.get(path, {}).get("block_by_arguments")):
        fail(f"{path} does not get block_by_arguments from bie_index_argument_blocking")
print("[PASS] the bie-index role bounds /search and its catch-all")

env = Environment(loader=FileSystemLoader(fragment.rsplit("/", 1)[0]), undefined=ChainableUndefined)
env.filters["bool"] = lambda v: str(v).strip().lower() in ("true", "yes", "on", "1")
rendered = env.get_template(fragment.rsplit("/", 1)[1]).render(
    item={"path": "/search", "block_by_arguments": rules})
blocks = re.findall(r"^\s*if \( \$arg_.*?\n\s*}\n", rendered, re.S | re.M)
if len(blocks) != len(rules):
    fail(f"expected {len(rules)} if-blocks from the fragment, got {len(blocks)}:\n{rendered}")
body = "".join(blocks)
open(f"{work}/nginx.conf", "w").write(f"""
events {{}}
http {{
  server {{
    listen 8080;
    location /search {{
{body}
      return 200 "ok\\n";
    }}
    location / {{
{body}
      return 200 "ok\\n";
    }}
  }}
}}
""")
PY

docker run -d --name "$NAME" -v "$WORK/nginx.conf:/etc/nginx/nginx.conf:ro" "$IMAGE" >/dev/null
for _ in $(seq 1 20); do
    docker exec "$NAME" curl -s -o /dev/null http://127.0.0.1:8080/ 2>/dev/null && break
    sleep 0.25
done
docker exec "$NAME" nginx -t -q || { echo "[FAIL] nginx rejects the rendered rules"; docker logs "$NAME"; exit 1; }

failures=0
probe() {
    local expected="$1" query="$2" code
    code=$(docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:8080$query")
    if [ "$code" = "$expected" ]; then
        echo "[PASS] $expected $query"
    else
        echo "[FAIL] $query answered $code, expected $expected"
        failures=$((failures + 1))
    fi
}

probe 200 "/search?q=Acacia"
probe 200 "/search?q=Acacia&rows=10&start=20"
probe 200 "/search?q=Acacia&pageSize=0"
probe 200 "/search?q=Acacia&rows=9999&start=99999"
probe 200 "/search/auto?q=Aca&limit=10"
probe 200 "/search?q=Acacia&rows="
probe 403 "/search?q=Acacia&rows=10000"
probe 403 "/search?q=Acacia&rows=1000000"
probe 403 "/search?q=Acacia&pageSize=100000"
probe 403 "/search?q=Acacia&PAGESIZE=100000"
probe 403 "/search/auto?q=Aca&limit=50000"
probe 403 "/search?q=Acacia&start=100000"
probe 403 "/search?q=Acacia&rows=%31%30%30%30%30%30"
probe 403 "/search?q=Acacia&rows=+100000"
probe 403 "/search?q=Acacia&rows=-1"
probe 200 "/imageSearch/urn:lsid:x?rows=5"
probe 403 "/imageSearch/urn:lsid:x?rows=100000"

[ "$failures" -eq 0 ] || exit 1
echo "[PASS] bie-index page-size bounds hold in nginx ($IMAGE)"
