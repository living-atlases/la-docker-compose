#!/usr/bin/env bash
# scripts/upstream-render-diff.py says "nothing changes" only when nothing changes.
#
# That script is what lets us merge an ala-install change ourselves, without a reviewer
# from ALA: it has to catch every way a change that "only adds an option" reaches a
# deployment that exists today. Each case below is one of those ways, written as a
# branch of a tiny throwaway role. The first two happened for real on 2026-12-10 (the
# blank line of ala-install#988, the "not a VM" gate of #995 and #1000); a false
# "nothing changes" on either would have been merged into every ALA vhost and log config.
#
# The opposite matters as much: the clean way of writing each change must pass, or the
# script would be ignored as noise.
# ~30 s, no Docker, no network. Needs ansible-playbook (run-tests.sh exports it).
set -eu
cd "$(dirname "$0")/.."

ANSIBLE_PLAYBOOK="${ANSIBLE_PLAYBOOK:-${VENV_MOLECULE:+$VENV_MOLECULE/bin/}ansible-playbook}"
command -v "$ANSIBLE_PLAYBOOK" >/dev/null || ANSIBLE_PLAYBOOK=ansible-playbook
command -v "$ANSIBLE_PLAYBOOK" >/dev/null || { echo "[SKIP] no ansible-playbook"; exit 0; }
export ANSIBLE_PLAYBOOK

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R="$T/repo"; ROLE="$R/ansible/roles/demo"
g() { git -C "$R" -c user.name=test -c user.email=test@example.org -c commit.gpgsign=false "$@"; }

# ── the role as it is upstream ───────────────────────────────────────────────
mkdir -p "$ROLE/defaults" "$ROLE/templates" "$ROLE/tasks" "$T/cases" "$T/cases-hsts"
git init -q -b master "$R"
cat >"$ROLE/defaults/main.yml" <<'EOF'
demo_port: 80
demo_name: example.org
demo_hsts: true
EOF
cat >"$ROLE/templates/listen.j2" <<'EOF'
    listen {{ demo_port }};
EOF
# demo_root has no default: the script has to give it the same placeholder on both sides.
cat >"$ROLE/templates/site.conf.j2" <<'EOF'
server {
{% include 'listen.j2' %}

    server_name {{ demo_name }};
{% if demo_ssl | default(false) %}
    ssl_certificate /etc/ssl/demo.pem;
{% endif %}
{% if demo_hsts %}
    add_header Strict-Transport-Security max-age=31536000;
{% endif %}
    root {{ demo_root }};
}
EOF
cat >"$ROLE/tasks/main.yml" <<'EOF'
- name: Write the site
  ansible.builtin.template:
    src: site.conf.j2
    dest: /etc/demo/site.conf

- name: Start the container
  ansible.builtin.command: docker start demo
  when: deployment_type | default('vm') == 'swarm'
EOF
printf 'A demo role.\n' >"$R/README.md"
g add -A; g commit -qm base

branch() {  # name: start a change from the base
  g checkout -q master; g checkout -q -b "$1"
}
commit() { g add -A; g commit -qm "$1"; }

# ── the changes ──────────────────────────────────────────────────────────────
# An option block appended to a fragment. It looks harmless and is the ala-install#988
# trap: an include drops the last newline of the fragment, which used to be the one after
# `listen` and is now the one after `{% endif %}`, so every site gains a line.
branch blank-line
cat >>"$ROLE/templates/listen.j2" <<'EOF'
{% if demo_limit | default(false) %}
    limit_req zone=demo;
{% endif %}
EOF
printf 'demo_limit: false\n' >>"$ROLE/defaults/main.yml"
commit "option that leaves a blank line"

# The same option placed where the fragment's last newline stays the same one.
branch option-clean
cat >"$ROLE/templates/listen.j2" <<'EOF'
{% if demo_limit | default(false) %}
    limit_req zone=demo;
{% endif %}
    listen {{ demo_port }};
EOF
printf 'demo_limit: false\n' >>"$ROLE/defaults/main.yml"
commit "the same option, off by default and leaving no trace"

branch gate-not-vm
sed -i "s|^    root |{% if deployment_type \| default('vm') != 'vm' %}\n    access_log /dev/stdout;\n{% endif %}\n    root |" "$ROLE/templates/site.conf.j2"
commit "container-only line gated as 'not a VM'"

branch gate-container
sed -i "s|^    root |{% if deployment_type \| default('vm') == 'container' %}\n    access_log /dev/stdout;\n{% endif %}\n    root |" "$ROLE/templates/site.conf.j2"
commit "container-only line gated as 'container'"

# deployment_type compared bare: an inventory that never set it stops rendering.
branch gate-bare
sed -i "s|^    root |{% if deployment_type == 'container' %}\n    access_log /dev/stdout;\n{% endif %}\n    root |" "$ROLE/templates/site.conf.j2"
commit "container-only line that assumes deployment_type is set"

branch when-not-vm
sed -i "s|== 'swarm'|!= 'vm'|" "$ROLE/tasks/main.yml"
commit "task condition widened to 'not a VM'"

branch when-list
sed -i "s|== 'swarm'|in ['swarm', 'container']|" "$ROLE/tasks/main.yml"
commit "task condition widened to container only"

branch task-added
cat >>"$ROLE/tasks/main.yml" <<'EOF'

- name: Remove the old site
  ansible.builtin.file:
    path: /etc/demo/old.conf
    state: absent
EOF
commit "a new task"

branch default-changed
sed -i 's|^demo_port: 80|demo_port: 8080|' "$ROLE/defaults/main.yml"
commit "a default every deployment reads"

branch behind-ssl
sed -i 's|/etc/ssl/demo.pem|/etc/ssl/private/demo.pem|' "$ROLE/templates/site.conf.j2"
commit "a change only deployments with ssl render"

# demo_hsts is true by default: only a case that wins over the role default reaches
# the other side of it.
branch behind-default
sed -i 's|^    add_header Strict.*|&\n{% else %}\n    add_header X-No-HSTS 1;|' "$ROLE/templates/site.conf.j2"
commit "a change only deployments that turned a default off render"

# The template already reads demo_ssl, with a fallback: a default for it is not a new option.
branch default-for-known-name
printf 'demo_ssl: true\n' >>"$ROLE/defaults/main.yml"
commit "a default for a name the templates already read"

# The old condition reads a registered result no render has: nothing can be compared.
branch when-unjudged-base
sed -i "s|^  when: deployment_type.*|  when: demo_probe.stat.exists|" "$ROLE/tasks/main.yml"
commit "a base whose condition needs a registered result"
g checkout -q -b when-unjudged
sed -i "s|^  when: demo_probe.*|  when: demo_probe.stat.exists and demo_probe.stat.size > 0|" "$ROLE/tasks/main.yml"
commit "that condition, narrowed"

branch outside-roles
mkdir -p "$R/ansible"; printf -- '- hosts: all\n  roles: [demo]\n' >"$R/ansible/demo.yml"
commit "a playbook"

branch docs-only
printf 'More words.\n' >>"$R/README.md"
commit "docs"

branch conflict
sed -i 's|^demo_port: 80|demo_port: 81|' "$ROLE/defaults/main.yml"
commit "one side of a conflict"
g checkout -q master; g checkout -q -b newer-base
sed -i 's|^demo_port: 80|demo_port: 82|' "$ROLE/defaults/main.yml"
commit "the other side"
g checkout -q master

# ── run them all at once, then judge ─────────────────────────────────────────
run() {  # name base head [extra args]
  local name=$1 base=$2 head=$3; shift 3
  ( set +e
    "${PYTHON:-python3}" scripts/upstream-render-diff.py --repo "$R" --base "$base" --head "$head" "$@" >"$T/$name.out" 2>&1
    echo $? >"$T/$name.rc" ) &
}
for b in blank-line option-clean gate-not-vm gate-container gate-bare when-not-vm when-list task-added \
         default-changed outside-roles docs-only; do
  run "$b" master "$b"
done
run behind-ssl master behind-ssl
printf 'matrix:\n  demo_ssl: [true, false]\n' >"$T/cases/demo.yml"
run behind-ssl-cases master behind-ssl --cases "$T/cases"
printf 'matrix:\n  demo_hsts: [true, false]\n' >"$T/cases-hsts/demo.yml"
run behind-default master behind-default
run behind-default-cases master behind-default --cases "$T/cases-hsts"
run default-for-known-name master default-for-known-name
run when-unjudged when-unjudged-base when-unjudged
run conflict newer-base conflict
run no-such-ref master no-such-branch
wait

expect() {  # name exit-code what-it-proves [text the output must have]
  local name=$1 want=$2 what=$3 text=${4:-} rc
  rc=$(cat "$T/$name.rc")
  [ "$rc" = "$want" ] || fail "$what: exit $rc, expected $want
$(cat "$T/$name.out")"
  if [ -n "$text" ] && ! grep -qF -- "$text" "$T/$name.out"; then
    fail "$what: the output does not say '$text'
$(cat "$T/$name.out")"
  fi
  pass "$what"
}

expect blank-line 1 "a blank line that arrives through an included fragment is a change" \
  "templates/site.conf.j2: 4 of 4 renders differ"
expect option-clean 0 "an option that is off by default and leaves no trace changes nothing" \
  "RESULT: nothing changes for unset, vm, swarm, k8s"
expect gate-not-vm 1 "a 'not a VM' gate in a template reaches swarm and k8s" \
  "2 of 4 renders differ, first with deployment_type=swarm"
expect gate-container 0 "the same line gated as 'container' reaches nobody"
expect gate-bare 1 "a bare deployment_type breaks the deployments that never set it" \
  "first with deployment_type=unset"
expect when-not-vm 1 "a task condition widened to 'not a VM' now runs on k8s" \
  "deployment_type=k8s: False -> True"
grep -q 'deployment_type=swarm' "$T/when-not-vm.out" && grep -q 'deployment_type=swarm.*->' "$T/when-not-vm.out" \
  && fail "swarm ran that task before and after: it must not be reported
$(cat "$T/when-not-vm.out")"
expect when-list 0 "the same condition widened to container only changes nothing" \
  "condition evaluates the same"
expect task-added 2 "a new task is not something a render can judge: a person reads it" \
  "[READ] ansible/roles/demo/tasks/main.yml"
expect default-changed 1 "a changed default is followed into the templates that did not change" \
  "templates/site.conf.j2: 4 of 4 renders differ"
expect behind-ssl 2 "a change behind an option no case turns on is not passed as harmless" \
  "no case renders what changes at line 6"
expect behind-ssl-cases 1 "with the option in the role's cases the change is seen" \
  "demo_ssl=True"
expect behind-default 2 "a new branch only an existing variable lights is not passed as an option" \
  "what keeps it off is not only a new option"
expect behind-default-cases 1 "a case wins over the role default, so the off side is rendered and seen" \
  "demo_hsts=False"
expect default-for-known-name 1 "a default for a name the templates already read is followed into them" \
  "new defaults for names the tree already reads: demo_ssl"
expect when-unjudged 2 "a condition nothing could evaluate is left to a reader, not called the same" \
  "could not be evaluated in any case"
expect outside-roles 2 "a file outside the roles is left to a reader" "outside the roles"
expect docs-only 0 "a docs-only change changes nothing"
expect conflict 2 "a change that does not merge into the base is not judged" "rebase it first"
rc=$(cat "$T/no-such-ref.rc")
{ [ "$rc" != 0 ] && grep -q 'not a commit' "$T/no-such-ref.out"; } \
  || fail "a ref that does not exist must stop the script, got exit $rc"
pass "a ref that does not exist stops the script instead of comparing nothing"

echo "ALL PASS: upstream render diff"
