#!/bin/bash
#
# inventory-credential.sh PASSWORDS_INI KEY
#
# Print one credential from the generated inventory's local-passwords.ini (#42), for the
# e2e stages that log in. KEY is an ini variable (cas_first_admin_email,
# bie_index_client_id...), or `admin-password` for the CAS admin's plaintext password,
# which the generator leaves only in a "random password: ..." comment. Prints nothing
# when it is not there; the caller decides whether that is fatal. Never echo the result:
# the callers run with `set +x`.
set -eu

f="${1:?usage: $0 PASSWORDS_INI KEY}" key="${2:?usage: $0 PASSWORDS_INI KEY}"
[ -f "$f" ] || exit 0
if [ "$key" = admin-password ]; then
    sed -nE 's/.*random password:[[:space:]]*([^[:space:]]+).*/\1/p' "$f" | head -1
else
    sed -nE "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p" "$f" | head -1
fi
