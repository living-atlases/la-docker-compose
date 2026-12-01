#!/usr/bin/env bash
# infrastructure/zookeeper.yml.j2: the image is zookeeper:<zookeeper_version> unless an
# inventory sets zookeeper_image, or the version is one la-docker-images derives
# (livingatlases/zookeeper:<version>-brotli). Upstream tags up to 3.9.5 ship libbrotli1
# 1.0.9-2build6 (CVE-2026-111497), so the role's default (3.9.7, forced with set_fact in
# generate-compose.yml) must get the derived image without any inventory pin.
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
    return _unwrap(yaml.safe_load(e.get_template("zookeeper.yml.j2").render(**{"zookeeper_version": "3.9.3", **v}))["services"]["zookeeper"]["image"])

fail = 0
for label, got, want in [
    ("a version without a derived image stays upstream", image(), "zookeeper:3.9.3"),
    ("3.9.7 gets the derived image", image(zookeeper_version="3.9.7"), "livingatlases/zookeeper:3.9.7-brotli"),
    ("zookeeper_image overrides the reference", image(zookeeper_image="livingatlases/zookeeper:3.9.3-brotli"),
     "livingatlases/zookeeper:3.9.3-brotli"),
    ("zookeeper_derived_versions empty turns it off",
     image(zookeeper_version="3.9.7", zookeeper_derived_versions=[]), "zookeeper:3.9.7"),
]:
    ok = got == want
    print(f"[{'PASS' if ok else 'FAIL'}] {label} -> {got}")
    fail |= not ok
import re
forced = re.search(r'name: Force zookeeper version\n\s+ansible.builtin.set_fact:\n\s+zookeeper_version: "([^"]+)"',
                   open("roles/la-compose/tasks/generate-compose.yml").read()).group(1)
got = image(zookeeper_version=forced)
ok = got == f"livingatlases/zookeeper:{forced}-brotli"
print(f"[{'PASS' if ok else 'FAIL'}] the role's forced version ({forced}) gets a derived image -> {got}")
fail |= not ok
raise SystemExit(fail)
PY
