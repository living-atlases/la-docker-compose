#!/usr/bin/env bash
# The la-compose templates render the same bytes from the same inputs: no render-time value
# (clock, random, a fresh uuid or password) in what they write.
#
# Two renders of the same inventory (scripts/bundle/render.sh, default-3host, 2026-12-04)
# differed in exactly one file per host, the .env, because its first line carried
# `ansible_date_time.iso8601`. Nothing read that line, but every render then "changed" every
# host's .env, which defeats any comparison of bundles by content: the fast deploy's cache,
# applying by difference, telling a no-op redeploy from a real one (#41).
# ~1 s, no Docker.
set -eu
cd "$(dirname "$0")/.."

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

PAT='ansible_date_time|now\(|\|[[:space:]]*random|lookup\([[:space:]]*.password|to_uuid|uuid\('
check() {  # dir
  grep -rnE "$PAT" "$1" --include='*.j2' || true
}

# The pattern catches what it is meant to catch.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
for s in '{{ ansible_date_time.iso8601 }}' "{{ now(utc=true) }}" '{{ 99 | random }}' \
         "{{ lookup('password', '/dev/null') }}" '{{ x | to_uuid }}'; do
  printf '# %s\n' "$s" >"$T/t.j2"
  [ -n "$(check "$T")" ] || fail "the check misses: $s"
done
pass "the check catches clock, random, uuid and password lookups"

hits=$(check roles/la-compose/templates)
[ -z "$hits" ] || fail "render-time values in la-compose templates (every render would differ):
$hits"
pass "no la-compose template writes a render-time value"
echo "ALL PASS: deterministic render"
