#!/bin/bash
#
# test-inventory-overlays.sh — inventories/testing/overlays/*.ini, the per-service CI overrides
# chosen by the build parameter INVENTORY_OVERLAY (scripts/ci/run-playbook.sh adds the file as
# the last -i).
#
# An overlay exists to change ONE thing for SOME services and compare a build against the
# default one, so what it must never do is leak. For every overlay, against the committed test
# inventory:
#   1. it holds only [group:vars] sections, for groups the portal inventory defines (a typo'd
#      group would be created empty and the override would silently reach nobody);
#   2. every host of those groups gets the overlay's values;
#   3. every other host's variables are IDENTICAL with and without the overlay.
# And for the two auth overlays, the values the e2e expectations depend on.
#
# Needs ansible-inventory; skips (0) without it. Offline, a few seconds.
# Usage: bash scripts/test-inventory-overlays.sh

set -uo pipefail
cd "$(dirname "$0")/.."
command -v ansible-inventory >/dev/null || { echo "WARNING: no ansible-inventory; skipping." >&2; exit 0; }

INV=inventories/testing/lademo-inventories/lademo-inventory.ini
python3 - "$INV" inventories/testing/overlays/*.ini <<'PY'
import configparser, json, subprocess, sys

inv, overlays = sys.argv[1], sys.argv[2:]
fails = []

def hostvars(*files):
    args = ["ansible-inventory", "--list"]
    for f in files:
        args += ["-i", f]
    d = json.loads(subprocess.run(args, capture_output=True, text=True, check=True).stdout)
    return d, d["_meta"]["hostvars"]

def members(listing, group):
    out, todo = set(), [group]
    while todo:
        g = listing.get(todo.pop(), {})
        out |= set(g.get("hosts", []))
        todo += g.get("children", [])
    return out

base_list, base = hostvars(inv)
if not overlays:
    fails.append("no overlays in inventories/testing/overlays")
for ov in overlays:
    cp = configparser.ConfigParser(delimiters=("=",), allow_no_value=True)
    cp.optionxform = str
    cp.read(ov)
    wanted = {}
    for sec in cp.sections():
        if not sec.endswith(":vars"):
            fails.append(f"{ov}: [{sec}] is not a [group:vars] section")
            continue
        g = sec[:-len(":vars")]
        if g not in base_list or not members(base_list, g):
            fails.append(f"{ov}: group '{g}' has no hosts in {inv}")
            continue
        wanted[g] = dict(cp[sec])
    _, over = hostvars(inv, ov)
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

# What the e2e expectations rest on (user-assertions.cy.ts).
for ov, exp in {
    "inventories/testing/overlays/auth-apikey-off.ini": {"localhost.biocache_service": ("apikey_check_enabled", "false"),
                                                         "localhost.ala_hub": ("webservice_jwt", "false")},
    "inventories/testing/overlays/auth-hub-jwt.ini": {"localhost.biocache_service": ("apikey_check_enabled", "false"),
                                                      "localhost.ala_hub": ("webservice_jwt", "true")},
}.items():
    _, over = hostvars(inv, ov)
    for h, (k, v) in exp.items():
        if str(over[h].get(k)).lower() != v:
            fails.append(f"{ov}: {h}.{k} = {over[h].get(k)!r}, the e2e expects {v}")

for f in fails:
    print("[FAIL]", f)
sys.exit(1 if fails else 0)
PY
