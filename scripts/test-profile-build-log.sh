#!/usr/bin/env bash
# scripts/profile-build-log.py reads a Jenkins console log and prints, per phase (deploy,
# and redeploy when TEST_REDEPLOY ran), the playbook wall time and the slowest tasks.
# A small log with known timestamps pins: a task lasts from its header to the next header
# (or PLAY RECAP), repeated headers add up, the ANSI colour and the timestamper prefix are
# stripped, the redeploy marker splits the phases (`+ ...` shell trace lines that carry
# the marker or the playbook-start line do not), --by-role groups by the part before
# ' : ', and .gz logs read the same as plain ones.
set -euo pipefail
cd "$(dirname "$0")/.."

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/build.log" <<'EOF'
[2026-12-01T10:00:00.000Z] + echo 'Running playbook against docker_compose'
[2026-12-01T10:00:00.000Z] Running playbook against docker_compose
[2026-12-01T10:00:00.000Z] + grep -q '[redeploy-test] Re-running' stage.sh
[2026-12-01T10:00:00.000Z] [0;32mTASK [la-compose : Pull images] ***[0m
[2026-12-01T10:06:00.000Z] TASK [la-compose : Render compose] ***
[2026-12-01T10:07:00.000Z] TASK [la-compose : Pull images] ***
[2026-12-01T10:10:00.000Z] RUNNING HANDLER [nginx : reload nginx] ***
[2026-12-01T10:11:00.000Z] PLAY RECAP *********
[2026-12-01T10:20:00.000Z] + echo '[redeploy-test] Re-running the playbooks'
[2026-12-01T10:25:00.000Z] + echo 'Running playbook against docker_compose'
[2026-12-01T10:30:00.000Z] [redeploy-test] Re-running the playbooks
[2026-12-01T10:30:00.000Z] TASK [Gathering Facts] ***
[2026-12-01T10:32:00.000Z] TASK [la-compose : Pull images] ***
[2026-12-01T10:33:00.000Z] PLAY RECAP *********
EOF
# The colour codes are real escape bytes in a console log.
sed -i 's/\[0;32m/\x1b[0;32m/; s/\[0m$/\x1b[0m/' "$tmp/build.log"
gzip -c "$tmp/build.log" >"$tmp/build.log.gz"

out=$(python3 scripts/profile-build-log.py "$tmp/build.log")
expected='== deploy: playbook 11.0 min, 4 task headers
    9.0  la-compose : Pull images
    1.0  la-compose : Render compose
    1.0  nginx : reload nginx
== redeploy: playbook 3.0 min, 2 task headers
    2.0  Gathering Facts
    1.0  la-compose : Pull images'
[ "$out" = "$expected" ] || fail "per-phase report differs:
--- expected
$expected
--- got
$out"
pass "deploy and redeploy split at the marker, repeated tasks add up, wall time from start to PLAY RECAP"

gz=$(python3 scripts/profile-build-log.py "$tmp/build.log.gz")
[ "$gz" = "$out" ] || fail ".gz log gives a different report"
pass ".gz log reads the same as the plain one"

top=$(python3 scripts/profile-build-log.py --top 1 "$tmp/build.log")
[ "$(printf '%s\n' "$top" | grep -c '^ ')" = 2 ] || fail "--top 1 should keep one task per phase:
$top"
pass "--top limits the tasks listed per phase"

roles=$(python3 scripts/profile-build-log.py --by-role "$tmp/build.log")
printf '%s\n' "$roles" | grep -qE '^ +3 +10\.0  la-compose$' || fail "--by-role la-compose row missing:
$roles"
printf '%s\n' "$roles" | grep -qE '^ +1 +2\.0  \(play\)$' || fail "--by-role (play) row missing:
$roles"
pass "--by-role groups task headers and minutes by role"
