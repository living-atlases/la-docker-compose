#!/bin/bash
#
# host-compose-valid.sh
#
# 'Validate Deployment' on one host (#42): the generated docker-compose.yml exists and
# `docker compose config` accepts it. Runs ON the host (scripts/ci/on-host.sh).
#
#   LA_CI_DATA_DIR   default /data
set -eu

f="${LA_CI_DATA_DIR:-/data}/docker-compose/docker-compose.yml"
h=$(hostname)
test -f "$f" || { echo "ERROR: docker-compose.yml not found on $h"; exit 1; }
docker compose -f "$f" config >/dev/null </dev/null || { echo "ERROR: docker-compose.yml invalid on $h"; exit 1; }
echo "✓ docker-compose.yml valid on $h"
