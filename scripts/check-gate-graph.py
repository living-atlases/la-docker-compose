#!/usr/bin/env python3
"""Cross-host readiness gates: the graph they form, checked on every topology fixture.

Compose's `depends_on` stops at the host. A service that needs something on ANOTHER host
waits for a one-shot `wait-for-*` gate on its own host, which polls the URL the service will
read (roles/la-compose/templates/docker-compose/infrastructure/wait-for-*.yml.j2). Nothing
else orders the hosts: they come up in parallel. This checks the two ways that goes wrong
without anyone noticing, because a gate never hangs (it gives up after its limit and exits 0,
and the health gate's converge restarts take over):

  1. a cycle: A waits for B, which waits (maybe through a gate, maybe on another host) for A.
     Every cold start would then spend each gate's whole limit, and nothing would say why.
     Checked on the templates alone, so it holds for every placement.
  2. a gate whose target is nowhere in the topology: its dependants wait the whole limit on
     every cold start. Checked per topology fixture (inventories/testing/topologies/*), data
     hubs included, and the cross-host waits of each are printed.

The edges come from the templates themselves (every `depends_on` key, Jinja conditions
ignored, so the graph is a superset: a cycle reported may need a condition to be real, never
the other way round). Which service a gate waits for is the one table kept by hand, GATES
below; a new wait-for-*.yml.j2 without an entry there fails the check.

Usage: check-gate-graph.py [--templates DIR] [--services-desc FILE] [--topology DIR]...
       (no --topology: every inventories/testing/topologies/*/)
Exit 0 all good, 1 a problem found, 2 usage.
"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys

import yaml

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# gate -> (compose service it waits for, services_enabled keys that place that service).
# The keys are docker_services_desc's (roles/la-compose/vars/docker-services-desc.yaml).
GATES = {
    "wait-for-cas": ("cas", ["cas"]),
    "wait-for-biocache-service": ("biocache-service", ["biocache_service"]),
    "wait-for-solr-collection": ("solr", ["solrcloud", "solr"]),
    "wait-for-branding": ("branding", ["branding"]),
}

# Compose service of a portal front-end -> its services_enabled key, for the ones a data hub
# also runs (setup-hub-facts.yml: <kind>-<pkg> groups in the hub's inventory).
HUB_KINDS = {"biocache-hub": "ala_hub", "bie-hub": "ala_bie", "regions": "regions", "branding": "branding"}

NAME = r"[A-Za-z0-9_.{}\s|\-]+"


def norm(name):
    """A template's service or dependency name without its Jinja: the hub suffix goes, the
    branding gate variable becomes the gate it names."""
    name = re.sub(r"\{\{\s*_?brand_gate\s*\}\}", "wait-for-branding", name)
    return re.sub(r"\{\{[^}]*\}\}", "", name).strip()


def parse_edges(tdir):
    """{compose service: {its depends_on keys}} for every template, plus {file: [services]}."""
    edges, files = {}, {}
    paths = sorted(glob.glob(os.path.join(tdir, "services", "*.yml.j2"))
                   + glob.glob(os.path.join(tdir, "infrastructure", "*.yml.j2")))
    for f in paths:
        svc, dind = None, None
        rel = os.path.relpath(f, tdir)[: -len(".j2")]
        for line in open(f).read().split("\n"):
            m = re.match(r"^  (%s):\s*$" % NAME, line)
            if m and not line.startswith("   "):
                svc, dind = norm(m.group(1)), None
                if svc:
                    edges.setdefault(svc, set())
                    files.setdefault(rel, []).append(svc)
                continue
            if svc is None:
                continue
            if re.match(r"^\s+depends_on:\s*$", line):
                dind = len(line) - len(line.lstrip())
                continue
            if dind is None:
                continue
            s = line.strip()
            if not s or s.startswith("#") or s.startswith("{%") or s.startswith("{#"):
                continue
            ind = len(line) - len(line.lstrip())
            if ind <= dind:
                dind = None
                continue
            m = re.match(r"^(%s):\s*$" % NAME, s)
            if m and ind == dind + 2:
                edges[svc].add(norm(m.group(1)))
            m = re.match(r"^-\s*([A-Za-z0-9_\-]+)\s*$", s)
            if m:
                edges[svc].add(m.group(1))
    return edges, files


def find_cycle(edges):
    """One dependency cycle as a list of names, or None. Gates point at their target."""
    graph = {k: set(v) for k, v in edges.items()}
    for gate, (target, _) in GATES.items():
        graph.setdefault(gate, set()).add(target)
    state, stack = {}, []

    def visit(n):
        state[n] = 1
        stack.append(n)
        for d in sorted(graph.get(n, ())):
            if state.get(d) == 1:
                return stack[stack.index(d):] + [d]
            if d not in state:
                c = visit(d)
                if c:
                    return c
        stack.pop()
        state[n] = 2
        return None

    for n in sorted(graph):
        if n not in state:
            c = visit(n)
            if c:
                return c
    return None


def service_keys(tdir, files):
    """{compose service: services_enabled key} from base.yml.j2's `{% if 'KEY' in services_enabled %}`
    blocks around each include."""
    out, key = {}, None
    for line in open(os.path.join(tdir, "base.yml.j2")):
        m = re.match(r"^\{%\s*if\s+'([A-Za-z_]+)'\s+in\s+services_enabled\s*%\}\s*$", line)
        if m:
            key = m.group(1)
            continue
        if line.startswith("{%"):
            key = None
            continue
        m = re.match(r"^\s+-\s+\./(\S+\.yml)\s*$", line)
        if m and key:
            for svc in files.get(norm(m.group(1)), []):
                out.setdefault(svc, key)
    return out


def inventory(topo):
    invs = sorted(f for f in glob.glob(os.path.join(topo, "*-inventories", "*-inventory.ini"))
                  if "-dev-docker-" not in os.path.basename(f))
    if not invs:
        return None, []
    cmd = ["ansible-inventory", "--list"]
    for f in invs:
        cmd += ["-i", f]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("ansible-inventory failed on %s: %s" % (topo, r.stderr.strip()[-400:]))
    return json.loads(r.stdout), invs


def members(inv, group):
    seen, todo, hosts = set(), [group], set()
    while todo:
        g = todo.pop()
        if g in seen:
            continue
        seen.add(g)
        hosts |= set(inv.get(g, {}).get("hosts", []))
        todo += inv.get(g, {}).get("children", [])
    return hosts


def placement(inv, desc):
    """{machine: {services_enabled keys}} as setup-facts.yml computes them (portal aliases only),
    {machine: [(hub pkg, compose service)]} for the data hubs, the docker_compose machines,
    and the hubs that have a branding of their own."""
    hv = inv.get("_meta", {}).get("hostvars", {})
    machine = lambda h: hv.get(h, {}).get("ansible_host", h)  # noqa: E731
    groups_of = {}
    for g in inv:
        if g == "_meta":
            continue
        for h in members(inv, g):
            groups_of.setdefault(h, set()).add(g)
    hub_pkgs = sorted(g[len("hub-"):] for g in inv if g.startswith("hub-") and inv[g].get("children"))
    hub_hosts = set()
    for p in hub_pkgs:
        hub_hosts |= members(inv, "hub-" + p)
    phys = {}
    for h, gs in groups_of.items():
        if h in hub_hosts:
            continue
        phys.setdefault(machine(h), set()).update(gs)
    enabled = {}
    for m, gs in phys.items():
        for key, d in desc.items():
            grp = desc[d["parentService"]]["group"] if d.get("isSubService") else d["group"]
            if grp in gs:
                enabled.setdefault(m, set()).add(key)
    hubs, hub_branding = {}, set()
    for p in hub_pkgs:
        for kind in HUB_KINDS:
            for h in members(inv, "%s-%s" % (kind, p)):
                hubs.setdefault(machine(h), []).append((p, kind))
                if kind == "branding":
                    hub_branding.add(p)
    compose = {machine(h) for h in members(inv, "docker_compose")}
    return enabled, hubs, compose, hub_branding


def check_topology(name, topo, edges, keys, desc):
    inv, invs = inventory(topo)
    if inv is None:
        return ["%s: no inventory found" % name]
    enabled, hubs, compose, hub_branding = placement(inv, desc)
    where = {}  # services_enabled key -> machines (any host: a VM counts, the gate polls a URL)
    for m, ks in enabled.items():
        for k in ks:
            where.setdefault(k, set()).add(m)
    problems, rows = [], []

    def target_hosts(gate, pkg=None):
        if gate == "wait-for-branding" and pkg in hub_branding:
            return {m for m, lst in hubs.items() if (pkg, "branding") in lst}, "branding-" + pkg
        target, tkeys = GATES[gate]
        out = set()
        for k in tkeys:
            out |= where.get(k, set())
        return out, target

    def wait(m, svc, pkg=None):
        for dep in sorted(edges.get(svc, ())):
            if dep not in GATES:
                continue
            hosts, target = target_hosts(dep, pkg)
            who = svc + ("[%s]" % pkg if pkg else "")
            if not hosts:
                problems.append("%s: %s on %s waits on %s, but no host runs %s: every cold start "
                                "spends the gate's whole limit" % (name, who, m, dep, target))
                continue
            here = m in hosts
            rows.append("    %-34s %-11s -> %-26s %s%s" % (
                who, m, dep, target + "@" + ",".join(sorted(hosts)), "" if here else "   (cross-host)"))

    for m in sorted(compose):
        for svc, key in sorted(keys.items()):
            if key in enabled.get(m, set()):
                wait(m, svc)
        for pkg, kind in sorted(hubs.get(m, [])):
            wait(m, kind, pkg)
    print("%s (%s):" % (name, ", ".join(os.path.basename(f) for f in invs)))
    print("\n".join(rows) if rows else "    (no gate waits)")
    return problems


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--templates", default=os.path.join(REPO, "roles/la-compose/templates/docker-compose"))
    ap.add_argument("--services-desc", default=os.path.join(REPO, "roles/la-compose/vars/docker-services-desc.yaml"))
    ap.add_argument("--topology", action="append")
    a = ap.parse_args()
    edges, files = parse_edges(a.templates)
    problems = []
    gate_files = {os.path.basename(f)[: -len(".yml.j2")]
                  for f in glob.glob(os.path.join(a.templates, "infrastructure", "wait-for-*.yml.j2"))}
    for g in sorted(gate_files - set(GATES)):
        problems.append("gate %s has no entry in check-gate-graph.py's GATES: say which service it waits for" % g)
    used = {d for ds in edges.values() for d in ds if d.startswith("wait-for-")}
    for g in sorted(used - gate_files):
        problems.append("a service depends on %s, and no infrastructure/%s.yml.j2 defines it" % (g, g))
    cycle = find_cycle(edges)
    if cycle:
        problems.append("dependency cycle: " + " -> ".join(cycle))
    else:
        print("no dependency cycle among %d services and %d gates" % (len(edges), len(gate_files)))
    desc = yaml.safe_load(open(a.services_desc))["docker_services_desc"]
    keys = service_keys(a.templates, files)
    topos = a.topology or sorted(d.rstrip("/") for d in glob.glob(os.path.join(REPO, "inventories/testing/topologies/*/")))
    for t in topos:
        problems += check_topology(os.path.basename(t.rstrip("/")), t, edges, keys, desc)
    for p in problems:
        print("[FAIL] " + p, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
