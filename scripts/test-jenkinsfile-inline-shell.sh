#!/bin/bash
#
# test-jenkinsfile-inline-shell.sh
#
# The Jenkinsfile may not grow inline shell again (#42). Shell inside it can only be run
# by a build that takes hours; the same shell in a scripts/ci/*.sh runs locally and has a
# test. scripts/ci/jenkinsfile-shell.py counts the lines per stage and per helper
# function, and scripts/ci/jenkinsfile-shell-budget.txt lists the ones still over the
# limit with what they may carry, as a ratchet. Checks:
#   1. the counter on fixtures: every `sh` form, heredocs counted, comments not, commands
#      joined with ; or && one each (not inside quotes), the
#      limit, the budget's grow / shrink / stale rules;
#   2. the real Jenkinsfile is within its budget;
#   3. Jenkinsfile.fast is within the limit with no budget at all.
# Static, ~1 s.
#
# Usage: bash scripts/test-jenkinsfile-inline-shell.sh

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COUNT="$REPO_DIR/scripts/ci/jenkinsfile-shell.py"
BUDGET="$REPO_DIR/scripts/ci/jenkinsfile-shell-budget.txt"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "[FAIL] $*"; fail=1; }

[[ -f "$COUNT" ]] || { echo "[FAIL] scripts/ci/jenkinsfile-shell.py missing"; exit 1; }

# --- 1. fixtures ------------------------------------------------------------------------
cat > "$T/Jenkinsfile" <<'GROOVY'
def helper() {
    sh(returnStatus: true, script: """
        set -u
        echo one
    """)
}
pipeline {
    stages {
        stage('Short') {
            steps {
                // sh 'not counted: a comment'
                sh 'echo single'
                sh(script: "echo also single", returnStdout: true)
            }
        }
        stage('Joined') {
            steps {
                sh "a=1; b=2 && echo \"x; y && z\"; python3 -c 'import os; print(1)'"
            }
        }
        stage('Long') {
            steps {
                sh '''
                    set -eu
                    # a comment does not count

                    body=$(cat <<'EOF'
                    echo in a heredoc
                    echo still shell
EOF
                    )
                    bash -c "$body"
                '''
            }
        }
    }
}
GROOVY
table="$(python3 "$COUNT" "$T/Jenkinsfile")"
grep -qE '^ +2 def:helper$' <<<"$table" || bad "sh(returnStatus:, script: \"\"\") in a def not counted as 2: $table"
grep -qE '^ +2 stage:Short$' <<<"$table" || bad "one-line sh forms not counted as 1 each (comment line skipped): $table"
grep -qE '^ +7 stage:Long$' <<<"$table" || bad "triple-quoted sh with a heredoc not counted as 7: $table"

grep -qE '^ +4 stage:Joined$' <<<"$table" || bad "commands joined with ; and && not counted one each (quotes and Groovy escapes skipped): $table"

check() { python3 "$COUNT" --check "$1" "$T/Jenkinsfile" >"$T/out" 2>&1; }
: > "$T/empty"
check "$T/empty" && bad "a 7-line stage passed the limit of 5 with no budget line"
grep -q 'stage:Long: 7 lines of inline shell, limit 5' "$T/out" || bad "unlisted breach message: $(cat "$T/out")"

printf '7 stage:Long\n' > "$T/b-equal"
check "$T/b-equal" || bad "a stage at exactly its budget failed: $(cat "$T/out")"

printf '6 stage:Long\n' > "$T/b-grown"
check "$T/b-grown" && bad "a stage over its budget passed"
grep -q 'budget 6. It may only shrink' "$T/out" || bad "growth message: $(cat "$T/out")"

printf '9 stage:Long\n' > "$T/b-shrunk"
check "$T/b-shrunk" && bad "a stage under its budget passed without the budget being lowered"
grep -q 'lower its budget .* from 9 to 7' "$T/out" || bad "shrink message: $(cat "$T/out")"

printf '7 stage:Long\n3 stage:Short\n' > "$T/b-within"
check "$T/b-within" && bad "a listed stage now within the limit passed without its line dropped"
grep -q 'stage:Short: down to 2 lines, within the limit: drop its line' "$T/out" || bad "drop message: $(cat "$T/out")"

printf '7 stage:Long\n9 stage:Gone\n' > "$T/b-stale"
check "$T/b-stale" && bad "a budget line for a stage that no longer exists passed"
grep -q 'stage:Gone: in .* but not in the Jenkinsfile any more' "$T/out" || bad "stale message: $(cat "$T/out")"

# --- 2. the real Jenkinsfile -------------------------------------------------------------
if out="$(python3 "$COUNT" --check "$BUDGET" "$REPO_DIR/Jenkinsfile" 2>&1)"; then
    echo "Jenkinsfile: $out"
else
    bad "Jenkinsfile over its inline-shell budget:"; echo "$out"
fi

# --- 3. the fast lane: no budget, within the limit --------------------------------------
python3 "$COUNT" --check "$T/empty" "$REPO_DIR/Jenkinsfile.fast" >"$T/out" 2>&1 \
    || { bad "Jenkinsfile.fast carries inline shell over the limit:"; cat "$T/out"; }

if (( fail )); then exit 1; fi
echo "[PASS] inline shell: counter right on every sh form, Jenkinsfile within its budget, Jenkinsfile.fast within the limit"
