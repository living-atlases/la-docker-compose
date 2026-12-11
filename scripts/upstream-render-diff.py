#!/usr/bin/env python3
"""Show whether an ala-install change alters what existing deployments render.

Why this exists
---------------
A change we send upstream is merged by us, without waiting for a review, only when it
does not touch any deployment that exists today (vm, swarm, k8s, or no deployment_type
at all). "It only adds an option" is a reading, and readings were wrong twice in one
afternoon: an `{% endif %}` on its own line added a blank line to every vhost, and a
gate written as "not a VM" also switched things on for swarm and k8s. So the claim is
checked, not read:

  * every template the change touches, and every template that includes one of them,
    is rendered with the role defaults before and after, once per deployment type, and
    compared byte for byte;
  * a render only proves the lines it reached. A change behind `{% if ssl %}` is
    invisible when no case sets ssl, so a marker is planted at every changed line, old
    and new, and a line no render reaches is reported instead of passed. The one
    exception is what an opt-in change is made of: a new line behind a condition that
    reads nothing but new variables or deployment_type, and is false for every
    deployment type proven. (Lines an `or` could light through an existing variable
    are not excused: the whole condition has to be new.);
  * every task whose `when` changed has the old and the new condition evaluated for
    each deployment type;
  * anything else the change does (a task added, a default value changed, a handler,
    a play) cannot be judged by a render, and is listed as needing a reader.

"After" is the change merged into the base, not the branch tip, so a branch cut months
ago is judged against today's upstream.

Usage
    scripts/upstream-render-diff.py [--repo DIR] [--base REF] [--head REF]
                                    [--types "unset vm swarm k8s"] [--cases DIR] [--keep DIR]

    --repo    the ala-install checkout (default: ./ala-install)
    --base    what the change is measured against (default: upstream/master)
    --head    the change (default: HEAD)
    --types   deployment types to prove unchanged; "unset" leaves the variable undefined
    --cases   where the per-role render cases live (default: scripts/upstream-render-diff.d)
    --keep    keep the rendered trees in DIR instead of a temp dir

Variables a template needs and nobody defines are given the same placeholder on both
sides. A role whose templates need real structure to render (a list of paths, say)
gets it from <cases dir>/<role>.yml: `vars` for fixed values and
`matrix` for the ones to combine (a null entry means "leave it undefined").

Exit codes: 0 nothing existing changes; 1 something does (the difference is printed);
2 not proven either way (a part of the change needs reading, or would not render):
the change may still be harmless, but it is a person who says so, line by line.
Nothing here reads an inventory, so nothing printed can be a secret.
"""
import argparse
import base64
import concurrent.futures
import difflib
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ANSIBLE_PLAYBOOK = os.environ.get("ANSIBLE_PLAYBOOK", "ansible-playbook")
ROLE_RE = re.compile(r"^ansible/roles/([^/]+)/(.+)$")
UNDEFINED_RE = re.compile(r"'(\w+)' is undefined")
REF_RE = re.compile(r"""{%-?\s*(?:include|import|extends|from)\s+['"]([^'"]+)['"]""")
DOCS = (".md", ".txt", ".png", ".jpg", ".svg")
STUB = "x"


def git(repo, *args, check=True):
    r = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        sys.exit(f"git {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout


def show(repo, tree, path):
    # A role may ship a binary next to its templates: decode what can be decoded.
    r = subprocess.run(["git", "-C", repo, "show", f"{tree}:{path}"], capture_output=True)
    return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else None


def export(repo, tree, roles, dest):
    """Check out the given roles of a tree into dest."""
    os.makedirs(dest, exist_ok=True)
    paths = [f"ansible/roles/{r}" for r in roles
             if git(repo, "ls-tree", "-d", "--name-only", tree, f"ansible/roles/{r}", check=False).strip()]
    if paths:
        ar = subprocess.run(["git", "-C", repo, "archive", tree, *paths], capture_output=True, check=True)
        subprocess.run(["tar", "-x", "-C", dest], input=ar.stdout, check=True)


def run_playbook(plays, workdir, name):
    pb = os.path.join(workdir, name)
    with open(pb, "w") as f:
        yaml.safe_dump(plays, f, default_flow_style=False, width=10000)
    env = dict(os.environ, ANSIBLE_LOCALHOST_WARNING="false", ANSIBLE_INVENTORY_UNPARSED_WARNING="false",
               ANSIBLE_DEPRECATION_WARNINGS="false", ANSIBLE_NOCOLOR="1")
    return subprocess.run([ANSIBLE_PLAYBOOK, "-i", "localhost,", pb], capture_output=True, text=True, env=env)


# ── templates ────────────────────────────────────────────────────────────────

def templates_to_render(repo, tree, role, changed, whole_role):
    """The changed templates of a role plus every template that pulls one of them in."""
    listing = git(repo, "ls-tree", "-r", "--name-only", tree, f"ansible/roles/{role}/templates", check=False).split("\n")
    all_t = [p.split(f"ansible/roles/{role}/templates/", 1)[1] for p in listing if p]
    if whole_role:
        return sorted(all_t)
    refs = {}
    for t in all_t:
        body = show(repo, tree, f"ansible/roles/{role}/templates/{t}") or ""
        refs[t] = {os.path.basename(x) for x in REF_RE.findall(body)}
    want = {t for t in all_t if t in changed}
    names = {os.path.basename(t) for t in want}
    grew = True
    while grew:
        grew = False
        for t in all_t:
            if t not in want and refs[t] & names:
                want.add(t)
                names.add(os.path.basename(t))
                grew = True
    return sorted(want)


def tag_start(src, offset):
    """offset, or the start of the {% %}, {{ }} or {# #} it falls inside."""
    opened = None
    for m in re.finditer(r"{%|%}|{{|}}|{#|#}", src):
        if m.start() >= offset:
            break
        tok = m.group()
        if opened is None and tok in ("{%", "{{", "{#"):
            opened = (tok, m.start())
        elif opened and tok == {"{%": "%}", "{{": "}}", "{#": "#}"}[opened[0]]:
            opened = None
    return opened[1] if opened else offset


def plant_probes(repo, base, merged, role, changed, base_probe_dir, new_probe_dir):
    """Mark every changed line of the templates, on both sides.

    Returns two {marker: (template, line, offset)}: the base side (the lines that go
    away, and the place where the new ones arrive) and the merged side (each new line,
    at its start and at its end: `{% else %}text` changes branch halfway).
    """
    old_probes, new_probes = {}, {}
    for t in sorted(changed):
        path = f"ansible/roles/{role}/templates/{t}"
        old, new = show(repo, base, path), show(repo, merged, path)
        if old is None or new is None:
            continue
        ol, nl = old.splitlines(True), new.splitlines(True)
        want_old, want_new = set(), set()  # (line index, at its end?)
        for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, ol, nl, autojunk=False).get_opcodes():
            if tag == "equal":
                continue
            want_old |= {(i1, False), (i2, False)} | {(i, True) for i in range(i1, i2)}
            want_new |= {(j, e) for j in range(j1, j2) for e in (False, True)}
        for src, lines, want, probes, dest, side in ((old, ol, want_old, old_probes, base_probe_dir, "B"),
                                                     (new, nl, want_new, new_probes, new_probe_dir, "N")):
            starts = [0]
            for line in lines:
                starts.append(starts[-1] + len(line))
            spots = {}
            for idx, at_end in want:
                if idx >= len(lines):
                    off = len(src)
                elif at_end:
                    off = starts[idx] + len(lines[idx].rstrip("\r\n"))
                else:
                    off = starts[idx]
                spots.setdefault(tag_start(src, off), min(idx + 1, len(lines)))
            out = src
            for off in sorted(spots, reverse=True):
                marker = f"@@RD{side}{len(probes)}@@"
                probes[marker] = (t, spots[off], off)
                out = out[:off] + marker + out[off:]
            with open(os.path.join(dest, path), "w") as fh:
                fh.write(out)
    return old_probes, new_probes


TAG_RE = re.compile(r"{%-?\s*(\w+)\s*(.*?)\s*-?%}", re.S)
WORDS = {"true", "false", "True", "False", "and", "or", "not", "in", "is", "defined", "undefined", "none",
         "None", "bool", "default", "int", "string", "length", "if", "else", "lower", "upper", "list", "d",
         "match", "search", "version", "succeeded", "failed", "skipped", "changed"}


def names_in(expr):
    return set(re.findall(r"\b[a-zA-Z_][a-zA-Z0-9_]*\b", re.sub(r"'[^']*'|\"[^\"]*\"", "", expr))) - WORDS


def enclosing(src, offset):
    """The conditions a place of a template sits behind, outermost first.

    Each is an expression that has to be true for the place to be rendered; a `for`, a
    macro or any other block is there too, as None: it encloses, and says nothing.
    Returns None when the tags do not nest the way this expects.
    """
    src = re.sub(r"{#.*?#}", lambda m: " " * len(m.group()), src, flags=re.S)
    stack, raw = [], False
    for m in TAG_RE.finditer(src):
        if m.start() >= offset:
            break
        kw, rest = m.group(1), m.group(2)
        if raw:
            raw = kw != "endraw"
        elif kw == "raw":
            raw = True
        elif kw == "if":
            stack.append(["if", [rest], f"({rest})"])
        elif kw in ("elif", "else"):
            if not stack:
                return None
            top = stack[-1]
            if top[0] != "if":
                top[2] = None  # the else of a for
                continue
            earlier = "not (" + " or ".join(f"({c})" for c in top[1]) + ")"
            top[2] = f"({earlier} and ({rest}))" if kw == "elif" else f"({earlier})"
            top[1].append(rest)
        elif kw in ("for", "macro", "call", "filter", "block", "with", "autoescape", "trans") \
                or (kw == "set" and "=" not in rest):
            stack.append([kw, [], None])
        elif kw.startswith("end"):
            if not stack:
                return None
            stack.pop()
    return [e[2] for e in stack]


def always_off(exprs, types, defaults, workdir):
    """The expressions that are never true, for any deployment type, given only the role defaults.

    They read nothing but new variables and deployment_type, so what they give here is
    what they give in any deployment of that type. One that fails (deployment_type
    undefined and compared bare) is as off as a false one: the template stops at that
    tag, and the lines behind it are not rendered either.
    """
    exprs = sorted(exprs)
    if not exprs:
        return set()
    dests, plays = [], []
    for n, t in enumerate(types):
        v = dict(defaults)
        if t != "unset":
            v["deployment_type"] = t
        tasks = [{"ansible.builtin.set_fact": {f"x_{i}": "{{ (" + e + ") | bool }}"},
                  "ignore_errors": True, "register": f"rx_{i}"} for i, e in enumerate(exprs)]
        dests.append(os.path.join(workdir, f"optin-{n}.json"))
        cells = ", ".join(f"(x_{i} if rx_{i} is not failed else 'ERROR')" for i in range(len(exprs)))
        tasks.append({"ansible.builtin.copy": {"dest": dests[-1], "content": "{{ [" + cells + "] | to_json }}"}})
        plays.append({"hosts": "localhost", "connection": "local", "gather_facts": False, "vars": v, "tasks": tasks})
    for d in dests:
        if os.path.exists(d):
            os.remove(d)
    run_playbook(plays, workdir, "optin.yml")
    off = set(exprs)
    for d in dests:
        if not os.path.exists(d):
            return set()
        with open(d) as fh:
            off &= {e for e, val in zip(exprs, json.load(fh)) if val is False or val == "ERROR"}
    return off


def role_cases(role, types, cases_dir):
    """One dict of variables per combination to render: deployment types x the role's matrix."""
    fixed, matrix = {}, {}
    f = os.path.join(cases_dir, f"{role}.yml")
    if os.path.exists(f):
        with open(f) as fh:
            d = yaml.safe_load(fh) or {}
        fixed, matrix = d.get("vars") or {}, d.get("matrix") or {}
    keys = sorted(matrix)
    cases = []
    for t in types:
        for combo in itertools.product(*(matrix[k] for k in keys)):
            v = dict(fixed)
            label = [f"deployment_type={t}"]
            if t != "unset":
                v["deployment_type"] = t
            for k, val in zip(keys, combo):
                label.append(f"{k}={'unset' if val is None else val}")
                if val is not None:
                    v[k] = val
            cases.append((" ".join(label), v))
    return cases


def render_role(tree_dir, role, templates, cases, stubs, workdir, tag):
    """Render every template for every case. Returns {(case, template): (text or None, error)}.

    The render is the template lookup, which runs inside ansible-playbook itself and gives
    the same bytes as the template module without starting a module per file (a second per
    file, and a whole-vhost comparison is hundreds of them). The text travels base64
    encoded: a rendered JSON or YAML file would otherwise be turned back into a structure.
    """
    role_dir = os.path.join(tree_dir, "ansible", "roles", role)
    # Role defaults are the weakest values there are and a case must win over them, but
    # as vars_files they would beat the play's vars (a case with ssl=false rendered
    # with the default ssl=true). So they are merged under the case here; role vars do
    # beat an inventory, and stay a vars_file.
    defaults, var_files = {}, []
    dpath, vpath = (os.path.join(role_dir, d, "main.yml") for d in ("defaults", "vars"))
    if os.path.exists(dpath):
        try:
            with open(dpath) as fh:
                defaults = yaml.safe_load(fh) or {}
        except yaml.YAMLError:
            var_files.append(dpath)  # a custom tag: let ansible read it, cases lose to it
    if os.path.exists(vpath):
        var_files.append(vpath)
    plays, cells = [], []
    for c, (_, v) in enumerate(cases):
        tasks = []
        for i, t in enumerate(templates):
            src = os.path.join(role_dir, "templates", t)
            tasks.append({"ansible.builtin.set_fact": {
                f"rd_t_{c}_{i}": "{{ lookup('ansible.builtin.template', '" + src + "') | b64encode }}"},
                "ignore_errors": True, "register": f"rd_e_{c}_{i}"})
            cells.append(f"[rd_e_{c}_{i} is failed, (rd_e_{c}_{i}.msg | default('') | string) "
                         f"if rd_e_{c}_{i} is failed else rd_t_{c}_{i}]")
        plays.append({"hosts": "localhost", "connection": "local", "gather_facts": False,
                      "vars_files": var_files, "vars": {**{s: STUB for s in stubs}, **defaults, **v},
                      "tasks": tasks})
    out = os.path.join(workdir, f"{tag}-{role}.json")
    if os.path.exists(out):
        os.remove(out)
    plays.append({"hosts": "localhost", "connection": "local", "gather_facts": False, "tasks": [
        {"ansible.builtin.copy": {"dest": out, "content": "{{ [" + ", ".join(cells) + "] | to_json }}"}}]})
    proc = run_playbook(plays, workdir, f"{tag}-{role}.yml")
    keys = [(label, t) for label, _ in cases for t in templates]
    if not os.path.exists(out):
        tail = " | ".join((proc.stdout + proc.stderr).strip().splitlines()[-3:])
        return {k: (None, "the play did not run: " + tail) for k in keys}
    with open(out) as fh:
        flat = json.load(fh)
    return {k: ((None, val) if bad else (base64.b64decode(val).decode("utf-8", "replace"), ""))
            for k, (bad, val) in zip(keys, flat)}


def compare_templates(repo, base, merged, roles, types, cases_dir, workdir, report):
    """roles: {role: (changed template paths, render the whole role?)}"""
    base_dir, new_dir, probe_dir, nprobe_dir = (os.path.join(workdir, d) for d in ("base", "new", "probe", "new-probe"))
    export(repo, base, roles, base_dir)
    export(repo, merged, roles, new_dir)
    export(repo, base, roles, probe_dir)
    export(repo, merged, roles, nprobe_dir)
    known = {}

    def is_new(name):
        if name not in known:
            known[name] = bool(git(repo, "grep", "-lwF", "-e", name, base, "--", "ansible", check=False).strip())
        return not known[name]
    for role, (changed, whole) in sorted(roles.items()):
        templates = templates_to_render(repo, base, role, changed, whole)
        new_only = sorted(t for t in templates_to_render(repo, merged, role, changed, whole) if t not in templates)
        for t in new_only:
            report.same(f"{role}: templates/{t} is new, nothing rendered it before")
        if not templates:
            continue
        cases = role_cases(role, types, cases_dir)
        old_probes, new_probes = plant_probes(repo, base, merged, role, changed, probe_dir, nprobe_dir)
        # A variable a case leaves undefined on purpose is never given a placeholder:
        # "deployment_type is not set" has to stay not set.
        dimensions = {"deployment_type"} | {k for _, v in cases for k in v}
        stubs = set()
        # Ansible names one undefined variable per failed render, so a template that reads
        # forty settings takes forty rounds. The loop ends when a round finds no new name.
        for _ in range(150):
            with concurrent.futures.ThreadPoolExecutor(4) as pool:
                fa = pool.submit(render_role, base_dir, role, templates, cases, stubs, workdir, "base")
                fb = pool.submit(render_role, new_dir, role, templates, cases, stubs, workdir, "new")
                fp = pool.submit(render_role, probe_dir, role, templates, cases, stubs, workdir, "probe")
                fq = pool.submit(render_role, nprobe_dir, role, templates, cases, stubs, workdir, "new-probe")
                a, b, probed, nprobed = fa.result(), fb.result(), fp.result(), fq.result()
            missing = {m for r in (a, b) for _, err in r.values() for m in UNDEFINED_RE.findall(err)} - stubs - dimensions
            if not missing:
                break
            stubs |= missing
        for t in templates:
            differ, unrendered = [], []
            for label, _ in cases:
                (ta, ea), (tb, eb) = a[(label, t)], b[(label, t)]
                if ta is not None and tb is not None:
                    if ta != tb:
                        differ.append((label, ta, tb))
                elif ta is not None or tb is not None:
                    differ.append((label, "<rendered>\n" if tb is None else f"<failed: {ea}>\n",
                                   "<rendered>\n" if ta is None else f"<failed: {eb}>\n"))
                else:
                    unrendered.append((label, ea))
            name = f"{role}: templates/{t}"
            if differ:
                label, ta, tb = differ[0]
                d = "".join(itertools.islice(difflib.unified_diff(
                    ta.splitlines(True), tb.splitlines(True), "before", "after", n=2), 40))
                report.diff(f"{name}: {len(differ)} of {len(cases)} renders differ, first with {label}", d)
            elif len(unrendered) == len(cases):
                report.read(f"{name}: would not render on either side ({unrendered[0][1][:160]})")
            elif unrendered:
                # A case that fails before and after is not a deployment that works today.
                report.same(f"{name}: {len(cases) - len(unrendered)} renders identical, {len(unrendered)} "
                            f"cases do not render before or after ({unrendered[0][0]}: {unrendered[0][1][:80]})")
            else:
                report.same(f"{name}: {len(cases)} renders identical")
        # A fragment rendered on its own reaches every line of itself; what counts is
        # whether the templates that include it reach them.
        included = {os.path.basename(x) for t in templates
                    for x in REF_RE.findall(show(repo, base, f"ansible/roles/{role}/templates/{t}") or "")}
        where = os.path.join(os.path.basename(cases_dir), role + ".yml")

        def unreached(probes, renders):
            text = "".join(r or "" for (_, t), (r, _) in renders.items() if os.path.basename(t) not in included)
            return {m: v for m, v in probes.items() if m not in text}

        dark = {}
        for t, line, _ in unreached(old_probes, probed).values():
            dark.setdefault(t, set()).add(line)
        for t, lines in sorted(dark.items()):
            report.read(f"{role}: templates/{t}: no case renders what changes at line "
                        f"{', '.join(str(n) for n in sorted(lines))} of the old file: it sits behind a "
                        f"condition, turn it on in {where}")

        # New lines nobody renders: fine when what keeps them off is the new option
        # itself, and only then.
        new_dark = unreached(new_probes, nprobed)
        chains = {}
        for m, (t, line, off) in new_dark.items():
            src = show(repo, merged, f"ansible/roles/{role}/templates/{t}") or ""
            chain = enclosing(src, off) or []
            chains[m] = [e for e in chain if e and all(n == "deployment_type" or is_new(n) for n in names_in(e))]
        try:
            with open(os.path.join(new_dir, "ansible", "roles", role, "defaults", "main.yml")) as fh:
                defaults = yaml.safe_load(fh) or {}
        except (OSError, yaml.YAMLError):
            defaults = {}
        off = always_off({e for c in chains.values() for e in c}, types, defaults, workdir)
        dark = {}
        for m, (t, line, _) in new_dark.items():
            if not any(e in off for e in chains[m]):
                dark.setdefault(t, set()).add(line)
        for t, lines in sorted(dark.items()):
            report.read(f"{role}: templates/{t}: no case renders the new line "
                        f"{', '.join(str(n) for n in sorted(lines))}, and what keeps it off is not only a new "
                        f"option: turn the condition on in {where}")


# ── task conditions ──────────────────────────────────────────────────────────

def flatten(tasks, out):
    for t in tasks or []:
        if not isinstance(t, dict):
            continue
        kids = [k for k in ("block", "rescue", "always") if k in t]
        out.append({k: v for k, v in t.items() if k not in kids})
        for k in kids:
            flatten(t[k], out)
    return out


def when_expr(task):
    w = task.get("when")
    if w is None:
        return "true"
    parts = w if isinstance(w, list) else [w]
    return " and ".join(f"({p})" for p in parts)


def sig(task):
    return json.dumps({k: v for k, v in task.items() if k != "when"}, sort_keys=True, default=str)


def compare_tasks(repo, base, merged, files, types, workdir, report):
    pairs = []  # (file, task name, old expr, new expr)
    for f in files:
        old_s, new_s = show(repo, base, f), show(repo, merged, f)
        if old_s is None:
            report.read(f"{f}: new task file")
            continue
        if new_s is None:
            report.read(f"{f}: task file removed")
            continue
        try:
            old, new = yaml.safe_load(old_s), yaml.safe_load(new_s)
        except yaml.YAMLError as e:
            report.read(f"{f}: not parseable as YAML ({e})")
            continue
        if not isinstance(old, list) or not isinstance(new, list) or any("hosts" in t for t in old + new if isinstance(t, dict)):
            report.read(f"{f}: not a task list")
            continue
        ot, nt = flatten(old, []), flatten(new, [])
        sm = difflib.SequenceMatcher(None, [sig(t) for t in ot], [sig(t) for t in nt], autojunk=False)
        touched = []
        for tag, i1, i2, j1, j2 in sm.get_opcodes():
            if tag == "equal":
                for o, n in zip(ot[i1:i2], nt[j1:j2]):
                    if when_expr(o) != when_expr(n):
                        pairs.append((f, str(o.get("name", "(unnamed)")), when_expr(o), when_expr(n)))
            else:
                touched += [str(t.get("name", "(unnamed)")) for t in ot[i1:i2] + nt[j1:j2]]
        if touched:
            report.read(f"{f}: tasks added, removed or changed beyond their condition: "
                        + "; ".join(sorted(set(touched))[:6]))
        elif not any(p[0] == f for p in pairs):
            report.same(f"{f}: no task changed (comments or layout only)")
    if not pairs:
        return
    if any("{{" in o + n for _, _, o, n in pairs):
        report.read("a changed condition uses {{ }}: evaluate it by hand")
        return
    free = sorted(set().union(*(names_in(o + " " + n) for _, _, o, n in pairs)) - {"deployment_type"})
    out = os.path.join(workdir, "conditions")
    os.makedirs(out, exist_ok=True)
    plays, labels = [], []
    for t in types:
        for mode in ("true", "false", None):
            v = {} if mode is None else {n: mode for n in free}
            if t != "unset":
                v["deployment_type"] = t
            tasks = []
            for side in ("o", "n"):
                for i, p in enumerate(pairs):
                    expr = p[2] if side == "o" else p[3]
                    tasks.append({"ansible.builtin.set_fact": {f"{side}_{i}": "{{ (" + expr + ") | bool }}"},
                                  "ignore_errors": True, "register": f"r{side}_{i}"})
            cells = ", ".join(f"[({s}_{i} if r{s}_{i} is not failed else 'ERROR')]"
                              for i in range(len(pairs)) for s in ("o", "n"))
            dest = os.path.join(out, f"{len(plays)}.json")
            tasks.append({"ansible.builtin.copy": {"dest": dest, "content": "{{ [" + cells + "] | to_json }}"}})
            plays.append({"hosts": "localhost", "connection": "local", "gather_facts": False, "vars": v, "tasks": tasks})
            labels.append((f"deployment_type={t}" + ("" if mode is None else f", other variables {mode}"), dest))
    proc = run_playbook(plays, workdir, "conditions.yml")
    bad = {i: [] for i in range(len(pairs))}
    judged = {i: 0 for i in range(len(pairs))}
    for label, dest in labels:
        if not os.path.exists(dest):
            report.read("the changed conditions could not be evaluated: "
                        + " | ".join((proc.stdout + proc.stderr).strip().splitlines()[-2:]))
            return
        with open(dest) as fh:
            flat = [c[0] for c in json.load(fh)]
        for i in range(len(pairs)):
            o, n = flat[2 * i], flat[2 * i + 1]
            # A case that fails today is not a deployment that works today.
            if o != "ERROR":
                judged[i] += 1
                if o != n:
                    bad[i].append(f"{label}: {o} -> {n}")
    for i, (f, name, o, n) in enumerate(pairs):
        if bad[i]:
            report.diff(f"{f}: task \"{name}\": the condition changes for {len(bad[i])} of {len(labels)} cases",
                        f"  before: {o}\n  after:  {n}\n  " + "\n  ".join(bad[i][:6]) + "\n")
        elif not judged[i]:
            report.read(f"{f}: task \"{name}\": the old condition could not be evaluated in any case "
                        f"({o}), compare it with the new one by hand ({n})")
        else:
            report.same(f"{f}: task \"{name}\": condition evaluates the same in {judged[i]} cases")


# ── defaults ─────────────────────────────────────────────────────────────────

def compare_defaults(repo, base, merged, f, report):
    try:
        old = yaml.safe_load(show(repo, base, f) or "") or {}
        new = yaml.safe_load(show(repo, merged, f) or "") or {}
    except yaml.YAMLError as e:
        report.read(f"{f}: not parseable as YAML ({e})")
        return True
    gone = sorted(k for k in old if k not in new)
    moved = sorted(k for k in old if k in new and old[k] != new[k])
    added = sorted(k for k in new if k not in old)
    if gone or moved:
        report.read(f"{f}: values existing deployments read have changed: " + ", ".join((gone + moved)[:8]))
        return True
    # A name the tree already reads (`x | default(...)`, `x is defined`) is not new to
    # the deployments that render it: giving it a default changes what they get.
    known = [k for k in added
             if git(repo, "grep", "-lwF", "-e", k, base, "--", "ansible", check=False).strip()]
    if known:
        report.read(f"{f}: new defaults for names the tree already reads: " + ", ".join(known[:8]))
        return True
    if added:
        report.same(f"{f}: only new variables ({', '.join(added[:8])})")
    else:
        report.same(f"{f}: no value changed")
    return False


# ── report ───────────────────────────────────────────────────────────────────

class Report:
    def __init__(self):
        self.n = {"same": 0, "diff": 0, "read": 0}

    def same(self, msg):
        self.n["same"] += 1
        print(f"[SAME] {msg}")

    def diff(self, msg, detail=""):
        self.n["diff"] += 1
        print(f"[DIFF] {msg}")
        if detail:
            print("".join("       " + line for line in detail.splitlines(True)), end="")

    def read(self, msg):
        self.n["read"] += 1
        print(f"[READ] {msg}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--repo", default="ala-install")
    ap.add_argument("--base", default="upstream/master")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--types", default="unset vm swarm k8s")
    ap.add_argument("--cases", default=os.path.join(HERE, "upstream-render-diff.d"))
    ap.add_argument("--keep")
    a = ap.parse_args()
    types = a.types.split()
    for ref in (a.base, a.head):
        if subprocess.run(["git", "-C", a.repo, "rev-parse", "--verify", "-q", ref + "^{commit}"],
                          capture_output=True).returncode != 0:
            sys.exit(f"{ref}: not a commit in {a.repo} (fetch it, or pass --base/--head)")
    mt = subprocess.run(["git", "-C", a.repo, "merge-tree", "--write-tree", a.base, a.head], capture_output=True, text=True)
    if mt.returncode != 0:
        print(f"[READ] {a.head} does not merge cleanly into {a.base}: rebase it first")
        return 2
    merged = mt.stdout.split()[0]
    changed = [p for p in git(a.repo, "diff", "--name-only", a.base, merged).split("\n") if p]
    report = Report()
    if not changed:
        print(f"[SAME] {a.head} changes nothing on top of {a.base}")
        return 0

    roles, task_files = {}, []
    for p in changed:
        m = ROLE_RE.match(p)
        if p.lower().endswith(DOCS):
            continue
        if not m:
            report.read(f"{p}: outside the roles, read it")
            continue
        role, rest = m.groups()
        if rest.startswith("templates/"):
            roles.setdefault(role, [set(), False])[0].add(rest[len("templates/"):])
        elif rest in ("defaults/main.yml", "vars/main.yml"):
            # New variables cannot reach a template that did not change; a changed or
            # removed one can reach any of them, so then the whole role is rendered.
            entry = roles.setdefault(role, [set(), False])
            entry[1] = compare_defaults(a.repo, a.base, merged, p, report) or entry[1]
        elif rest.startswith("tasks/") and rest.endswith((".yml", ".yaml")):
            task_files.append(p)
        else:
            report.read(f"{p}: neither a template, a task file nor role defaults, read it")

    workdir = a.keep or tempfile.mkdtemp(prefix="render-diff-")
    os.makedirs(workdir, exist_ok=True)
    try:
        if roles:
            compare_templates(a.repo, a.base, merged, {r: tuple(v) for r, v in roles.items()}, types,
                              a.cases, workdir, report)
        if task_files:
            compare_tasks(a.repo, a.base, merged, task_files, types, workdir, report)
    finally:
        if not a.keep:
            shutil.rmtree(workdir, ignore_errors=True)

    n = report.n
    print(f"\n{len(changed)} files changed: {n['same']} checks the same, {n['diff']} different, {n['read']} to read")
    if n["diff"]:
        print("RESULT: existing deployments would change")
        return 1
    if n["read"]:
        print("RESULT: not proven, the [READ] lines need a person")
        return 2
    print(f"RESULT: nothing changes for {', '.join(types)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
