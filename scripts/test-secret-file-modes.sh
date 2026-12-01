#!/bin/bash
#
# test-secret-file-modes.sh
#
# A file the role writes with a password in it must not be readable by every
# local user (TASK-138). The .env carried MYSQL_ROOT_PASSWORD, MONGODB_ROOT_PASSWORD,
# POSTGRES_PASSWORD and CAS_DB_PASSWORD at 0644, and four compose files carry a
# password inline (mysql healthcheck, alerts, geoserver, geonetwork).
#
# Three checks, all static (no ansible run, ~1s):
#   1. Every template/copy task in roles/la-compose/tasks whose source references
#      a password/secret variable writes with a mode that gives others nothing.
#   2. .env-custom is created with force: no, so its template task never touches
#      an existing file: a separate task must bring an old 0644 one to 0600.
#   3. The deploy-failure dump (docker logs of failing containers, in /tmp) is
#      created with umask 077.
#
# Usage: bash scripts/test-secret-file-modes.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON="${PYTHON:-python3}"

"$PYTHON" - "$REPO_DIR/roles/la-compose" <<'PYTHON'
import glob, os, re, sys
import yaml

role = sys.argv[1]
# A variable whose name says it holds a secret. Not apikey_*: that is the
# apikey service (its version and port), not a key.
SECRET = re.compile(r'\{\{[^}]*?\b[a-z0-9_.]*(password|passwd|secret)[a-z0-9_]*\b[^}]*\}\}', re.I)
PRIVATE = {'0600', '0400', '0640', '0440', '600', '400', '640', '440'}
# Known exceptions, each with the reason it cannot be private yet. Keep it short.
ALLOWED = {
    # `docker cp` into la_geoserver, where it lands root-owned and runs as the
    # image's user: 0700 on the host would make it unreadable in there. The way
    # out is passing the password by environment, not by file.
    'geoserver-init/geoserver-init.sh',
}
errors = 0

def fail(msg):
    global errors
    errors += 1
    print(f"[FAIL] {msg}")

def tasks(node):
    if isinstance(node, list):
        for x in node:
            yield from tasks(x)
    elif isinstance(node, dict):
        yield node
        for v in node.values():
            yield from tasks(v)

checked = 0
custom_fixed = False
for path in sorted(glob.glob(os.path.join(role, 'tasks', '*.yml'))):
    rel = os.path.relpath(path, os.path.dirname(os.path.dirname(role)))
    for t in tasks(yaml.safe_load(open(path)) or []):
        for mod in ('ansible.builtin.template', 'template', 'ansible.builtin.copy', 'copy'):
            args = t.get(mod)
            if not isinstance(args, dict):
                continue
            text = str(args.get('content') or '')
            src = args.get('src')
            if src and mod.endswith('template'):
                p = os.path.join(role, 'templates', str(src))
                if os.path.exists(p):
                    text += open(p, errors='ignore').read()
            hits = sorted({m.group(0) for m in SECRET.finditer(text)})
            if not hits:
                continue
            checked += 1
            mode = str(args.get('mode', '')).strip("'\"")
            if any(str(args.get('dest', '')).endswith(a) for a in ALLOWED):
                print(f"[SKIP-OK] {rel}: '{t.get('name')}' {mode}, known exception (see ALLOWED)")
            elif mode in PRIVATE:
                print(f"[PASS] {rel}: '{t.get('name')}' writes {mode}")
            else:
                fail(f"{rel}: '{t.get('name')}' writes {args.get('dest')} with mode "
                     f"{mode or '(unset)'} and it holds {hits[0]}")
        f = t.get('ansible.builtin.file') or t.get('file')
        if isinstance(f, dict) and str(f.get('path', '')).endswith('/.env-custom') \
                and str(f.get('mode', '')).strip("'\"") in PRIVATE:
            custom_fixed = True

if checked < 5:
    fail(f"only {checked} secret-bearing files found: the scan is broken, not the role")
if custom_fixed:
    print("[PASS] an existing .env-custom is brought to a private mode")
else:
    fail(".env-custom is created with force: no and nothing fixes the mode of an existing one")

main = open(os.path.join(role, 'tasks', 'main.yml')).read()
m = re.search(r'FULL=/tmp/la-docker-deploy-failure\.log(.*?)\n\s*\{', main, re.S)
if m and 'umask 077' in main[max(0, m.start() - 400):m.end()]:
    print("[PASS] the deploy-failure dump is written with umask 077")
else:
    fail("the deploy-failure dump (container logs in /tmp) is not written with umask 077")

print(f"{checked} secret-bearing files checked")
sys.exit(1 if errors else 0)
PYTHON
