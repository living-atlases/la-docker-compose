#!/usr/bin/env bash
#
# test-cas-oidc-repair.sh
#
# oidc-services.js re-registers only the OIDC clients this repo manages. Every other
# client in the CAS registry (a data hub's own client, one added by hand, one left by
# an older template) keeps "Openid"/"Email"/"Profile" scopes or an empty
# allowedAttributes, and its tokens carry no email, userid or role: the hub's offline
# download answers 412, as it did in a production portal. oidc-repair.js fixes those two
# fields in place on all of them.
#
# What this pins down, against a throwaway mongo loaded with fixtures:
#   - standard scopes become lowercase (any capitalisation; the capitalised copy is
#     dropped when the lowercase one is there), other scopes stay as they are, even
#     repeated;
#   - an empty allowedAttributes under ReturnAllowedAttributeReleasePolicy gets
#     cas_oidc_released_attributes; a list of its own, a missing one, another policy
#     class or a non-OIDC service are left alone;
#   - nothing else in any document changes (clientId, clientSecret, the Long _id);
#   - each changed client is printed, without its clientId or secret;
#   - a second run changes nothing;
# and, statically, that init-cas-admin.yml runs it with --file, before the read-back,
# requires its sentinel and is gated by cas_oidc_repair_existing_services (default true).
#
# It also runs the read-back of init-cas-admin.yml against the same registry: it must
# count only the clients this deployment registers (the same filter as
# oidc-services.js.j2), so the clients it does not manage cannot turn the deploy red.
#
# Usage: test-cas-oidc-repair.sh [TEMPLATE] [TASKS_FILE]
#   (pass a broken copy of either to see it go red)
#
# run-tests: docker network
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATE="${1:-$REPO_ROOT/roles/la-compose/templates/cas-setup/oidc-repair.js.j2}"
TASKS="${2:-$REPO_ROOT/roles/la-compose/tasks/init-cas-admin.yml}"
DEFAULTS="$REPO_ROOT/roles/la-compose/defaults/main.yml"
IMAGE="${MONGO_TEST_IMAGE:-mongo:7}"

PYTHON=""
for candidate in "${VENV_MOLECULE:-/nonexistent}/bin/python" "$REPO_ROOT/.venv-molecule/bin/python" python3; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import jinja2, yaml' 2>/dev/null; then
        PYTHON="$candidate"; break
    fi
done
[ -n "$PYTHON" ] || { echo "no python with jinja2 and yaml"; exit 1; }

WORK="$(mktemp -d)"
CONTAINER="la-test-oidc-repair-$$"
cleanup() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

failures=0
pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*"; failures=$((failures + 1)); }

# --- static: the wiring in init-cas-admin.yml -------------------------------------
"$PYTHON" - "$TASKS" "$DEFAULTS" <<'PYTHON' || failures=$((failures + 1))
import sys
import yaml

tasks_file, defaults_file = sys.argv[1], sys.argv[2]
failures = 0

def check(ok, what):
    global failures
    failures += not ok
    print(("[PASS] " if ok else "[FAIL] ") + what)

defaults = yaml.safe_load(open(defaults_file))
check(defaults.get("cas_oidc_repair_existing_services") is True, "defaults: cas_oidc_repair_existing_services is true")

def walk(items):
    for t in items or []:
        yield t
        yield from walk(t.get("block"))

tasks = list(walk(yaml.safe_load(open(tasks_file))))
names = [t.get("name", "") for t in tasks]
render = [t for t in tasks if "oidc-repair.js" in str(t.get("ansible.builtin.template", {}).get("dest", ""))]
run = [t for t in tasks if "oidc-repair.js" in str(t.get("ansible.builtin.shell", ""))]
check(len(render) == 1, "tasks: oidc-repair.js.j2 is rendered")
check(len(run) == 1, "tasks: oidc-repair.js is run")
if run:
    cmd = run[0]["ansible.builtin.shell"]
    check("--file /dev/stdin" in cmd, "tasks: run with --file /dev/stdin (no REPL)")
    check(run[0].get("no_log") is True, "tasks: run is no_log (password on the command line)")
    reg = run[0].get("register", "")
    gated = [t for t in render + run if "cas_oidc_repair_existing_services" in str(t.get("when", ""))]
    check(len(gated) == 2, "tasks: render and run gated by cas_oidc_repair_existing_services")
    asserts = [t for t in tasks if reg and reg in str(t.get("ansible.builtin.assert", {}).get("that", ""))]
    check(any("OIDC_REPAIR_DONE" in str(t["ansible.builtin.assert"]["that"]) and ".rc" in str(t["ansible.builtin.assert"]["that"]) for t in asserts),
          "tasks: an assert requires rc 0 and the OIDC_REPAIR_DONE sentinel")
    shown = [t for t in tasks if reg and reg in str(t.get("ansible.builtin.debug", {}).get("msg", ""))]
    check(len(shown) == 1, "tasks: a debug task shows the repaired clients")
    readback = [i for i, n in enumerate(names) if "Read back registered OIDC" in n]
    apply = [i for i, n in enumerate(names) if n.startswith("CAS Admin: Apply OIDC services")]
    i_run = tasks.index(run[0])
    check(bool(readback) and bool(apply) and apply[0] < i_run < readback[0],
          "tasks: repair runs after the managed apply and before the read-back")
sys.exit(1 if failures else 0)
PYTHON

# --- render the template ----------------------------------------------------------
"$PYTHON" - "$TEMPLATE" "$DEFAULTS" "$WORK/oidc-repair.js" <<'PYTHON'
import json
import sys

import jinja2
import yaml

template, defaults_file, out = sys.argv[1:4]
defaults = yaml.safe_load(open(defaults_file))
env = jinja2.Environment(trim_blocks=True, lstrip_blocks=True, undefined=jinja2.StrictUndefined)
env.filters["to_json"] = json.dumps
open(out, "w").write(env.from_string(open(template).read()).render(
    cas_oidc_released_attributes=defaults["cas_oidc_released_attributes"]))
PYTHON

# --- run it against fixtures in a throwaway mongo ---------------------------------
if ! docker info >/dev/null 2>&1; then
    echo "[SKIP] no docker daemon: the repair script was not run against mongo"
    exit $(( failures > 0 ))
fi
docker run --rm -d --name "$CONTAINER" "$IMAGE" >/dev/null
for _ in $(seq 1 60); do
    docker exec "$CONTAINER" mongosh --quiet --eval 'db.adminCommand("ping").ok' >/dev/null 2>&1 && break
    sleep 1
done
msh() { docker exec -i "$CONTAINER" mongosh --quiet cas-service-registry "$@"; }

cat > "$WORK/fixtures.js" <<'JS'
var OIDC = "org.apereo.cas.services.OidcRegisteredService";
var RA = "org.apereo.cas.services.ReturnAllowedAttributeReleasePolicy";
function arp(cls, allowed) {
  var p = { _class: cls, consentPolicy: { status: "UNDEFINED", order: 0 }, order: 0 };
  if (allowed !== undefined) p.allowedAttributes = allowed;
  return p;
}
db.services.drop();
db.services.insertMany([
  // a data hub's own client, as old add-key.js left it
  { _id: NumberLong("1688569620630"), _class: OIDC, name: "hub-capitalised", clientId: "cid-hub", clientSecret: "SECRET-hub",
    serviceId: "https://hub.example.org/.*", evaluationOrder: 0,
    scopes: ["users/read", "Openid", "Email", "Profile", "ala", "roles"], attributeReleasePolicy: arp(RA, []) },
  { _id: NumberLong("10000101"), _class: OIDC, name: "already-good", clientId: "cid-good", clientSecret: "SECRET-good",
    scopes: ["users/read", "openid", "email", "profile", "ala", "roles"], attributeReleasePolicy: arp(RA, ["email", "role"]) },
  { _id: NumberLong("10000102"), _class: OIDC, name: "own-list-capitalised", clientId: "cid-own", clientSecret: "SECRET-own",
    scopes: ["Openid", "Email", "ala"], attributeReleasePolicy: arp(RA, ["email"]) },
  { _id: NumberLong("10000103"), _class: OIDC, name: "duplicates-no-list", clientId: "cid-dup", clientSecret: "SECRET-dup",
    scopes: ["openid", "Openid", "EMAIL", "Ala", "Roles"], attributeReleasePolicy: arp(RA) },
  { _id: NumberLong("10000104"), _class: OIDC, name: "deny-all", clientId: "cid-deny", clientSecret: "SECRET-deny",
    scopes: ["openid", "email", "profile"], attributeReleasePolicy: arp("org.apereo.cas.services.DenyAllAttributeReleasePolicy") },
  { _id: NumberLong("10000106"), _class: OIDC, name: "repeated-nonstandard", clientId: "cid-rep", clientSecret: "SECRET-rep",
    scopes: ["openid", "email", "profile", "ala", "ala"], attributeReleasePolicy: arp(RA, ["email"]) },
  { _id: NumberLong("10000105"), _class: OIDC, name: "biocollect-extra", clientId: "cid-bc", clientSecret: "SECRET-bc",
    scopes: ["users/read", "openid", "email", "profile", "ala", "roles", "ecodata/read", "ecodata/write"], attributeReleasePolicy: arp(RA, []) },
  { _id: NumberLong("10000003"), _class: "org.apereo.cas.services.RegexRegisteredService", name: "cas-not-oidc",
    serviceId: "^https://.*", attributeReleasePolicy: arp(RA, []) }
]);
print("FIXTURES=" + db.services.countDocuments({}));
JS
msh --file /dev/stdin < "$WORK/fixtures.js" | grep -q '^FIXTURES=8$' || { fail "fixtures loaded"; exit 1; }

dump() { msh --eval 'print(EJSON.stringify(db.services.find().sort({_id: 1}).toArray(), {relaxed: false}))'; }
dump > "$WORK/before.json"
rc1=0; msh --file /dev/stdin < "$WORK/oidc-repair.js" > "$WORK/run1.out" 2>&1 || rc1=$?
dump > "$WORK/after1.json"
rc2=0; msh --file /dev/stdin < "$WORK/oidc-repair.js" > "$WORK/run2.out" 2>&1 || rc2=$?
dump > "$WORK/after2.json"

# --- the read-back counts only the managed clients --------------------------------
"$PYTHON" - "$TASKS" "$REPO_ROOT/roles/la-compose/templates/cas-setup/oidc-services.js.j2" "$DEFAULTS" "$WORK" <<'PYTHON'
import json
import re
import sys

import jinja2
import yaml

tasks_file, services_template, defaults_file, work = sys.argv[1:5]
env = jinja2.Environment(trim_blocks=True, lstrip_blocks=True, undefined=jinja2.StrictUndefined)
env.filters["to_json"] = json.dumps
env.tests["match"] = lambda value, pattern: re.match(pattern, value) is not None

# Two clients of the fixture registry are deployed here. Two more are in the list but
# not deployed (no url, no client_id), so the template skips them, while their old
# clients are still in the registry: a read-back that filters differently counts them.
services = [
    {"name": "already-good", "client_id": "a" * 36, "client_secret": "1" * 36, "url": "https://a.example.org"},
    {"name": "biocollect-extra", "client_id": "b" * 36, "client_secret": "2" * 36, "url": "https://b.example.org"},
    {"name": "deny-all", "client_id": "c" * 36, "client_secret": "3" * 36, "url": ""},
    {"name": "hub-capitalised", "client_id": "", "client_secret": "", "url": "https://hub.example.org"},
]

def walk(items):
    for t in items or []:
        yield t
        yield from walk(t.get("block"))

task = next(t for t in walk(yaml.safe_load(open(tasks_file))) if "Read back registered OIDC" in t.get("name", ""))
context = {"cas_oidc_services": services}
for name, expr in (task.get("vars") or {}).items():
    inner = re.fullmatch(r"\{\{(.*)\}\}", expr.strip(), re.S)
    context[name] = env.compile_expression(inner.group(1))(**context) if inner else expr
script = re.search(r"--eval '([^']*)'", task["ansible.builtin.shell"]).group(1)
open(f"{work}/readback.js", "w").write(env.from_string(script).render(**context))

defaults = yaml.safe_load(open(defaults_file))
rendered = env.from_string(open(services_template).read()).render(
    cas_oidc_services=services, cas_oidc_released_attributes=defaults["cas_oidc_released_attributes"])
open(f"{work}/expected", "w").write(re.search(r"OIDC_EXPECTED=(\d+)", rendered).group(1))
PYTHON
msh --eval "$(cat "$WORK/readback.js")" > "$WORK/readback.out" 2>&1 || true
expected="$(cat "$WORK/expected")"
grep -q "^OIDC_DB_COUNT=${expected}\$" "$WORK/readback.out" \
    && pass "read-back counts the ${expected} managed clients, as oidc-services.js renders them" \
    || { fail "read-back counts the ${expected} managed clients (got: $(grep OIDC_DB_COUNT "$WORK/readback.out"))"; cat "$WORK/readback.out"; }
[ "$expected" = 2 ] && pass "oidc-services.js renders the 2 deployed clients of the fixture" || fail "oidc-services.js renders 2 clients (got $expected)"
grep -q '^OIDC_DB_TOTAL=7$' "$WORK/readback.out" && pass "read-back still reports all 7 OIDC clients" || fail "read-back reports all 7 OIDC clients"
grep -q 'db-has: hub-capitalised (not managed here)' "$WORK/readback.out" \
    && pass "read-back lists an unmanaged client as such" || fail "read-back lists an unmanaged client as such"

"$PYTHON" - "$WORK" "$DEFAULTS" "$rc1" "$rc2" <<'PYTHON' || failures=$((failures + 1))
import copy
import json
import re
import sys

import yaml

work, defaults_file, rc1, rc2 = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
attrs = yaml.safe_load(open(defaults_file))["cas_oidc_released_attributes"]
load = lambda f: {d["name"]: d for d in json.load(open(f"{work}/{f}"))}
before, after1, after2 = load("before.json"), load("after1.json"), load("after2.json")
run1, run2 = open(f"{work}/run1.out").read(), open(f"{work}/run2.out").read()
failures = 0

def check(ok, what):
    global failures
    failures += not ok
    print(("[PASS] " if ok else "[FAIL] ") + what)

STD = ["users/read", "openid", "email", "profile", "ala", "roles"]
# name -> (scopes after, allowedAttributes after); None = unchanged
expected = {
    "hub-capitalised": (STD, attrs),
    "already-good": (None, None),
    "own-list-capitalised": (["openid", "email", "ala"], None),
    "duplicates-no-list": (["openid", "email", "Ala", "Roles"], None),
    "repeated-nonstandard": (None, None),
    "deny-all": (None, None),
    "biocollect-extra": (None, attrs),
    "cas-not-oidc": (None, None),
}

check(rc1 == 0, f"first run exits 0 (rc={rc1})")
check(re.search(r"^OIDC_REPAIR_DONE oidc_services=7 changed=4$", run1, re.M) is not None, "first run: oidc_services=7 changed=4")
check(set(after1) == set(before), "no document added or removed")
for name, (scopes, allowed) in expected.items():
    want = copy.deepcopy(before[name])
    if scopes is not None:
        want["scopes"] = scopes
    if allowed is not None:
        want["attributeReleasePolicy"]["allowedAttributes"] = allowed
    check(after1.get(name) == want, f"{name}: only the expected fields changed")
    changed = scopes is not None or allowed is not None
    printed = re.search(rf'^OIDC_REPAIR_CHANGED _id=\d+ name="{re.escape(name)}" serviceId=', run1, re.M) is not None
    check(printed == changed, f"{name}: {'printed as changed' if changed else 'not printed'}")
check(before["hub-capitalised"]["_id"] == after1["hub-capitalised"]["_id"] == {"$numberLong": "1688569620630"},
      "the Long _id is kept as a Long")
check("SECRET-" not in run1 and "cid-" not in run1, "output carries no clientId or clientSecret")

check(rc2 == 0, f"second run exits 0 (rc={rc2})")
check(re.search(r"^OIDC_REPAIR_DONE oidc_services=7 changed=0$", run2, re.M) is not None, "second run: changed=0")
check("OIDC_REPAIR_CHANGED" not in run2, "second run prints no changed client")
check(after2 == after1, "second run leaves every document identical")
if failures:
    print("--- run 1 output ---\n" + run1 + "--- run 2 output ---\n" + run2)
sys.exit(1 if failures else 0)
PYTHON

exit $(( failures > 0 ))
