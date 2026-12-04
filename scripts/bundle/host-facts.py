#!/usr/bin/env python3
"""The facts a render reads from the real hosts, from an `ansible -m setup --tree DIR` run.

Prints {inventory_hostname: {"default_ipv4": {"address": IP}, "memtotal_mb": N,
"processor_vcpus": N, "processor_count": N}}, the shape render.sh --host-facts takes. One
place for that subset: render.sh reads the hosts with it when it is not given the facts, and
fast-deploy.sh reads them once with it, keys its cache on them and hands them to the render, so
the render uses the facts the key saw.

Usage: host-facts.py TREE_DIR
"""
import json
import os
import sys


def main():
    if len(sys.argv) != 2 or not os.path.isdir(sys.argv[1]):
        sys.exit("usage: host-facts.py TREE_DIR (the --tree of ansible -m setup)")
    tree = sys.argv[1]
    out = {}
    for ih in sorted(os.listdir(tree)):
        f = json.load(open(os.path.join(tree, ih))).get("ansible_facts", {})
        if not f:
            sys.exit("no facts for %s in %s" % (ih, tree))
        out[ih] = {"default_ipv4": {"address": f.get("ansible_default_ipv4", {}).get("address", "")},
                   "memtotal_mb": f["ansible_memtotal_mb"], "processor_vcpus": f["ansible_processor_vcpus"],
                   "processor_count": f["ansible_processor_count"]}
    json.dump(out, sys.stdout, sort_keys=True)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
