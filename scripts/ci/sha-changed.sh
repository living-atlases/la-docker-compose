#!/bin/bash
#
# sha-changed.sh STATE_DIR GENERATOR_DIR
#
# For an SCM-polled build of the host job ('Decide redeploy', #42): has this repository
# or the generator moved since the last build that looked? Prints
#   CHANGED|GENERATOR_SHA|SELF_SHA
# with CHANGED true or false, and records both SHAs in STATE_DIR (.last_sha_gen,
# .last_sha_self) for the next build. Run from this repository's checkout.
set -eu

state="${1:?usage: $0 STATE_DIR GENERATOR_DIR}"
gen="${2:?usage: $0 STATE_DIR GENERATOR_DIR}"
GEN_SHA=$(git -C "$gen" rev-parse HEAD)
SELF_SHA=$(git rev-parse HEAD)
CHANGED=false
for pair in "$state/.last_sha_gen:$GEN_SHA" "$state/.last_sha_self:$SELF_SHA"; do
    f=${pair%:*} sha=${pair##*:}
    if [ ! -f "$f" ] || [ "$(cat "$f")" != "$sha" ]; then echo "$sha" > "$f"; CHANGED=true; fi
done
echo "$CHANGED|$GEN_SHA|$SELF_SHA"
