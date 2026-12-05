#!/bin/bash
#
# host-redeploy-probe.sh start|finish
#
# The host half of the hot redeploy test (#42): what is observed on each host before and
# after the playbooks re-run over the live stack. It only observes and reports; the
# verdict is scripts/ci/redeploy-judge.py's, on the agent, so the rules have a test.
#
# start   seeds the canaries (a file in /data outside every compose-managed dir, and a row
#         in a throwaway MySQL schema: no app table is touched, the root password comes
#         from the container's env and never leaves the host), snapshots the running la_*
#         containers (name, id, health, compose config-hash), and starts an availability
#         probe of the local
#         nginx, once a second, in the background.
# finish  stops the probe, snapshots the containers again, checks the canaries, prints
#         the report and removes every trace (files, probe, canary schema).
#
# The report, one record per line, for redeploy-judge.py:
#   before <name> <id> <health> <hash>   health: healthy, unhealthy, starting or none
#   after <name> <id> <hash>
# <hash> is the com.docker.compose.config-hash label (`-` without one): it changes when
# the service's compose definition does, which is a reason to recreate it (#22).
#   probe <HH:MM:SS> OK|SLOW|BLIP|DOWN <curl rc>
#   canary-file present|missing
#   canary-mysql <rows>|absent        absent: no la_mysql on this host
#
# The probe classifies by curl's exit code, not just success: rc 0 is OK (served, even a
# 502: nginx is up), 28 is SLOW (a 5 s timeout: the host is saturated by the redeploy but
# nginx still accepts connections), anything else (7 refused, 35 TLS, 56 reset) is DOWN:
# nginx stopped accepting connections, which a graceful reload never does and a recreate
# does. Except when an immediate retry is served: that is BLIP, one request lost to the
# reload's own race (build #573: curl 16, an HTTP/2 GOAWAY from the old worker, in the same
# second as `nginx -s reload`; the next request was served), counted but not downtime.
# Each sample is timestamped so a DOWN or BLIP can be lined up with the playbook log.
#
# Runs ON the host (scripts/ci/on-host.sh), as a user with sudo.
#   LA_CI_DATA_DIR   default /data      LA_CI_STATE_DIR   default /tmp
set -eu

DATA="${LA_CI_DATA_DIR:-/data}"
S="${LA_CI_STATE_DIR:-/tmp}"
CANARY="$DATA/.redeploy-canary"
running() { sudo docker ps --format '{{.Names}}' | grep -qx "$1"; }
# The running la_* containers: name, id, config-hash; sorted.
snapshot() {
    sudo docker ps --filter "name=la_" --format '{{.Names}} {{.ID}}' | while read -r nm cid; do
        hash=$(sudo docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$nm" 2>/dev/null)
        echo "$nm $cid ${hash:--}"
    done | sort
}

case "${1:-}" in
start)
    echo "==> [redeploy-test] Phase A on $(hostname)"
    date -u +%s | sudo tee "$CANARY" >/dev/null
    if running la_mysql; then
        sudo docker exec la_mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "
          CREATE DATABASE IF NOT EXISTS redeploy_canary;
          CREATE TABLE IF NOT EXISTS redeploy_canary.t (id INT PRIMARY KEY, ts BIGINT);
          REPLACE INTO redeploy_canary.t VALUES (1, UNIX_TIMESTAMP());"' </dev/null
        echo "mysql canary seeded"
    fi
    snapshot | while read -r nm cid hash; do
        h=$(sudo docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$nm" 2>/dev/null || echo none)
        echo "$nm $cid $h $hash"
    done > "$S/redeploy-before.txt"
    wc -l < "$S/redeploy-before.txt" | sed 's/$/ la_* containers running/'
    sudo rm -f "$S/redeploy-probe.stop" "$S/redeploy-probe.log"
    if running la_nginx; then
        STOP="$S/redeploy-probe.stop" nohup bash -c 'while [ ! -f "$STOP" ]; do
            curl -sk -o /dev/null --max-time 5 https://127.0.0.1/; rc=$?
            ts=$(date -u +%H:%M:%S)
            case "$rc" in
                0)  echo "$ts OK 0" ;;
                28) echo "$ts SLOW 28" ;;
                *)  curl -sk -o /dev/null --max-time 5 https://127.0.0.1/; rc2=$?
                    case "$rc2" in
                        0|28) echo "$ts BLIP $rc" ;;
                        *)    echo "$ts DOWN $rc" ;;
                    esac ;;
            esac
            sleep "${LA_CI_PROBE_INTERVAL:-1}"
        done >> "'"$S"'/redeploy-probe.log"' >/dev/null 2>&1 </dev/null &
        echo "nginx probe started"
    fi
    ;;
finish)
    echo "==> [redeploy-test] Phase C on $(hostname)" >&2
    sudo touch "$S/redeploy-probe.stop"; sleep "${LA_CI_PROBE_SETTLE:-2}"
    [ -f "$S/redeploy-probe.log" ] && sed 's/^/probe /' "$S/redeploy-probe.log"
    sed 's/^/before /' "$S/redeploy-before.txt" 2>/dev/null || true
    snapshot | sed 's/^/after /'
    if sudo test -f "$CANARY"; then echo "canary-file present"; else echo "canary-file missing"; fi
    if running la_mysql; then
        n=$(sudo docker exec la_mysql sh -c 'mysql -N -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT COUNT(*) FROM redeploy_canary.t;"' </dev/null 2>/dev/null || echo 0)
        echo "canary-mysql ${n:-0}"
        sudo docker exec la_mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS redeploy_canary;"' </dev/null >/dev/null 2>&1 || true
    else
        echo "canary-mysql absent"
    fi
    sudo rm -f "$CANARY" "$S/redeploy-probe.stop" "$S/redeploy-probe.log" "$S/redeploy-before.txt"
    ;;
*) echo "usage: $0 start|finish" >&2; exit 2 ;;
esac
