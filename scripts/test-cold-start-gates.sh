#!/usr/bin/env bash
# A cold start must not depend on the health gate restarting services whose dependency is
# known (#21).
#
# Build #563 (default 3-host topology, clean machine) needed converge restarts for seven
# containers, and in every one the cause was a dependency that was not serving yet when the
# service booted and cached its absence:
#
#   biocache-service   "Collection not found: biocache": init-solr created the collection
#                      AFTER `compose up`, ten minutes after the Solr gate had given up.
#   collectory,        HTTP 502 on <biocache_service_url>/facets/i18n.properties at boot,
#   bie-hub(-testhub)  then a g:message / applyLayout NPE on every page: biocache-service
#                      was down (see above).
#   data-quality,      HTTP 502 on the OIDC discovery URL at boot, then pac4j's
#   spatial-hub,       "opMetadataResolver is null" forever: CAS was still booting (on
#   logger-service     another host for the first two, on the same one for logger).
#
# `depends_on` cannot reach another host, so each of these waits on a gate: a one-shot curl
# poll of the URL the service itself fetches, bounded, always exit 0 (as wait-for-branding).
# And the Solr collections are created before the main `compose up`, because `up` blocks on
# the gates and Ansible runs no later task on any host until every host's `up` returns: a
# gate that waits for something a post-up task creates can only time out.
#
# Asserted, all without Docker or hosts (~15 s):
#   1. main.yml runs init-solr before "Start Docker Compose services", and init-solr starts
#      Solr itself before waiting for it;
#   2. each dependant's template emits its gate dependency, and base.yml.j2 includes the
#      gate on every host that renders such a dependant (rendered, per services_enabled);
#   3. each gate, rendered, polls the URL its dependants are configured with, and its poll
#      script, run for real against a local HTTP server, exits 0 on HTTP 200 and also exits
#      0 (naming what it waited for) when it gives up.
set -u
cd "$(dirname "$0")/.."
ANSIBLE="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}ansible-playbook"
[ -x .venv-molecule/bin/ansible-playbook ] && [ -z "${VENV_MOLECULE:-}" ] && ANSIBLE=.venv-molecule/bin/ansible-playbook
command -v "$ANSIBLE" >/dev/null || ANSIBLE=ansible-playbook
T=$(mktemp -d)
SRV_PID=""
trap '[ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null; rm -rf "$T"' EXIT
fail=0
pass() { printf '[PASS] %s\n' "$*"; }
bad()  { printf '[FAIL] %s\n' "$*" >&2; fail=1; }

TPL=roles/la-compose/templates/docker-compose
MAIN=roles/la-compose/tasks/main.yml
INIT_SOLR=roles/la-compose/tasks/init-solr.yml

# ------------------------------------------------------------ 1. Solr before the main up
python3 - "$MAIN" "$INIT_SOLR" <<'PY' || fail=1
import re, sys
main, init_solr = (open(p).read().splitlines() for p in sys.argv[1:3])
def first(lines, pat):
    for i, ln in enumerate(lines):
        if re.search(pat, ln):
            return i
    return None
inc = first(main, r"include_tasks:\s*init-solr\.yml")
up = first(main, r"- name:\s*Start Docker Compose services\s*$")
rc = 0
if inc is None or up is None:
    print("[FAIL] cannot find the init-solr include or the main 'Start Docker Compose services'"
          " task in main.yml: the check is broken", file=sys.stderr); sys.exit(1)
if inc < up:
    print("[PASS] init-solr runs before the main `compose up` (line %d < %d)" % (inc + 1, up + 1))
else:
    print("[FAIL] init-solr runs AFTER the main `compose up` (line %d > %d): `up` blocks on"
          " wait-for-solr-collection, and no post-up task runs until every host's `up`"
          " returns, so on a clean machine biocache-service always boots without its"
          " collection" % (inc + 1, up + 1), file=sys.stderr); rc = 1
start = first(init_solr, r"docker compose up -d.*\bsolr\b")
wait = first(init_solr, r"Wait for la_solr to be healthy")
if start is not None and wait is not None and start < wait:
    print("[PASS] init-solr starts Solr (compose up -d ... solr) before waiting for it")
else:
    print("[FAIL] init-solr does not start Solr before waiting for it: run before the main"
          " `up`, it would find no la_solr container and skip", file=sys.stderr); rc = 1
sys.exit(rc)
PY

# ------------------------------------------------- 2a. templates emit the dependency
# gate | template | how the dependency must be emitted ("always" or the Jinja guard text)
python3 - "$TPL/services" <<'PY' || fail=1
import re, sys, pathlib
d = pathlib.Path(sys.argv[1])
WANT = [
    ("wait-for-cas", "data-quality-filter-service.yml.j2"),
    ("wait-for-cas", "spatial-hub.yml.j2"),
    ("wait-for-cas", "collectory.yml.j2"),
    ("wait-for-cas", "logger-service.yml.j2"),
    ("wait-for-biocache-service", "collectory.yml.j2"),
    ("wait-for-biocache-service", "bie-hub.yml.j2"),
    ("wait-for-biocache-service", "biocache-hub.yml.j2"),
]
rc = 0
for gate, name in WANT:
    text = (d / name).read_text()
    m = re.search(r"^\s+%s:\s*\n\s+condition:\s*service_completed_successfully" % re.escape(gate),
                  text, re.M)
    if m:
        print("[PASS] %s waits on %s" % (name, gate))
    else:
        print("[FAIL] %s has no 'depends_on: %s: condition: service_completed_successfully':"
              " it boots before its dependency serves and caches the failure" % (name, gate),
              file=sys.stderr)
        rc = 1
sys.exit(rc)
PY

# ------------------------------- 2b. base.yml.j2 includes the gate wherever it is needed
cat > "$T/render.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  connection: local
  vars:
    i18n: {enabled: false, strategy: none, volume: {source: none}}
    deployment_type: docker
    # -e k=v gives strings; ansible-core 2.19+ no longer turns them into lists.
    hub_instances: "{{ hubs | from_json }}"
    physical_server_groups: []
    services_enabled: "{{ senabled | from_json }}"
    spatial_skin_active: false
    docker_mail_development_mode: false
    enable_mysql: false
    enable_postgres: false
    enable_mongo: false
  tasks:
    - ansible.builtin.template:
        src: "{{ tpl }}"
        dest: "{{ out }}"
        mode: "0644"
EOF

render_base() {  # label, services_enabled json, hub_instances json, expected gates (space sep), unexpected gates
  local label="$1" senabled="$2" hubs="$3" want="$4" nowant="$5" out="$T/base.yml" g
  rm -f "$out"
  if ! "$ANSIBLE" -i localhost, "$T/render.yml" -e "tpl=$PWD/$TPL/base.yml.j2" -e "out=$out" \
       -e "senabled=$senabled" -e "hubs=$hubs" >"$T/log" 2>&1; then
    bad "$label: base.yml.j2 did not render: $(tail -3 "$T/log")"; return
  fi
  grep -q '^include:' "$out" || { bad "$label: rendered base.yml has no include block"; return; }
  for g in $want; do
    if grep -qE "^[[:space:]]+- \./infrastructure/$g\.yml[[:space:]]*$" "$out"; then
      pass "$label: includes $g"
    else
      bad "$label: does NOT include $g, but a service on this host depends on it: every compose command there fails with 'depends on undefined service'"
    fi
  done
  for g in $nowant; do
    if grep -qE "^[[:space:]]+- \./infrastructure/$g\.yml[[:space:]]*$" "$out"; then
      bad "$label: includes $g although nothing on this host depends on it"
    else
      pass "$label: leaves $g out"
    fi
  done
}

HUB_SPECIES='[{"is_portal":true,"suffix":"","pkg":"","use_species":false,"use_records":false,"use_regions":false,"use_branding":false,"has_branding":true},{"is_portal":false,"suffix":"-testhub","pkg":"testhub","use_species":true,"use_records":false,"use_regions":false,"use_branding":false,"has_branding":true}]'
render_base "data-quality host"            '["dataQuality"]'          '[]' "wait-for-cas" "wait-for-biocache-service"
render_base "spatial-hub host"             '["spatial"]'              '[]' "wait-for-cas" "wait-for-biocache-service"
render_base "collectory host without cas"  '["collectory"]'           '[]' "wait-for-cas wait-for-biocache-service" ""
render_base "collectory host with cas"     '["collectory","cas"]'     '[]' "wait-for-biocache-service" "wait-for-cas"
render_base "logger host without cas"      '["logger"]'               '[]' "wait-for-cas" "wait-for-biocache-service"
render_base "logger host with cas"         '["logger","cas"]'         '[]' "" "wait-for-cas"
render_base "bie-hub host"                 '["ala_bie"]'              '[]' "wait-for-biocache-service" "wait-for-cas"
render_base "host with only a hub bie-hub" '["alerts"]'               "$HUB_SPECIES" "wait-for-biocache-service" "wait-for-cas"
HUB_RECORDS='[{"is_portal":true,"suffix":"","pkg":"","use_species":false,"use_records":false,"use_regions":false,"use_branding":false,"has_branding":true},{"is_portal":false,"suffix":"-testhub","pkg":"testhub","use_species":false,"use_records":true,"use_regions":false,"use_branding":false,"has_branding":true}]'
render_base "biocache-hub host"            '["ala_hub"]'              '[]' "wait-for-biocache-service" "wait-for-cas"
render_base "host with only a hub records" '["alerts"]'               "$HUB_RECORDS" "wait-for-biocache-service" "wait-for-cas"
render_base "host with none of them"       '["alerts","doi"]'         '[]' "" "wait-for-cas wait-for-biocache-service"

# ----------------------------------------------------- 2c. every include is generated
for g in wait-for-cas wait-for-biocache-service; do
  if grep -qE "dest:.*infrastructure/$g\.yml" roles/la-compose/tasks/generate-compose.yml; then
    pass "generate-compose.yml writes infrastructure/$g.yml"
  else
    bad "nothing writes infrastructure/$g.yml: base.yml.j2's include would kill every compose command on the host (#348)"
  fi
done

# --------------------------------------------------- 3. the gates, rendered and run
cat > "$T/gate.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  connection: local
  vars:
    docker_network: internal
    server_tz: UTC
  tasks:
    - ansible.builtin.template:
        src: "{{ tpl }}"
        dest: "{{ out }}"
        mode: "0644"
EOF

# A local server: /ok answers 200, anything else 503.
cat > "$T/srv.py" <<'EOF'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path.startswith("/ok") else 503)
        self.end_headers()
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
python3 "$T/srv.py" >"$T/port" &
SRV_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/port" ] && break; sleep 0.3; done
PORT=$(cat "$T/port")

check_gate() {  # gate name, extra vars json, expected URL
  local gate="$1" vars="$2" url="$3" out="$T/$1.yml"
  if [ ! -f "$TPL/infrastructure/$gate.yml.j2" ]; then
    bad "$gate: no template $TPL/infrastructure/$gate.yml.j2"; return
  fi
  if ! "$ANSIBLE" -i localhost, "$T/gate.yml" -e "tpl=$PWD/$TPL/infrastructure/$gate.yml.j2" \
       -e "out=$out" -e "$vars" >"$T/log" 2>&1; then
    bad "$gate: did not render: $(tail -3 "$T/log")"; return
  fi
  python3 - "$out" "$gate" "$url" "$T/$gate.sh" <<'PY' || { fail=1; return; }
import sys, yaml
out, gate, url, script = sys.argv[1:5]
svc = (yaml.safe_load(open(out)) or {}).get("services", {}).get(gate)
if not svc:
    print("[FAIL] %s: the rendered file defines no service '%s'" % (gate, gate), file=sys.stderr); sys.exit(1)
env = svc.get("environment", {})
rc = 0
if env.get("GATE_URL") != url:
    print("[FAIL] %s polls %r, its dependants fetch %r" % (gate, env.get("GATE_URL"), url), file=sys.stderr); rc = 1
else:
    print("[PASS] %s polls %s" % (gate, url))
if str(svc.get("restart")) != "no":
    print("[FAIL] %s: restart must be \"no\" (a one-shot)" % gate, file=sys.stderr); rc = 1
# What compose would hand to `sh -c`: `$$` is compose's escape for a literal `$`.
open(script, "w").write(svc["command"][0].replace("$$", "$"))
sys.exit(rc)
PY
  local o rc
  o=$(GATE_URL="http://127.0.0.1:$PORT/ok" GATE_LIMIT=3 GATE_SLEEP=0 timeout 30 sh "$T/$gate.sh" 2>&1); rc=$?
  if [ "$rc" = 0 ] && printf '%s' "$o" | grep -q "ready"; then
    pass "$gate: exits 0 as soon as the URL answers 200"
  else
    bad "$gate: against a URL that answers 200: rc=$rc, output: $o"
  fi
  o=$(GATE_URL="http://127.0.0.1:$PORT/down" GATE_LIMIT=3 GATE_SLEEP=0 timeout 30 sh "$T/$gate.sh" 2>&1); rc=$?
  if [ "$rc" = 0 ] && printf '%s' "$o" | grep -qi "giving up" && printf '%s' "$o" | grep -q "/down"; then
    pass "$gate: gives up with exit 0 and names the URL it waited for"
  else
    bad "$gate: against a URL that never answers 200: rc=$rc (want 0, naming the URL), output: $o"
  fi
}

check_gate wait-for-cas \
  '{"oidc_discoveryUri":"https://auth.example.org/cas/oidc/.well-known","discoveryUri":"https://auth.example.org/cas/oidc/.well-known"}' \
  "https://auth.example.org/cas/oidc/.well-known"
check_gate wait-for-cas '{"auth_base_url":"https://auth.example.org"}' \
  "https://auth.example.org/cas/oidc/.well-known"
check_gate wait-for-biocache-service '{"biocache_service_url":"https://records-ws.example.org"}' \
  "https://records-ws.example.org/facets/i18n.properties"

exit "$fail"
