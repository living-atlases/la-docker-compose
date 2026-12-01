#!/usr/bin/env python3
"""List the floating images of a rendered compose project (TASK-139).

Usage: image-pins.py COMPOSE_DIR TABLE_JSON

Reads the files docker-compose.yml includes (a leftover of a service moved away is not
judged) and every `image:` in them. A reference floats when, after taking the defaults of
`${VAR:-default}` (nested ones too, `${TAG:-latest}`), its tag is `latest` or it has no tag
at all, and it is not pinned by digest (`@sha256:`). TABLE_JSON is docker_service_images:
it maps the .env variable to the inventory variable that sets the version.

Prints a JSON list, one entry per floating image:
  {"file", "env", "ref", "var", "exempt"}   (var/exempt empty when the table has no row)
"""
import json
import os
import re
import sys

compose_dir, table = sys.argv[1], json.loads(sys.argv[2])


def resolve(v):
    """The value compose resolves with an empty environment: every ${X:-d} -> d."""
    while True:
        m = re.search(r"\$\{[A-Za-z0-9_]+:-((?:[^${}]|\$(?!\{))*)\}", v)
        if not m:
            return v
        v = v[:m.start()] + m.group(1) + v[m.end():]


def floats(ref):
    if "@sha256:" in ref:
        return False
    last = ref.rsplit("/", 1)[-1]
    return ":" not in last or last.endswith(":latest")


def row(env):
    for r in table:
        if env == r["env"]:
            return r
        if r.get("hub") and env.startswith(r["env"][:-len("IMAGE")]) and env.endswith("_IMAGE"):
            return r
    return {}


includes = []
if not os.path.isfile(os.path.join(compose_dir, "docker-compose.yml")):
    print("[]")
    sys.exit(0)
with open(os.path.join(compose_dir, "docker-compose.yml")) as f:
    inside = False
    for line in f:
        if re.match(r"^include:\s*$", line):
            inside = True
            continue
        if inside and re.match(r"^\S", line):
            inside = False
        m = re.match(r"^\s+-\s+(?:path:\s*)?(\S+\.ya?ml)\s*$", line) if inside else None
        if m:
            includes.append(m.group(1))

out = []
for inc in includes:
    path = os.path.join(compose_dir, inc)
    if not os.path.isfile(path):
        continue
    for line in open(path):
        m = re.match(r"^\s*image:\s*['\"]?(.*?)['\"]?\s*$", line)
        if not m:
            continue
        raw = m.group(1)
        ref = resolve(raw)
        if not floats(ref):
            continue
        e = re.match(r"^\$\{([A-Z0-9_]+):-", raw)
        env = e.group(1) if e else ""
        r = row(env) if env else {}
        out.append({"file": inc, "env": env, "ref": ref, "var": r.get("var", ""),
                    "exempt": r.get("exempt", "")})
print(json.dumps(out))
