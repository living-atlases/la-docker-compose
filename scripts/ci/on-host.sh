#!/bin/bash
#
# on-host.sh HOST SCRIPT [ARG...]
#
# Runs a local script on a CI host: in place when HOST is localhost or 127.0.0.1,
# otherwise over ssh as `bash -s -- ARG...` with the script on stdin. The Jenkinsfile
# repeated this if/else around a heredoc in every stage that touches a host (#42); the
# heredoc is now a script under scripts/ci/ with a test, and this is the one way to send it.
#
# Nothing on the host's side reads stdin then: a script that runs `docker compose` or
# anything else reading stdin must redirect it (`</dev/null`), or that command eats the
# rest of the script. The exit status is the script's (ssh passes it through; 255 is
# ssh's own failure).
#
#   SSH_OPTS   extra ssh options (default: -o BatchMode=yes -o StrictHostKeyChecking=no)
set -eu

[ $# -ge 2 ] || { echo "usage: $0 HOST SCRIPT [ARG...]" >&2; exit 2; }
host=$1 script=$2
shift 2
[ -f "$script" ] || { echo "on-host.sh: no such script: $script" >&2; exit 2; }

case "$host" in
  localhost|127.0.0.1) exec bash "$script" "$@" ;;
esac
# ssh joins its arguments into one command line that the remote shell splits again, so
# each argument is quoted here, or one with a space arrives as two.
remote="bash -s --"
for a in "$@"; do remote="$remote $(printf '%q' "$a")"; done
# shellcheck disable=SC2086  # SSH_OPTS is a list of options on purpose
exec ssh ${SSH_OPTS:--o BatchMode=yes -o StrictHostKeyChecking=no} "$host" "$remote" < "$script"
