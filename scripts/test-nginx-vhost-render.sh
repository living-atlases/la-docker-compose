#!/usr/bin/env bash
# run-tests: docker network
# la-compose's nginx_vhost (playbooks/roles/nginx_vhost + roles/la-compose/tasks/
# nginx-vhost-{load,flush}.yml) must leave on disk what ala-install's nginx_vhost leaves:
# the same sites-available files byte for byte, the same sites-enabled links, conf.d
# files, gatus checks, directories and modes, and the same facts behind it.
#
# Runs one sequence of calls through each role into its own directory and diffs the
# trees (vhost_fragments/ and the kept-fragments file are each role's own bookkeeping
# and are left out). The calls cover: fast mode, one hostname shared by several services
# in fragment mode, a websocket path, a sort_label two services share, appname-suffixed
# vhosts, ssl off, CORS, the default vhost in both modes, fragments_to_clear, a re-render,
# a cross-host stub, a root context path and the default nginx_paths. Then a second run
# limited to one call of a shared vhost: ala-install keeps the other services' fragments
# on disk, la-compose's must keep them in its fragments file.
#
# Also checks that Ansible picks this role and not ala-install's from playbooks/.
#
# Both roles write as root (owner: root on their directories). As root it runs as is;
# otherwise in a user namespace (`unshare -r`); where those are not allowed (Ubuntu's
# AppArmor default, the Jenkins host) inside a python container with the repo's pinned
# ansible-core. ~3 min; needs ala-install checked out.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD

if [ -n "${NGV_IN_CONTAINER:-}" ]; then
  PY=$(command -v python3); PLAYBOOK=$(command -v ansible-playbook)
else
  PY=$REPO/.venv-molecule/bin/python3
  PLAYBOOK=$REPO/.venv-molecule/bin/ansible-playbook
  [ -x "$PLAYBOOK" ] || PLAYBOOK=$(command -v ansible-playbook)
  [ -x "$PY" ] || PY=$(command -v python3)
fi
[ -f ala-install/ansible/roles/nginx_vhost/tasks/main.yml ] || { echo "[FAIL] ala-install is not checked out" >&2; exit 1; }

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" = 0 ]; then
  AS_ROOT=()
elif unshare -r true 2>/dev/null; then
  AS_ROOT=(unshare -r)
elif [ -z "${NGV_IN_CONTAINER:-}" ] && docker info >/dev/null 2>&1; then
  core=$(grep -m1 '^ansible-core==' ansible-constraints.txt)
  exec docker run --rm -e NGV_IN_CONTAINER=1 -v "$REPO:$REPO" -w "$REPO" "${NGV_PYTHON_IMAGE:-python:3.12-slim}" \
    sh -c "pip install -q --root-user-action=ignore '$core' >/dev/null && bash scripts/test-nginx-vhost-render.sh"
else
  echo "[SKIP] not root, no user namespaces (unshare -r) and no docker"; exit 0
fi

# The file modes the roles leave without a mode: argument follow the umask; use a deploy's.
umask 022
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# become in a user namespace: run the command as is
cat >"$T/fakesudo" <<'EOF'
#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in -u) shift 2 ;; -*) shift ;; *) break ;; esac; done
exec "$@"
EOF
chmod +x "$T/fakesudo"

cat >"$T/inventory.ini" <<EOF
[gatus]
localhost

[all:vars]
ansible_connection=local
ansible_python_interpreter=$PY
ansible_become_exe=$T/fakesudo
EOF

"$PY" - "$T" "$REPO" <<'PY'
import json, sys, yaml
T, REPO = sys.argv[1:3]
ALA = f"{REPO}/ala-install/ansible/roles/nginx_vhost"
SHADOW = f"{REPO}/playbooks/roles/nginx_vhost"

common = {
    'ssl': True, 'force_https': True,
    'ssl_certificate_server_dir': '/etc/ssl/l-a', 'ssl_cert_file': 'fullchain.pem', 'ssl_key_file': 'privkey.pem',
    'use_gatus': True, 'skip_handlers': True, 'deployment_type': 'container',
    'nginx_vhost_fragments_to_clear_no_warning': True, 'nginx_include_prefix': '/etc/nginx/conf.d',
    'nginx_listen_ipv6': False, 'nginx_default_vhost_required': False,
}

def p(path, **kw):
    d = {'path': path, 'is_proxy': True, 'proxy_pass': 'http://la_app:8080' + path}
    d.update(kw)
    return d

calls = [
    # fast mode, default nginx_paths from context_path
    dict(appname='collectory', hostname='collections.example.org', context_path='/collectory',
         nginx_upstream_host='la_collectory', nginx_vhost_fast_mode=True),
    # one hostname, three services, fragment mode; a websocket path
    dict(appname='cas', hostname='auth.example.org', context_path='/cas', nginx_vhost_fast_mode=False,
         nginx_paths=[p('/cas', sort_label='cas'), p('/cas/status')]),
    dict(appname='userdetails', hostname='auth.example.org', context_path='/userdetails', nginx_vhost_fast_mode=False,
         nginx_paths=[p('/userdetails'), p('/userdetails/ws', is_websocket=True, sort_label='ws')]),
    # shares sort_label 'cas' with the first: the role drops cas's /cas fragments
    dict(appname='apikey', hostname='auth.example.org', context_path='/apikey', nginx_vhost_fast_mode=False,
         nginx_paths=[p('/apikey', sort_label='cas')]),
    # appname-suffixed vhosts on one hostname, CORS on one of them
    dict(appname='biocache-hub', hostname='records.example.org', context_path='/', nginx_vhost_fast_mode=False,
         vhost_with_appname_conf=True, nginx_paths=[p('/')],
         nginx_cors_origin_regexp='^https?://(.*\\.)?example\\.org$'),
    dict(appname='biocache-service', hostname='records.example.org', context_path='/ws', nginx_vhost_fast_mode=False,
         vhost_with_appname_conf=True, nginx_paths=[p('/ws')]),
    # ssl off, then the default vhost in fragment and in fast mode
    dict(appname='plain', hostname='plain.example.org', context_path='/', nginx_vhost_fast_mode=False, ssl=False,
         nginx_default_vhost_required=True, nginx_paths=[p('/'), p('~ ^/static/', is_proxy=False, alias='/srv/static/')]),
    dict(appname='images', hostname='images.example.org', context_path='/', nginx_vhost_fast_mode=True,
         nginx_default_vhost_required=True, webserver_extra_servernames=['img.example.org']),
    # fragments_to_clear, then render the cleared vhost again
    dict(appname='plain2', hostname='plain.example.org', context_path='/x', nginx_vhost_fast_mode=False, ssl=False,
         nginx_vhost_fragments_to_clear=['plain.example.org'], nginx_paths=[p('/x')]),
    # the same call again: its own fragments are replaced, not duplicated
    dict(appname='cas', hostname='auth.example.org', context_path='/cas', nginx_vhost_fast_mode=False,
         nginx_paths=[p('/cas', sort_label='cas'), p('/cas/status')]),
    # a cross-host stub (register-shared-vhost-stubs.yml)
    dict(appname='hub.example.org-remote', hostname='hub.example.org', context_path='/', vhost_required=True,
         nginx_vhost_fast_mode=False, vhost_with_appname_conf=False, use_gatus=False,
         nginx_paths=[{'path': '/regions', 'is_proxy': True, 'static_upstream': True,
                       'proxy_hostname': 'hub.example.org', 'proxy_pass': 'http://10.0.0.2:8080/regions'}]),
    # root context path, no nginx_paths
    dict(appname='branding', hostname='example.org', context_path='', nginx_vhost_fast_mode=True),
    dict(appname='spatial', hostname='spatial.example.org', context_path='/', nginx_vhost_fast_mode=False,
         nginx_paths=[p('/', sort_label='9'), p('/geoserver', sort_label='1')]),
]

later = [calls[2]]  # the partial run: only userdetails' call of the shared auth vhost

facts = ['ssl', 'force_https', 'context_path', 'nginx_paths', 'vfragments_suffix', 'vhost_required',
         'webserver_extra_servernames', 'ala_default_vhost', 'aws_elb_healthcheck_default',
         'copy_https_certs_from_local']

def play(role, seq, out, shadow, full):
    v = dict(common, nginx_conf_dir=f'{out}/nginx', gatus_config_dir=f'{out}/gatus',
             nginx_root=f'{out}/srv/{{{{ hostname }}}}/www/',
             nginx_vhost_fragments_file=f'{out}/nginx/.vhost-fragments.json',
             nginx_full_vhost_run=full)
    tasks = [{'ansible.builtin.file': {'path': f'{out}/{d}', 'state': 'directory', 'mode': '0755'}}
             for d in ('nginx/conf.d', 'nginx/sites-enabled', 'gatus')]
    if shadow:
        tasks.append({'ansible.builtin.include_tasks': f'{REPO}/roles/la-compose/tasks/nginx-vhost-load.yml'})
    for c in seq:
        tasks.append({'name': f"call {c['appname']}", 'ansible.builtin.include_role': {'name': role, 'apply': {'become': True}},
                      'vars': c})
    if shadow:
        tasks.append({'ansible.builtin.include_tasks': f'{REPO}/roles/la-compose/tasks/nginx-vhost-flush.yml'})
    tasks.append({'ansible.builtin.copy': {
        'dest': f'{out}/facts.json',
        'content': '{{ {' + ', '.join(f"'{f}': {f} | default('UNDEFINED')" for f in facts) + '} | to_nice_json }}'}})
    return [{'hosts': 'localhost', 'gather_facts': True, 'vars': v, 'tasks': tasks}]

# Both render into the same directory (its path ends up in the files), one after the other.
for name, role, shadow in (('real', ALA, False), ('shadow', SHADOW, True)):
    out = f'{T}/work'
    yaml.safe_dump(play(role, calls, out, shadow, True), open(f'{T}/{name}-1.yml', 'w'), sort_keys=False)
    yaml.safe_dump(play(role, later, out, shadow, False), open(f'{T}/{name}-2.yml', 'w'), sort_keys=False)
PY

run() { # run <playbook>
  ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_NOCOLOR=1 ANSIBLE_ROLES_PATH="$REPO/ala-install/ansible/roles:$REPO/roles" \
    "${AS_ROOT[@]}" "$PLAYBOOK" -i "$T/inventory.ini" "$1" >"$1.log" 2>&1 || { tail -40 "$1.log" >&2; fail "$(basename "$1") failed"; }
}

listing() { # listing <tree>: every path with its type, mode and link target
  (cd "$1" && find . -path ./nginx/vhost_fragments -prune -o -name .vhost-fragments.json -prune -o -name 'facts.json' -prune \
    -o -printf '%p %y %m %l\n' | sort)
}

compare() { # compare <stage>
  diff -r --no-dereference -x vhost_fragments -x .vhost-fragments.json "$T/real" "$T/shadow" >"$T/diff" 2>&1 ||
    { head -60 "$T/diff" >&2; fail "$1: the trees differ"; }
  diff <(listing "$T/real") <(listing "$T/shadow") >"$T/diff" ||
    { cat "$T/diff" >&2; fail "$1: types, modes or links differ"; }
}

for name in real shadow; do run "$T/$name-1.yml"; mv "$T/work" "$T/$name"; done
compare "full run"
n=$(find "$T/real/nginx/sites-available" -type f | wc -l)
[ "$n" -ge 8 ] || fail "only $n vhosts rendered: the calls did not run"
grep -q 'map $http_upgrade' "$T/shadow/nginx/sites-available/auth.example.org.conf" || fail "websocket map missing"
pass "full run: $n vhosts, conf.d, links and gatus checks identical to ala-install's nginx_vhost"
diff "$T/real/facts.json" "$T/shadow/facts.json" || fail "the facts left behind differ"
pass "full run: the facts left behind are identical"

for name in real shadow; do mv "$T/$name" "$T/work"; run "$T/$name-2.yml"; mv "$T/work" "$T/$name"; done
compare "run limited to one call"
grep -q 'location /cas/status' "$T/shadow/nginx/sites-available/auth.example.org.conf" ||
  fail "the limited run lost the other services' locations of the shared vhost"
pass "run limited to one call of a shared vhost: identical, the other services' locations kept"

# The role that plays from playbooks/ get is this one, not ala-install's (same ROLES_PATH
# order as ansiblew and the Jenkinsfile: ala-install first).
which="$REPO/playbooks/.test-which-nginx-vhost.yml"
trap 'rm -rf "$T" "$which"' EXIT
printf -- '- hosts: localhost\n  gather_facts: false\n  tasks:\n    - ansible.builtin.import_role:\n        name: nginx_vhost\n' >"$which"
ANSIBLE_ROLES_PATH="$REPO/ala-install/ansible/roles:$REPO/roles" ANSIBLE_NOCOLOR=1 \
  "$PLAYBOOK" -i localhost, --list-tasks "$which" >"$T/which.log" 2>&1 || { tail -20 "$T/which.log" >&2; fail "listing the role's tasks failed"; }
grep -q "nginx_vhost : render the vhost into the pending nginx files" "$T/which.log" ||
  { cat "$T/which.log" >&2; fail "plays from playbooks/ do not get playbooks/roles/nginx_vhost"; }
pass "plays from playbooks/ get playbooks/roles/nginx_vhost, ahead of ANSIBLE_ROLES_PATH"
