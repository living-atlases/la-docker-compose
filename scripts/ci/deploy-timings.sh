#!/bin/bash
#
# deploy-timings.sh FILE
#
# One line for the build's description from the deploy-timings.txt scripts/ci/run-playbook.sh
# writes (#22): how long the deploy and the hot redeploy took, e.g.
#   cold deploy 74m12s, hot redeploy 3m10s
# "cold" when CLEAN_MACHINE wiped the hosts first, "deploy over kept data" otherwise; a run
# that failed says so. Prints nothing when there is no file.
set -u

f="${1:?usage: $0 FILE}"
[ -f "$f" ] || exit 0
parts=()
while read -r a b c d; do
    run=${a#run=} secs=${b#seconds=} rc=${c#rc=} clean=${d#clean_machine=}
    case "$run" in
        deploy) [ "$clean" = true ] && label="cold deploy" || label="deploy over kept data" ;;
        hot-redeploy) label="hot redeploy" ;;
        *) label=$run ;;
    esac
    p=$(printf '%s %dm%02ds' "$label" $((secs / 60)) $((secs % 60)))
    [ "$rc" = 0 ] || p="$p (failed)"
    parts+=("$p")
done < "$f"
(IFS=,; s="${parts[*]}"; echo "${s//,/, }")
