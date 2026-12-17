#!/bin/bash
#
# test-inventory-overlays.sh — inventories/testing/ci-defaults.ini, the per-service values every
# CI build loads, and inventories/testing/overlays/*.ini, the per-service CI overrides chosen by
# the build parameter INVENTORY_OVERLAY (scripts/ci/run-playbook.sh adds the CI defaults and then
# the overlay as the last -i).
#
# Both exist to change ONE thing for SOME services, so what they must never do is leak. For the
# CI defaults against the committed test inventory, and for every overlay against that inventory
# plus the CI defaults (what the CI loads under it):
#   1. it holds only [group:vars] sections, for groups the portal inventory defines (a typo'd
#      group would be created empty and the override would silently reach nobody);
#   2. every host of those groups gets the overlay's values;
#   3. every other host's variables are IDENTICAL with and without the overlay.
# And for the CI defaults and the auth overlays, the values the e2e expectations depend on.
#
# Needs ansible-inventory; skips (0) without it. Offline, a few seconds.
# Usage: bash scripts/test-inventory-overlays.sh

set -uo pipefail
cd "$(dirname "$0")/.."
command -v ansible-inventory >/dev/null || { echo "WARNING: no ansible-inventory; skipping." >&2; exit 0; }

INV=inventories/testing/lademo-inventories/lademo-inventory.ini
DEF=inventories/testing/ci-defaults.ini
python3 - "$INV" "$DEF" inventories/testing/overlays/*.ini <<'PY'
import configparser, json, os, subprocess, sys

inv, defaults, overlays = sys.argv[1], sys.argv[2], sys.argv[3:]
fails = []

def hostvars(*files):
    args = ["ansible-inventory", "--list"]
    for f in files:
        args += ["-i", f]
    # A fact cache (jsonfile in a user's ansible.cfg) puts cached facts in the hostvars, and
    # another run writing it between two calls looks like a leak: memory cache, no facts.
    env = dict(os.environ, ANSIBLE_CACHE_PLUGIN="memory")
    d = json.loads(subprocess.run(args, capture_output=True, text=True, check=True, env=env).stdout)
    return d, d["_meta"]["hostvars"]

def members(listing, group):
    out, todo = set(), [group]
    while todo:
        g = listing.get(todo.pop(), {})
        out |= set(g.get("hosts", []))
        todo += g.get("children", [])
    return out

base_list, _ = hostvars(inv)
if not overlays:
    fails.append("no overlays in inventories/testing/overlays")
for ov in [defaults] + overlays:
    below = [inv] if ov == defaults else [inv, defaults]
    _, base = hostvars(*below)
    cp = configparser.ConfigParser(delimiters=("=",), allow_no_value=True)
    cp.optionxform = str
    cp.read(ov)
    wanted = {}
    for sec in cp.sections():
        if not sec.endswith(":vars"):
            fails.append(f"{ov}: [{sec}] is not a [group:vars] section")
            continue
        g = sec[:-len(":vars")]
        if g == "all":
            fails.append(f"{ov}: [all:vars] reaches every host, not some services")
            continue
        if g not in base_list or not members(base_list, g):
            fails.append(f"{ov}: group '{g}' has no hosts in {inv}")
            continue
        wanted[g] = dict(cp[sec])
    _, over = hostvars(*below, ov)
    touched = set()
    for g, kv in wanted.items():
        for h in members(base_list, g):
            touched.add(h)
            for k, v in kv.items():
                if str(over[h].get(k)) != v:
                    fails.append(f"{ov}: {h}.{k} = {over[h].get(k)!r}, expected {v!r}")
    for h, hv in base.items():
        if h not in touched and over.get(h) != hv:
            diff = sorted(k for k in set(hv) | set(over.get(h, {})) if hv.get(k) != over.get(h, {}).get(k))
            fails.append(f"{ov}: leaks into {h}: {diff[:5]}")
    print(f"[PASS] {ov}: {sorted(wanted)} -> {len(touched)} host(s), others untouched" if not any(f.startswith(ov) for f in fails) else f"[FAIL] {ov}")

# What the e2e expectations rest on (user-assertions.cy.ts): biocache-service's apiKey check
# and the hub's webservice.jwt, by default and under each auth overlay (overlays/README.md).
O = "inventories/testing/overlays/"
for files, (apikey, jwt) in {
    (defaults,): ("false", "true"),
    (defaults, O + "auth-apikey-off.ini"): ("false", "false"),
    (defaults, O + "auth-apikey-on.ini"): ("true", "false"),
    (defaults, O + "auth-apikey-on-hub-jwt.ini"): ("true", "true"),
}.items():
    _, over = hostvars(inv, *files)
    for h, k, v in (("localhost.biocache_service", "apikey_check_enabled", apikey),
                    ("localhost.ala_hub", "webservice_jwt", jwt)):
        if str(over[h].get(k)).lower() != v:
            fails.append(f"{files[-1]}: {h}.{k} = {over[h].get(k)!r}, the e2e expects {v}")

for f in fails:
    print("[FAIL]", f)
sys.exit(1 if fails else 0)
PY
