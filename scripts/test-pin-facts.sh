#!/usr/bin/env bash
# The offline render pins the OS facts where ala-install reads them.
#
# Since ala-install read its facts as ansible_facts['...'] (upstream f9e25e30, ahead of
# ansible-core 2.24), render-properties-offline.sh's `-e ansible_distribution=Ubuntu` no
# longer reached common/setfacts: on a Debian controller no Ubuntu branch ran, `mysql`
# stayed undefined and logger and lists failed to render. playbooks/library/pin_facts.py
# sets ansible_facts; this checks that it does, that -e alone does not (why it exists),
# and that the render script pins the same OS through both.
# ~5 s, no Docker.
set -eu
cd "$(dirname "$0")/.."

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

ANSIBLE_PLAYBOOK="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}ansible-playbook"
command -v "$ANSIBLE_PLAYBOOK" >/dev/null || ANSIBLE_PLAYBOOK=ansible-playbook
# memory cache: a persistent one (jsonfile, gathering=smart) would keep the fake facts
# for localhost, and the second play would read them instead of gathering.
export ANSIBLE_LIBRARY="$PWD/playbooks/library" ANSIBLE_CACHE_PLUGIN=memory ANSIBLE_NOCOLOR=1 \
  ANSIBLE_LOCALHOST_WARNING=false

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cat >"$T/play.yml" <<'YAML'
- hosts: localhost
  connection: local
  gather_facts: true
  tasks:
    - pin_facts:
        facts: {distribution: pin-test-os, distribution_version: "0.42"}
      when: pin | bool
    - ansible.builtin.copy:
        dest: "{{ out }}"
        content: "{{ ansible_facts['distribution'] }} {{ ansible_facts['distribution_version'] }}"
YAML

"$ANSIBLE_PLAYBOOK" -i localhost, "$T/play.yml" -e pin=true -e "out=$T/pinned" >"$T/log" 2>&1 \
  || { cat "$T/log" >&2; fail "the play with pin_facts did not run"; }
[ "$(cat "$T/pinned")" = "pin-test-os 0.42" ] || fail "pin_facts did not set ansible_facts: $(cat "$T/pinned")"
pass "pin_facts sets ansible_facts"

"$ANSIBLE_PLAYBOOK" -i localhost, "$T/play.yml" -e pin=false -e "out=$T/extra" \
  -e ansible_distribution=pin-test-os >"$T/log" 2>&1 || { cat "$T/log" >&2; fail "the play without pin_facts did not run"; }
case "$(cat "$T/extra")" in pin-test-os*) fail "-e now reaches ansible_facts: pin_facts may be unnecessary";; esac
pass "-e ansible_distribution alone leaves ansible_facts['distribution'] alone"

# The render pins one OS, the same through pin_facts and through -e.
R=scripts/render-properties-offline.sh
python3 - "$R" <<'EOF' || fail "$R: pin_facts and the -e flags pin different OS facts (or one is missing)"
import re, sys
src = open(sys.argv[1]).read()
block = re.search(r"- pin_facts:\n\s+facts:\n((?:\s+\w+: .+\n)+)", src)
pinned = dict(re.findall(r"(\w+): \"?([^\"\n]+)\"?", block.group(1))) if block else {}
extra = dict(re.findall(r"-e ansible_(\w+)=([^\s)]+)", src))
extra.pop("become", None)
assert pinned and extra, (pinned, extra)
assert all(pinned.get(k) == v for k, v in extra.items()), (pinned, extra)
EOF
grep -q 'ANSIBLE_LIBRARY="$REPO_ROOT/playbooks/library' "$R" || fail "$R does not put playbooks/library on ANSIBLE_LIBRARY"
grep -q 'ANSIBLE_CACHE_PLUGIN=memory' "$R" || fail "$R would leave the pinned facts in a persistent fact cache"
pass "the offline render pins the same OS through pin_facts and -e, in a memory fact cache"

# The bundle render (playbooks/bundle-render.yml) gives ala-install the real host's facts, not
# the render container's: its pre_tasks, run here, feed ala-install's nginx_worker_processes.
python3 - "$T" <<'PY' || fail "could not build the bundle-render pre_tasks play"
import os, sys, yaml
t = sys.argv[1]
pre = yaml.safe_load(open("playbooks/bundle-render.yml"))[0]["pre_tasks"]
play = [{"hosts": "localhost", "connection": "local", "gather_facts": True,
         "vars": {"render_host_facts": {"default_ipv4": {"address": "10.9.9.7"}, "memtotal_mb": 1234,
                                        "processor_vcpus": 7, "processor_count": 7}},
         "pre_tasks": pre,
         "tasks": [{"ansible.builtin.include_vars": {"file": os.path.abspath("ala-install/ansible/roles/nginx/defaults/main.yml"),
                                                     "name": "ala_nginx"}},
                   {"ansible.builtin.copy": {"dest": t + "/bundle",
                    "content": "{{ ala_nginx.nginx_worker_processes }} {{ ansible_facts['memtotal_mb'] }}"
                               " {{ ansible_facts['default_ipv4']['address'] }}"}}]}]
yaml.safe_dump(play, open(t + "/bundle.yml", "w"))
PY
"$ANSIBLE_PLAYBOOK" -i localhost, "$T/bundle.yml" >"$T/log" 2>&1 || { cat "$T/log" >&2; fail "the bundle-render pre_tasks did not run"; }
[ "$(cat "$T/bundle")" = "7 1234 10.9.9.7" ] ||
  fail "bundle render: ala-install sees the container's facts, not the host's: $(cat "$T/bundle")"
pass "the bundle render hands ala-install the real host's facts (nginx_worker_processes, memory, IP)"
