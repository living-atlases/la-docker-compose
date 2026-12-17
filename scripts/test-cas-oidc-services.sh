#!/usr/bin/env bash
#
# test-cas-oidc-services.sh
#
# The OIDC services we register in CAS decide what the JWT access tokens of each app
# carry. Two defects there leave a token with no email, userid or role, while login
# still works (the app's /oidc/profile has them all):
#
#   - standard scopes written "Openid", "Email", "Profile": OIDC scope names are case
#     sensitive, so CAS drops openid/email/profile from the token;
#   - allowedAttributes [] in the ReturnAllowedAttributeReleasePolicy: it releases
#     nothing.
#
# Any web service that reads the user from the token then fails: biocache-service
# answers 412 "Unable to perform an offline download without an email address" to a
# hub download when the hub sends the user's token (webservice.jwt=true), and alerts
# finds "userId null". Both defects came from ala-install's oidc-keys-add template,
# which this template mirrors; a production registry built with it had both.
#
# What this pins down: every service the template renders has lowercase standard
# scopes and releases email, userid and role; and the records hub's client asks for
# users/write, which the hub's token needs to save a user's preferences in userdetails
# (/property/saveProperty) when webservice_jwt=true; without it that answers 403.
#
# Cheap: renders the template with Jinja, no Ansible run.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATE="${1:-$REPO_ROOT/roles/la-compose/templates/cas-setup/oidc-services.js.j2}"
DEFAULTS="$REPO_ROOT/roles/la-compose/defaults/main.yml"
TASKS="${2:-$REPO_ROOT/roles/la-compose/tasks/init-cas-admin.yml}"

PYTHON=""
for candidate in "${VENV_MOLECULE:-/nonexistent}/bin/python" "$REPO_ROOT/.venv-molecule/bin/python" python3; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import jinja2, yaml' 2>/dev/null; then
        PYTHON="$candidate"; break
    fi
done
[ -n "$PYTHON" ] || { echo "no python with jinja2 and yaml"; exit 1; }

"$PYTHON" - "$TEMPLATE" "$DEFAULTS" "$TASKS" <<'PYTHON'
import json
import re
import sys

import jinja2
import yaml

template, defaults_file, tasks_file = sys.argv[1], sys.argv[2], sys.argv[3]
defaults = yaml.safe_load(open(defaults_file))

def walk(items):
    for t in items or []:
        yield t
        yield from walk(t.get("block"))

# The real service list, from the set_fact in init-cas-admin.yml (its values are Jinja).
real = next(t["ansible.builtin.set_fact"]["cas_oidc_services"] for t in walk(yaml.safe_load(open(tasks_file)))
            if "cas_oidc_services" in (t.get("ansible.builtin.set_fact") or {}))
real_extra = {s["name"]: s.get("extra_scopes", []) for s in real}
env = jinja2.Environment(trim_blocks=True, lstrip_blocks=True)
env.filters["to_json"] = json.dumps

services = [
    {"name": "ala_hub", "client_id": "a" * 36, "client_secret": "1" * 36, "url": "https://records.example.org",
     "extra_scopes": real_extra.get("ala_hub", [])},
    {"name": "biocache_service", "client_id": "b" * 36, "client_secret": "2" * 36, "url": "https://records-ws.example.org/"},
    {"name": "biocollect", "client_id": "c" * 36, "client_secret": "3" * 36, "url": "https://biocollect.example.org",
     "extra_scopes": ["ecodata/read", "ecodata/write"]},
]
out = env.from_string(open(template).read()).render(
    cas_oidc_services=services,
    cas_oidc_released_attributes=defaults["cas_oidc_released_attributes"],
)

docs = []
for body in re.findall(r"db\.services\.insertOne\((\{.*?\n  \})\);", out, re.S):
    body = re.sub(r"^\s*//.*$", "", body, flags=re.M)             # JS line comments
    body = re.sub(r'NumberLong\("?\d+"?\)|\bnewId\b', "0", body)  # JS-only values
    body = re.sub(r"\b(clientId|clientSecret|serviceId|name|desc)\b(?=\s*[,}\n])", '"x"', body)
    docs.append(json.loads(body))

failures = 0

def check(ok, what):
    global failures
    failures += not ok
    print(("[PASS] " if ok else "[FAIL] ") + what)

check("users/write" in real_extra.get("ala_hub", []), f"init-cas-admin.yml: ala_hub asks for users/write ({real_extra.get('ala_hub')})")
check(len(docs) == len(services), f"{len(services)} services rendered (got {len(docs)})")
for svc, doc in zip(services, docs):
    scopes = doc["scopes"]
    attrs = doc["attributeReleasePolicy"]["allowedAttributes"]
    check({"openid", "email", "profile"} <= set(scopes), f"{svc['name']}: scopes openid/email/profile in lowercase ({scopes})")
    check(not ({"Openid", "Email", "Profile"} & set(scopes)), f"{svc['name']}: no capitalised standard scope")
    check({"email", "userid", "role"} <= set(attrs), f"{svc['name']}: releases email, userid and role ({len(attrs)} attributes)")
    for extra in svc.get("extra_scopes", []):
        check(extra in scopes, f"{svc['name']}: keeps its extra scope {extra}")
sys.exit(1 if failures else 0)
PYTHON
