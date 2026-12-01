#!/usr/bin/env bash
# infrastructure/postgres.yml.j2: the image is postgis/postgis:16-3.7-alpine unless
# postgres_image says otherwise. 16-3.4-alpine stopped being rebuilt in 2024-10 (PostgreSQL
# 16.4, without the 12-nov-2026 fixes), so the default must not fall back to it; the default
# stays on major 16 (the data volume is used as is) and on Alpine (musl collation).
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

def image(**v):
    return _unwrap(yaml.safe_load(e.get_template("postgres.yml.j2").render(**v))["services"]["postgres"]["image"])

fail = 0
for label, got, want in [
    ("default is postgis 16-3.7-alpine", image(), "postgis/postgis:16-3.7-alpine"),
    ("postgres_image overrides the reference", image(postgres_image="postgis/postgis:16-3.5-alpine"),
     "postgis/postgis:16-3.5-alpine"),
]:
    ok = got == want
    print(f"[{'PASS' if ok else 'FAIL'}] {label} -> {got}")
    fail |= not ok
d = image()
ok = d.split(":")[1].startswith("16-") and d.endswith("-alpine") and "16-3.4" not in d
print(f"[{'PASS' if ok else 'FAIL'}] default stays on major 16, Alpine, not the frozen 16-3.4 -> {d}")
fail |= not ok
raise SystemExit(fail)
PY
