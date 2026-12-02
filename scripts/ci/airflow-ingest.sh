#!/bin/bash
#
# airflow-ingest.sh HOST MEDIUM
#
# The 'Airflow Ingest E2E' on the host that runs la_airflow (#42): copy the harness
# (scripts/e2e-airflow-ingest.sh with its lib, the medium-dataset fetcher and the fixture
# DwCA) to HOST, then run it there through scripts/ci/host-airflow-ingest.sh. MEDIUM true
# ingests the real ~2k-record dataset, falling back to the 8-record fixture when the
# download fails. Always --blocking: the exit status is the truth, and E2E_BLOCKING in the
# Jenkinsfile decides what a failure does to the build (#338 read green for months with
# --report-only).
set -eu

host="${1:?usage: $0 HOST true|false}" medium="${2:?usage: $0 HOST true|false}"
REPO="${LA_CI_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
SSH="-o BatchMode=yes -o StrictHostKeyChecking=no"
dir=/tmp/ingest-e2e
# shellcheck disable=SC2086
ssh $SSH "$host" "mkdir -p $dir"
# shellcheck disable=SC2086
scp $SSH "$REPO/scripts/e2e-airflow-ingest.sh" "$REPO/scripts/e2e-airflow-lib.sh" \
    "$REPO/scripts/fetch-medium-dwca.sh" "$host:$dir/"
# shellcheck disable=SC2086
scp $SSH -r "$REPO/e2e/fixtures/dr-test" "$host:$dir/"
bash "$REPO/scripts/ci/on-host.sh" "$host" "$REPO/scripts/ci/host-airflow-ingest.sh" "$medium"
