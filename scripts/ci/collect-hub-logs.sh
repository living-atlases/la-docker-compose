#!/bin/bash
#
# collect-hub-logs.sh OUT_DIR HOST...
#
# Diagnostics after 'E2E Smoke Tests' (#42): the last 200 lines of la_biocache-hub and
# la_bie-hub from every host, and the dashboard's own log file with its last healthchecks
# (its logback pins LOG_DIR, so `docker logs` holds only the boot lines, #547). The records
# hub 500s on /occurrences/search right after a deploy and serves 200 later, so by the time
# anyone reads a red build only these files still carry the stacktrace. A host without the
# container leaves no file. Never fails: diagnostics must not be why a build goes red.
set -u

out="${1:?usage: $0 OUT_DIR HOST...}"; shift
mkdir -p "$out"
on() {  # on HOST CMD: run CMD there
    case "$1" in
      localhost|127.0.0.1) sh -c "$2" ;;
      *) ssh -o BatchMode=yes -o StrictHostKeyChecking=no "$1" "$2" </dev/null ;;
    esac
}
dash='docker inspect la_dashboard >/dev/null 2>&1 || exit 0; docker exec la_dashboard tail -n 400 /var/log/tomcat9/dashboard.log; echo "--- State.Health"; docker inspect --format "{{json .State.Health}}" la_dashboard'
for h in "$@"; do
    for svc in la_biocache-hub la_bie-hub; do
        on "$h" "docker logs --tail 200 $svc" > "$out/$h-$svc.log" 2>&1
        [ -s "$out/$h-$svc.log" ] && ! grep -q 'No such container' "$out/$h-$svc.log" || rm -f "$out/$h-$svc.log"
    done
    on "$h" "$dash" > "$out/$h-la_dashboard.log" 2>&1
    [ -s "$out/$h-la_dashboard.log" ] || rm -f "$out/$h-la_dashboard.log"
done
exit 0
