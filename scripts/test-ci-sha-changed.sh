#!/bin/bash
#
# test-ci-sha-changed.sh
#
# scripts/ci/sha-changed.sh decides whether an SCM-polled build redeploys (#42). Against
# two real git repos: the first look is a change, the same SHAs again are not, a new
# commit in either one is, and the SHAs printed are the HEADs. Offline, ~0 s.
#
# Usage: bash scripts/test-ci-sha-changed.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }
g() { git -c user.email=ci@example.org -c user.name=ci -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
for r in self gen; do g init "$T/$r"; g -C "$T/$r" commit --allow-empty -m one; done
mkdir -p "$T/state"
look() { (cd "$T/self" && bash "$REPO_DIR/scripts/ci/sha-changed.sh" "$T/state" "$T/gen"); }

out="$(look)"; [[ "$out" == "true|$(git -C "$T/gen" rev-parse HEAD)|$(git -C "$T/self" rev-parse HEAD)" ]] || bad "first look: $out"
[[ "$(look)" == false\|* ]] || bad "same SHAs reported as a change"
g -C "$T/gen" commit --allow-empty -m two
[[ "$(look)" == true\|* ]] || bad "a new generator commit not seen"
[[ "$(look)" == false\|* ]] || bad "the generator SHA was not recorded"
g -C "$T/self" commit --allow-empty -m two
[[ "$(look)" == true\|* ]] || bad "a new commit of this repo not seen"

if (( fail )); then exit 1; fi
echo "[PASS] sha-changed.sh: first look, no change, generator change, own change"
