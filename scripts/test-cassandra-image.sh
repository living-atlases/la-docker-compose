#!/usr/bin/env bash
# infrastructure/cassandra.yml.j2: the image is cassandra:<cassandra_version>, except for the
# versions la-docker-images derives (livingatlases/cassandra:<version>-brotli). Upstream's
# cassandra:3.11.19 is end of life and keeps libbrotli1 1.0.9-2build6 (CVE-2026-111497), so a
# portal pinned to it gets the derived image without touching its inventory. Both the node and
# the keyspace loader use the same image. cassandra_image overrides the whole reference.
set -eu
cd "$(dirname "$0")/.."
PY="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}python3"
command -v "$PY" >/dev/null || PY=python3
"$PY" - <<'PY'
import jinja2, yaml
from ansible.plugins.filter.core import FilterModule as Core
import re
_unwrap = lambda v: re.sub(r"^\$\{[A-Z0-9_]+:-(.*)\}$", r"\1", v)  # ${<SVC>_IMAGE:-ref} -> ref (TASK-130)
e = jinja2.Environment(loader=jinja2.FileSystemLoader("roles/la-compose/templates/docker-compose/infrastructure"),
                       trim_blocks=True)
for f in ("to_json", "bool"):
    e.filters[f] = Core().filters()[f]

def images(**v):
    s = yaml.safe_load(e.get_template("cassandra.yml.j2").render(**v))["services"]
    return {_unwrap(s["cassandra"]["image"]), _unwrap(s["cassandra-load-keyspace"]["image"])}

fail = 0
for label, got, want in [
    ("default stays upstream 5.0.6", images(), {"cassandra:5.0.6"}),
    ("4.x stays upstream", images(cassandra_version="4.1.10"), {"cassandra:4.1.10"}),
    ("3.11.19 gets the derived image", images(cassandra_version="3.11.19"),
     {"livingatlases/cassandra:3.11.19-brotli"}),
    ("an older 3.11 is not derived", images(cassandra_version="3.11.16"), {"cassandra:3.11.16"}),
    ("cassandra_image overrides the reference",
     images(cassandra_version="3.11.19", cassandra_image="cassandra:3.11.19"), {"cassandra:3.11.19"}),
    ("cassandra_derived_versions empty turns it off",
     images(cassandra_version="3.11.19", cassandra_derived_versions=[]), {"cassandra:3.11.19"}),
]:
    ok = got == want
    print(f"[{'PASS' if ok else 'FAIL'}] {label} -> {sorted(got)}")
    fail |= not ok
raise SystemExit(fail)
PY
