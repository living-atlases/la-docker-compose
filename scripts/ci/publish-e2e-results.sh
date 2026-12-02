#!/bin/bash
#
# publish-e2e-results.sh E2E_DIR
#
# Copy to E2E_DIR/results-fresh only the JUnit files the current Cypress run wrote: newer
# than E2E_DIR/.run-started (scripts/ci/cypress-smoke.sh). E2E_DIR/results is root-owned
# and outlives a run that failed before Cypress wrote anything, and junit published its
# stale files as this build's (#422/#423) (#42).
set -u

d="${1:?usage: $0 E2E_DIR}"
rm -rf "$d/results-fresh" && mkdir -p "$d/results-fresh"
if [ -f "$d/.run-started" ] && [ -d "$d/results" ]; then
    find "$d/results" -name '*.xml' -newer "$d/.run-started" -exec cp {} "$d/results-fresh/" \;
fi
echo "E2E: publishing $(ls "$d/results-fresh" | wc -l) result file(s) written by this run"
