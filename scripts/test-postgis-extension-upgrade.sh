#!/usr/bin/env bash
# schema-migrations.yml, migration 4: after the postgres image moves to a newer PostGIS
# (16-3.4-alpine -> 16-3.7-alpine), every database's postgis* extensions are updated to the
# image's version with postgis_extensions_upgrade(). This runs the real tasks against a stub
# `docker`:
#   - only the databases with an extension behind the image's version are updated, and a
#     database name with a hyphen (data-quality) reaches psql whole;
#   - with everything current nothing is updated and the play reports no change;
#   - an extension the image no longer ships (postgis_tiger_geocoder, gone in 3.7) is
#     reported, never dropped;
#   - a host where init-databases did not start la_postgres never calls it.
# ~15 s, no Docker needed. The real images were checked by hand: see the commit message.
set -u
cd "$(dirname "$0")/.."
REPO=$PWD
ANSIBLE="${VENV_MOLECULE:+$VENV_MOLECULE/bin/}ansible-playbook"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
pass() { printf '[PASS] %s\n' "$*"; }
bad()  { printf '[FAIL] %s\n' "$*" >&2; fail=1; }

mkdir "$T/bin"
cat > "$T/bin/docker" <<'EOF'
#!/bin/sh
echo "$*" >> "$DOCKER_LOG"
case "$*" in
  *"FROM pg_database"*) printf '%s\n' $DBS ;;
  *"a.name IS NULL"*)
    db=$(echo "$*" | sed -n 's/.* -d \([^ ]*\) .*/\1/p')
    if [ "$db" = "${UNSHIPPED_DB:-}" ]; then echo "postgis_tiger_geocoder 3.4.3"; fi ;;
  *pg_available_extensions*)
    db=$(echo "$*" | sed -n 's/.* -d \([^ ]*\) .*/\1/p')
    grep "^$db|" "$OUTDATED" | cut -d'|' -f2 ;;
esac
EOF
chmod +x "$T/bin/docker"

cat > "$T/play.yml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    mysql_root_password: fixture
    db_compose_services: {stdout_lines: [postgres]}
    physical_server_groups: []
  tasks:
    - ansible.builtin.include_tasks: $REPO/roles/la-compose/tasks/schema-migrations.yml
EOF

# run <databases> <postgres_consumer_here>; outdated rows come from $T/outdated (db|text)
run() {
  : > "$T/docker.log"
  DOCKER_LOG="$T/docker.log" DBS="$1" OUTDATED="$T/outdated" PATH="$T/bin:$PATH" \
    ANSIBLE_LOCALHOST_WARNING=False "$ANSIBLE" -i localhost, "$T/play.yml" \
    -e ansible_become=false -e "{\"postgres_consumer_here\": $2}" > "$T/ansible.log" 2>&1 \
    || { cat "$T/ansible.log" >&2; bad "the migrations failed"; }
}
updated() { grep "postgis_extensions_upgrade" "$T/docker.log" | sed -n 's/.* -d \([^ ]*\) .*/\1/p' | sort | tr '\n' ' '; }
changed() { sed -n 's/.*changed=\([0-9]*\).*/\1/p' "$T/ansible.log" | head -1; }

cat > "$T/outdated" <<'EOF'
cas|postgis 3.4.3 -> 3.7.0, postgis_tiger_geocoder 3.4.3 -> 3.7.0, postgis_topology 3.4.3 -> 3.7.0
data-quality|postgis 3.4.3 -> 3.7.0
template_postgis|postgis 3.4.3 -> 3.7.0, postgis_topology 3.4.3 -> 3.7.0
EOF
UNSHIPPED_DB=cas run "cas data-quality postgres template1 template_postgis" true
[ "$(updated)" = "cas data-quality template_postgis " ] \
  && pass "only the databases behind the image are updated, hyphenated names whole" \
  || bad "updated '$(updated)', expected cas data-quality template_postgis"
[ "$(changed)" = 1 ] && pass "the update reports a change" || bad "changed=$(changed), expected 1"
grep -qiE "drop|delete" "$T/docker.log" && bad "a migration dropped something" || pass "nothing is dropped"
grep -q "cas keeps postgis_tiger_geocoder 3.4.3" "$T/ansible.log" \
  && pass "an extension the image no longer ships is reported" || bad "postgis_tiger_geocoder not reported"

: > "$T/outdated"
run "cas data-quality postgres template1 template_postgis" true
grep -q "keeps postgis" "$T/ansible.log" && bad "reported a left-behind extension where there is none" \
  || pass "nothing left behind, nothing reported"
[ -z "$(updated)" ] && pass "with everything current nothing is updated" || bad "updated '$(updated)'"
[ "$(changed)" = 0 ] && pass "a redeploy reports no change" || bad "changed=$(changed), expected 0"

echo "cas|postgis 3.4.3 -> 3.7.0" > "$T/outdated"
run "cas" false
grep -q la_postgres "$T/docker.log" && bad "la_postgres was called where it was not started" \
  || pass "a host without la_postgres is left alone"

exit $fail
