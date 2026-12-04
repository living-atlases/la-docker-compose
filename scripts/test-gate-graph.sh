#!/usr/bin/env bash
# scripts/check-gate-graph.py: the cross-host readiness gates never form a cycle and never
# wait for a service the topology does not run.
#   1. the real templates and every topology fixture pass, and the cross-host waits are listed;
#   2. a cycle through a gate (cas waits for biocache-service, which waits for cas) fails and
#      is named;
#   3. a gate file with no entry in GATES fails (nobody said what it waits for);
#   4. a depends_on on a gate no file defines fails;
#   5. a topology whose dependant has no target anywhere fails, naming host and gate.
# ~10 s, no Docker, no hosts (ansible-inventory only).
set -eu
cd "$(dirname "$0")/.."
[ -x .venv-molecule/bin/ansible-inventory ] && PATH="$PWD/.venv-molecule/bin:$PATH"
command -v ansible-inventory >/dev/null || { echo "[SKIP] no ansible-inventory"; exit 0; }

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# 1. the real thing
out=$(python3 scripts/check-gate-graph.py 2>&1) || fail "real templates/topologies: $out"
echo "$out" | grep -q '^no dependency cycle' || fail "no cycle line in: $out"
n=$(echo "$out" | grep -c '(cross-host)' || true)
[ "$n" -gt 0 ] || fail "no cross-host wait listed: the fixtures do spread services over hosts"
for t in inventories/testing/topologies/*/; do
  echo "$out" | grep -q "^$(basename "$t") (" || fail "topology $(basename "$t") not checked"
done
pass "real templates and all $(ls -d inventories/testing/topologies/*/ | wc -l) topology fixtures: no cycle, every gate target placed, $n cross-host waits listed"

# A minimal tree: cas and biocache-service on their own includes, collectory waiting for both.
mk() {  # dir
  local d=$1
  mkdir -p "$d/services" "$d/infrastructure"
  cat >"$d/base.yml.j2" <<'EOF'
include:
{% if 'cas' in services_enabled %}
  - ./services/cas.yml
{% endif %}
{% if 'collectory' in services_enabled %}
  - ./services/collectory.yml
{% endif %}
{% if 'biocache_service' in services_enabled %}
  - ./services/biocache-service.yml
{% endif %}
EOF
  printf 'services:\n  cas:\n    image: x\n' >"$d/services/cas.yml.j2"
  printf 'services:\n  biocache-service:\n    image: x\n' >"$d/services/biocache-service.yml.j2"
  cat >"$d/services/collectory.yml.j2" <<'EOF'
services:
  collectory:
    image: x
    depends_on:
      wait-for-cas:
        condition: service_completed_successfully
      wait-for-biocache-service:
        condition: service_completed_successfully
EOF
  for g in wait-for-cas wait-for-biocache-service wait-for-solr-collection wait-for-branding; do
    printf 'services:\n  %s:\n    image: x\n' "$g" >"$d/infrastructure/$g.yml.j2"
  done
}
topo() {  # dir, then "host group" pairs
  local d=$1; shift
  mkdir -p "$d/lademo-inventories"
  { echo "[docker_compose]"; for h in h1 h2; do echo "$h.docker_compose ansible_host=$h"; done
    while [ $# -gt 0 ]; do echo "[$2]"; echo "$1.$2 ansible_host=$1"; shift 2; done
  } >"$d/lademo-inventories/lademo-inventory.ini"
}
DESC=roles/la-compose/vars/docker-services-desc.yaml
run() { python3 scripts/check-gate-graph.py --templates "$1" --services-desc "$DESC" --topology "$2" 2>&1; }

mk "$T/ok"; topo "$T/topo-ok" h1 collectory h2 cas-servers h2 biocache-service-clusterdb
out=$(run "$T/ok" "$T/topo-ok") || fail "minimal tree should pass: $out"
echo "$out" | grep -q 'collectory .* h1 .* wait-for-cas .* cas@h2 *(cross-host)' || fail "cross-host wait not listed: $out"
pass "minimal tree: collectory on h1 waits for cas on h2, listed as cross-host"

# 2. cycle: cas (target of wait-for-cas) waits for biocache-service, which waits for cas
mk "$T/cyc"
printf 'services:\n  cas:\n    image: x\n    depends_on:\n      wait-for-biocache-service:\n        condition: service_completed_successfully\n' >"$T/cyc/services/cas.yml.j2"
printf 'services:\n  biocache-service:\n    image: x\n    depends_on:\n      wait-for-cas:\n        condition: service_completed_successfully\n' >"$T/cyc/services/biocache-service.yml.j2"
if out=$(run "$T/cyc" "$T/topo-ok"); then fail "a cycle through two gates passed: $out"; fi
echo "$out" | grep -q 'dependency cycle: .*wait-for-cas.*cas' || fail "cycle not named: $out"
pass "a cycle through the gates fails and is named: $(echo "$out" | grep -o 'dependency cycle: .*')"

# 3. a new gate nobody mapped
mk "$T/newgate"; printf 'services:\n  wait-for-x:\n    image: x\n' >"$T/newgate/infrastructure/wait-for-x.yml.j2"
if out=$(run "$T/newgate" "$T/topo-ok"); then fail "an unmapped gate passed"; fi
echo "$out" | grep -q 'gate wait-for-x has no entry' || fail "unmapped gate not named: $out"
pass "a gate with no entry in GATES fails"

# 4. a dependency on a gate that does not exist
mk "$T/nogate"; sed -i 's/wait-for-cas:/wait-for-nothing:/' "$T/nogate/services/collectory.yml.j2"
if out=$(run "$T/nogate" "$T/topo-ok"); then fail "a dependency on an undefined gate passed"; fi
echo "$out" | grep -q 'depends on wait-for-nothing' || fail "undefined gate not named: $out"
pass "a depends_on on an undefined gate fails"

# 5. the topology runs no cas at all
topo "$T/topo-nocas" h1 collectory h2 biocache-service-clusterdb
if out=$(run "$T/ok" "$T/topo-nocas"); then fail "a gate with no target in the topology passed: $out"; fi
echo "$out" | grep -q 'collectory on h1 waits on wait-for-cas, but no host runs cas' || fail "missing target not named: $out"
pass "a gate whose target no host runs fails, naming the host and the gate"

echo "ALL PASS: gate graph"
