#!/bin/bash
#
# host-running.sh CONTAINER
#
# Exit 0 when CONTAINER is running on this host, 1 otherwise (#42): the e2e stages that
# act on one service (la_airflow, la_bie-index) find the host that runs it this way.
# Runs ON the host (scripts/ci/on-host.sh).
docker inspect -f '{{.State.Running}}' "${1:?usage: $0 CONTAINER}" 2>/dev/null </dev/null | grep -q true
