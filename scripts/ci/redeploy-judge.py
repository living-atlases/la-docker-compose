#!/usr/bin/env python3
"""The verdict of the hot redeploy test on one host (#42), from its report.

    redeploy-judge.py REPORT [--label HOST]

REPORT is what scripts/ci/host-redeploy-probe.sh finish printed on the host. The
contract a redeploy over a live stack must keep, each rule a FAIL line:
  - nginx never refused a connection while it ran (a DOWN probe sample; SLOW is a host
    saturated by the redeploy, and BLIP one request lost to a graceful reload and served on
    the immediate retry: neither is downtime, both are only counted and shown);
  - the file canary in /data and the MySQL canary row survived;
  - no la_* container is recreated without a reason (#22). Every one running before
    still runs, with the same id, unless:
      * it was unhealthy before: the redeploy heals it (the OIDC boot-ordering churn of
        collectory/logger/spatial-hub);
      * its compose definition changed (the config-hash label differs): that is what a
        redeploy is for, and the deploy recreates drifted services outside production.
        On a redeploy of the same commit it also means the render is not idempotent,
        so each one is listed with both hashes.
    A container that stopped fails whatever its state before.
Exit 0 when every rule holds, 1 otherwise, 2 on a report it cannot read.
"""
import argparse
import sys


def parse(lines):
    r = {"before": [], "after": {}, "probe": [], "canary_file": None, "canary_mysql": None}
    for raw in lines:
        f = raw.split()
        if not f:
            continue
        kind = f[0]
        if kind == "before" and len(f) >= 4:
            r["before"].append({"name": f[1], "id": f[2], "health": f[3],
                                "hash": f[4] if len(f) > 4 else "-"})
        elif kind == "after" and len(f) >= 3:
            r["after"][f[1]] = {"id": f[2], "hash": f[3] if len(f) > 3 else "-"}
        elif kind == "probe" and len(f) >= 4:
            r["probe"].append((f[1], f[2], f[3]))
        elif kind == "canary-file" and len(f) == 2:
            r["canary_file"] = f[1]
        elif kind == "canary-mysql" and len(f) == 2:
            r["canary_mysql"] = f[1]
    return r


def judge(r):
    """(messages, failed): every line is printed; failed when any is a FAIL."""
    out, failed = [], False

    def fail(msg):
        nonlocal failed
        failed = True
        out.append("FAIL: " + msg)

    if r["canary_file"] is None or not r["before"] and not r["after"]:
        return ["FAIL: the report is incomplete (no canary-file line, or no containers at all)"], True

    if r["probe"]:
        down = [p for p in r["probe"] if p[1] == "DOWN"]
        blips = [p for p in r["probe"] if p[1] == "BLIP"]
        slow = sum(1 for p in r["probe"] if p[1] == "SLOW")
        out.append(f"nginx probe: {len(down)} down (refused/reset) / {len(blips)} blip / {slow} slow (>5s)"
                   f" / {len(r['probe'])} samples")
        if blips:
            out.append("-- BLIP samples (failed once, served on the immediate retry: a reload's race) --")
            out.extend(" ".join(p) for p in blips)
        if down:
            out.append("-- DOWN samples (ts CLASS rc) --")
            out.extend(" ".join(p) for p in down)
            out.append(f"-- probe first/last: {r['probe'][0][0]} {r['probe'][-1][0]}")
            fail(f"nginx refused connections during redeploy ({len(down)} samples)")
    else:
        out.append("nginx probe: no samples (no la_nginx on this host)")

    if r["canary_file"] == "present":
        out.append("PASS: file canary preserved")
    else:
        fail("file canary deleted (/data was touched!)")

    if r["canary_mysql"] not in (None, "absent"):
        if r["canary_mysql"] == "1":
            out.append("PASS: mysql canary preserved")
        else:
            fail(f"mysql canary lost (count={r['canary_mysql']})")

    with_reason = without = 0
    for c in r["before"]:
        now = r["after"].get(c["name"])
        if now is None:
            without += 1
            fail(f"container {c['name']} was stopped (was {c['id']}, {c['health']})")
            continue
        if now["id"] == c["id"]:
            continue
        if c["health"] == "unhealthy":
            with_reason += 1
            out.append(f"RECREATED: {c['name']} (was unhealthy before: the redeploy heals it)")
        elif c["hash"] != "-" and now["hash"] != c["hash"]:
            with_reason += 1
            out.append(f"RECREATED: {c['name']} (its definition changed: config-hash {c['hash']} -> {now['hash']})")
        else:
            without += 1
            fail(f"container {c['name']} was recreated without a reason (now {now['id']}, was {c['id']}, same definition)")
    out.append(f"containers: {len(r['before'])} before, {with_reason} recreated with a reason, {without} without")
    if not without:
        out.append("PASS: no container recreated or stopped without a reason")
    return out, failed


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("report")
    ap.add_argument("--label", default="")
    a = ap.parse_args()
    try:
        lines = open(a.report, encoding="utf-8", errors="replace").read().splitlines()
    except OSError as e:
        print(f"FAIL: cannot read {a.report}: {e}")
        return 2
    out, failed = judge(parse(lines))
    prefix = f"[{a.label}] " if a.label else ""
    for line in out:
        print(prefix + line)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
