#!/usr/bin/env bash
# scripts/check-jenkinsfile.sh parses the Jenkinsfile with a Groovy jar. Its contract: a
# missing or unusable toolchain is a warning and exit 0, a syntax error is exit 1.
# Build #565 broke the first half: the Jenkins agent has a Groovy 3 jar and only Java 21,
# Groovy 3 cannot read Java 21 class files ("Unsupported class file major version 65"),
# and the script reported that as "PARSE FAILED: Jenkinsfile", which stopped the build.
# The same holds for scripts/test-topology-extra-vars.sh, which runs the same jar.
# A fake `java` stands in for each case, so no JDK or Groovy is needed.
set -euo pipefail
cd "$(dirname "$0")/.."

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/groovy-3.0.3.jar"

fake_java() {  # name, output, exit status
  printf '#!/bin/sh\necho "%s"\nexit %s\n' "$2" "$3" >"$tmp/$1"
  chmod +x "$tmp/$1"
}
run() {  # java name -> sets rc and out
  set +e
  out=$(GROOVY_JAR="$tmp/groovy-3.0.3.jar" JAVA_CMD="$tmp/$1" bash scripts/check-jenkinsfile.sh Jenkinsfile 2>&1)
  rc=$?
  set -e
}

fake_java java21 "BUG! exception in phase 'semantic analysis' in source unit 'ParseCheck.groovy' Unsupported class file major version 65" 1
run java21
[ "$rc" = 0 ] || fail "Groovy 3 on Java 21 should skip with a warning, got exit $rc:
$out"
printf '%s\n' "$out" | grep -q WARNING || fail "the skip should say why:
$out"
printf '%s\n' "$out" | grep -q 'PARSE FAILED' && fail "a toolchain mismatch is not a parse failure:
$out"
pass "Groovy jar that cannot run on this JDK: warning, exit 0"

fake_java syntax "Jenkinsfile: 120: unexpected token: } @ line 120, column 5." 1
run syntax
[ "$rc" = 1 ] || fail "a syntax error should fail, got exit $rc:
$out"
printf '%s\n' "$out" | grep -q 'PARSE FAILED' || fail "a syntax error should say PARSE FAILED:
$out"
pass "syntax error: PARSE FAILED, exit 1"

fake_java ok "PARSE OK: Jenkinsfile" 0
run ok
[ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q 'PARSE OK' || fail "a clean parse should pass:
$out"
pass "clean parse: PARSE OK, exit 0"

# scripts/test-topology-extra-vars.sh runs the same jar on the same java, later in the
# same fast lane: it must skip the same way rather than fail the lane one step further on.
set +e
out=$(GROOVY_JAR="$tmp/groovy-3.0.3.jar" JAVA_CMD="$tmp/java21" bash scripts/test-topology-extra-vars.sh 2>&1)
rc=$?
set -e
[ "$rc" = 0 ] || fail "test-topology-extra-vars.sh on Groovy 3 + Java 21 should skip, got exit $rc:
$out"
printf '%s\n' "$out" | grep -q WARNING || fail "test-topology-extra-vars.sh skip should say why:
$out"
pass "test-topology-extra-vars.sh: same toolchain mismatch, same skip"
