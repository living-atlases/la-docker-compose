#!/usr/bin/env python3
"""How much shell does each stage of a Jenkinsfile carry inline? (#42)

Shell written inside the Jenkinsfile cannot be run or tested outside a build that takes
hours. The rule is that a stage, or a helper function above `pipeline {}`, holds at most
a few lines of it and calls a script under scripts/ for the rest. This counts, for every
`sh` step, the lines of its script string (heredocs included: they are shell too), and
adds them up per stage or per function. Blank lines and `#` comment lines do not count;
commands joined on one line with `;` or `&&` (outside quotes) count one each.

    jenkinsfile-shell.py Jenkinsfile                   # the table
    jenkinsfile-shell.py --check BUDGET Jenkinsfile    # fail on growth

BUDGET is a text file of `<lines> <context>` lines (`#` comments allowed): the contexts
still over the default limit, each with the count it is allowed. It is a ratchet:
  - a context over the limit that is not listed fails;
  - a listed context over its count fails;
  - a listed context now under its count fails too, until the file is lowered to the
    new count (or the line dropped, once it is within the limit), so a gain cannot be
    lost again by the next change.

A context is `stage:<name>` or `def:<name>`; `top` is anything outside both. No
dependencies; it scans the text, it does not parse Groovy.
"""
import argparse
import re
import sys

DEFAULT_LIMIT = 5

STAGE = re.compile(r"""\bstage\s*\(\s*['"]([^'"]+)['"]\s*\)""")
DEF = re.compile(r"^def\s+(\w+)\s*\(")
PIPELINE = re.compile(r"^pipeline\s*\{")
# `sh` as a step: `sh '...'`, `sh("""`, `sh(returnStatus: true, script: """`, `sh(script: ...`
SH = re.compile(r"""(?<![\w.])sh\s*(\(\s*)?""")
QUOTES = ("'''", '"""', "'", '"')


def string_at(text, i):
    """The string literal starting at text[i]: (content, end index), or None."""
    for q in QUOTES:
        if text.startswith(q, i):
            j = i + len(q)
            while j < len(text):
                if text[j] == "\\":
                    j += 2
                    continue
                if text.startswith(q, j):
                    return text[i + len(q):j], j + len(q)
                if len(q) == 1 and text[j] == "\n":
                    return None  # not a one-line string after all
                j += 1
            return None
    return None


def first_script_string(text, i):
    """From just after `sh` / `sh(`: the script string, skipping named args before it."""
    m = re.compile(r"""\s*(?:(?!script\b)\w+\s*:\s*(?:true|false|\d+|'[^'\n]*'|"[^"\n]*")\s*,\s*)*(?:script\s*:\s*)?""").match(text, i)
    j = m.end() if m else i
    return string_at(text, j)


def commands_on(line):
    """1 + the `;` and `&&` separators outside quotes: three commands joined on one line
    are three lines' worth of shell, or the limit would only measure line length."""
    n, q, i = 1, None, 0
    while i < len(line):
        ch = line[i]
        if ch == "\\":
            i += 2
            continue
        if q:
            if ch == q:
                q = None
        elif ch in "'\"":
            q = ch
        elif ch == ";" and not line.startswith(";", i + 1):
            n += 1
        elif line.startswith("&&", i):
            n += 1
            i += 1
        i += 1
    return n


def shell_lines(script):
    # The Groovy escapes first, so quotes inside the shell are seen as quotes.
    script = script.replace('\\"', '"').replace("\\'", "'").replace("\\$", "$")
    return sum(commands_on(ln.strip()) for ln in script.split("\n")
               if ln.strip() and not ln.strip().startswith("#"))


def count(path):
    text = open(path, encoding="utf-8").read()
    # Context per character offset: walk the lines once and remember where each starts.
    contexts = []  # (offset, context)
    ctx, offset, in_pipeline = "top", 0, False
    for line in text.split("\n"):
        if PIPELINE.match(line):
            in_pipeline, ctx = True, "top"
        elif not in_pipeline and DEF.match(line):
            ctx = "def:" + DEF.match(line).group(1)
        m = STAGE.search(line)
        if m and in_pipeline:
            ctx = "stage:" + m.group(1)
        contexts.append((offset, ctx))
        offset += len(line) + 1

    def ctx_at(pos):
        lo, hi = 0, len(contexts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if contexts[mid][0] <= pos:
                lo = mid
            else:
                hi = mid - 1
        return contexts[lo][1]

    totals = {}
    pos = 0
    while True:
        m = SH.search(text, pos)
        if not m:
            break
        # skip `sh` inside a // comment line
        line_start = text.rfind("\n", 0, m.start()) + 1
        if text[line_start:m.start()].lstrip().startswith("//"):
            pos = m.end()
            continue
        found = first_script_string(text, m.end())
        if not found:
            pos = m.end()
            continue
        script, end = found
        c = ctx_at(m.start())
        totals[c] = totals.get(c, 0) + shell_lines(script)
        pos = end
    return totals


def read_budget(path):
    budget = {}
    for raw in open(path, encoding="utf-8"):
        line = raw.split("#", 1)[0].strip() if not raw.lstrip().startswith("#") else ""
        if not line:
            continue
        n, ctx = line.split(None, 1)
        budget[ctx.strip()] = int(n)
    return budget


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("files", nargs="+")
    ap.add_argument("--check", metavar="BUDGET", help="ratchet file; exit 1 on any breach")
    ap.add_argument("--limit", type=int, default=DEFAULT_LIMIT,
                    help=f"lines a context may carry without a budget line (default {DEFAULT_LIMIT})")
    a = ap.parse_args()

    totals = {}
    for f in a.files:
        for c, n in count(f).items():
            key = c if len(a.files) == 1 else f"{f}:{c}"
            totals[key] = totals.get(key, 0) + n

    if not a.check:
        for c, n in sorted(totals.items(), key=lambda kv: -kv[1]):
            print(f"{n:5d} {c}")
        print(f"{sum(totals.values()):5d} total")
        return 0

    budget = read_budget(a.check)
    bad = []
    for c, n in sorted(totals.items()):
        allowed = budget.get(c)
        if allowed is None:
            if n > a.limit:
                bad.append(f"{c}: {n} lines of inline shell, limit {a.limit}. Move it to a script under scripts/ (and test it).")
        elif n > allowed:
            bad.append(f"{c}: {n} lines of inline shell, budget {allowed}. It may only shrink.")
        elif n < allowed:
            if n <= a.limit:
                bad.append(f"{c}: down to {n} lines, within the limit: drop its line from {a.check}.")
            else:
                bad.append(f"{c}: down to {n} lines: lower its budget in {a.check} from {allowed} to {n}.")
    for c in sorted(set(budget) - set(totals)):
        bad.append(f"{c}: in {a.check} but not in the Jenkinsfile any more: drop its line.")
    for b in bad:
        print(f"[FAIL] {b}")
    if bad:
        return 1
    over = sum(1 for c in totals if c in budget)
    print(f"[PASS] inline shell within budget: {sum(totals.values())} lines, {over} context(s) still on the budget file, limit {a.limit}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
