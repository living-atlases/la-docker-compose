#!/bin/bash
#
# host-airflow-ingest.sh MEDIUM
#
# The host half of the Airflow ingest e2e (#42), after scripts/ci/airflow-ingest.sh copied
# the harness to the ingest dir. MEDIUM true: fetch the medium DwCA and ingest it, at
# least 500 records expected; when the fetch fails (a publisher outage must never red the
# build), say so and ingest the committed fixture instead.
#
#   LA_CI_INGEST_DIR   default /tmp/ingest-e2e
set -eu

D="${LA_CI_INGEST_DIR:-/tmp/ingest-e2e}"
zip=""
if [ "${1:-false}" = true ]; then
    # stdout is the path; stderr stays on the console as diagnostics.
    zip=$(bash "$D/fetch-medium-dwca.sh" </dev/null) || zip=""
    case "$zip" in /*) : ;; *) echo "medium dataset unavailable, falling back to the 8-record fixture"; zip="" ;; esac
fi
if [ -n "$zip" ]; then
    DR_UID=dr-medium DR_NAME="LA E2E Medium Dataset" DWCA_ZIP="$zip" \
      EXPECTED_MIN=500 FIXTURE_DIR="$D/dr-test" TIMEOUT=1800 \
      bash "$D/e2e-airflow-ingest.sh" --blocking </dev/null
else
    FIXTURE_DIR="$D/dr-test" TIMEOUT=1800 bash "$D/e2e-airflow-ingest.sh" --blocking </dev/null
fi
