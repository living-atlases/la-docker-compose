#!/usr/bin/env python3
"""Fail on conditionals that are not strings, and on `set_fact` in k=v form.

From ansible-core 2.19 a conditional (`when:`, `failed_when:`, `changed_when:`,
`until:`, an `assert` `that:`) must be a string, a boolean or a list of them.
A plain YAML scalar with `: ` in it is not a string but a mapping:

    that:
      - text.find(a) < text.find('name: nginx_vhost')    # a dict, not an expression

Up to 2.17 Ansible turned that dict into a string and found it truthy, so the
assert passed whatever the file said; 2.19+ stops the play with "Conditional
expressions must be strings". Quote the whole expression.

`set_fact: flag=true` (k=v form) gives the STRING "true" from 2.19, which then
fails as a conditional itself. Use YAML: `set_fact: {flag: true}`.

Neither yamllint nor `--syntax-check` sees either one.

Usage: scripts/check-conditional-types.py [path ...]
       (default: roles/ playbooks/ molecule/ config-gen.yml)
"""
import sys
from pathlib import Path

try:
    import yaml
except ImportError as e:
    print(f"SKIP: {e.name} not installed (pip install pyyaml)")
    sys.exit(0)

DEFAULT_PATHS = ["roles", "playbooks", "molecule", "config-gen.yml"]
CONDITIONALS = ("when", "failed_when", "changed_when", "until")
ASSERT = ("assert", "ansible.builtin.assert")
SET_FACT = ("set_fact", "ansible.builtin.set_fact")
NESTED = ("block", "rescue", "always", "tasks", "pre_tasks", "post_tasks", "handlers")


def dicts(node):
    """Every mapping in a YAML document, plays, tasks and blocks included."""
    if isinstance(node, list):
        for item in node:
            yield from dicts(item)
    elif isinstance(node, dict):
        yield node
        for key in NESTED:
            if key in node:
                yield from dicts(node[key])


def bad_items(value):
    """The parts of a conditional that are neither a string nor a boolean."""
    items = value if isinstance(value, list) else [value]
    return [v for v in items if not isinstance(v, (str, bool))]


def check(path: Path) -> list[str]:
    try:
        docs = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
    except (yaml.YAMLError, UnicodeDecodeError, OSError):
        return []  # yamllint reports malformed YAML
    failures = []
    for doc in docs:
        for task in dicts(doc):
            name = task.get("name", "<unnamed>")
            for key in CONDITIONALS:
                if key in task:
                    for v in bad_items(task[key]):
                        failures.append(f"{path}: {name}: {key}: not a string: {v!r}")
            for module in ASSERT:
                args = task.get(module)
                if isinstance(args, dict) and "that" in args:
                    for v in bad_items(args["that"]):
                        failures.append(f"{path}: {name}: that: not a string: {v!r}")
            for module in SET_FACT:
                args = task.get(module)
                if isinstance(args, str) and "=" in args and "{{" not in args.split("=", 1)[0]:
                    failures.append(f"{path}: {name}: {module} in k=v form: {args!r}")
    return failures


def main(argv: list[str]) -> int:
    files: list[Path] = []
    for root in (Path(p) for p in (argv or DEFAULT_PATHS)):
        if root.is_file():
            files.append(root)
        elif root.is_dir():
            for pattern in ("**/*.yml", "**/*.yaml"):
                files.extend(root.glob(pattern))
    failures = [msg for f in sorted(set(files)) for msg in check(f)]
    for msg in failures:
        print(f"FAIL {msg}")
    print(f"{len(files)} file(s) checked, {len(failures)} conditional type error(s)")
    if failures:
        print("Quote the whole expression; use YAML booleans in set_fact.")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
