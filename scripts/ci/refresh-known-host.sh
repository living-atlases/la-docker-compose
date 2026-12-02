#!/bin/bash
#
# refresh-known-host.sh HOST
#
# Forget HOST's ssh host key, and the key of the address ~/.ssh/config resolves it to,
# then scan both again (the 'Clean machines' stage, #42). The CI hosts get reinstalled,
# and a stale key would stop every later ssh with BatchMode on. localhost and 127.0.0.1
# are left alone. Never fails: a host that cannot be scanned shows up at the next ssh.
#
#   KNOWN_HOSTS   the file to update (default ~/.ssh/known_hosts)
set -u

host="${1:?usage: $0 HOST}"
case "$host" in localhost|127.0.0.1) exit 0 ;; esac
kh="${KNOWN_HOSTS:-$HOME/.ssh/known_hosts}"

ssh-keygen -f "$kh" -R "$host" >/dev/null 2>&1
ip=$(ssh -G "$host" | awk '/^hostname /{print $2; exit}')
if [ -n "$ip" ] && [ "$ip" != "$host" ]; then
    ssh-keygen -f "$kh" -R "$ip" >/dev/null 2>&1
    ssh-keyscan -H "$ip" >> "$kh" 2>/dev/null
fi
ssh-keyscan -H "$host" >> "$kh" 2>/dev/null
exit 0
