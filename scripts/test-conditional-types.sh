#!/usr/bin/env bash
# scripts/check-conditional-types.py: a conditional that YAML reads as a mapping (an
# unquoted `: ` inside it) or a `set_fact` in k=v form fails, the quoted forms pass,
# and the repo itself is clean.
#
# With the venv's ansible-playbook it also runs the bad assert for real, to show what
# the static check stands for: ansible-core 2.17 lets it pass whatever it asserts (the
# dict is truthy), 2.19+ stops the play with "Conditional expressions must be strings".
# molecule/unit had one such hollow assert until ansible-core 2.21 tripped on it.
set -u
cd "$(dirname "$0")/.."
PY="${PYTHON:-python3}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*"; fails=$((fails + 1)); }

cat > "$tmp/bad.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  tasks:
    - name: hollow assert
      ansible.builtin.assert:
        that:
          - text.find('a') > text.find('name: x')
      vars:
        text: "abc"
    - name: when as a mapping
      ansible.builtin.debug: {msg: hi}
      when:
        - inventory_hostname == 'a: b'
    - name: k=v set_fact
      ansible.builtin.set_fact: flag=true
EOF
cat > "$tmp/good.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  tasks:
    - name: quoted assert
      ansible.builtin.assert:
        that:
          - "text.find('a') < text.find('name: x')"
      vars:
        text: "abc name: x"
    - name: plain when
      ansible.builtin.debug: {msg: hi}
      when:
        - true
        - "'a' in 'abc'"
    - name: yaml set_fact
      ansible.builtin.set_fact:
        flag: true
EOF

out="$("$PY" scripts/check-conditional-types.py "$tmp/bad.yml" 2>&1)" && fail "bad fixture accepted" \
  || { n="$(grep -c '^FAIL' <<<"$out")"; [[ "$n" == 3 ]] && pass "bad fixture: 3 errors found" || fail "bad fixture: $n errors, expected 3: $out"; }
"$PY" scripts/check-conditional-types.py "$tmp/good.yml" >/dev/null && pass "good fixture accepted" || fail "good fixture rejected"
"$PY" scripts/check-conditional-types.py >/dev/null && pass "repo has no non-string conditionals" \
  || { fail "repo has non-string conditionals:"; "$PY" scripts/check-conditional-types.py | sed 's/^/    /'; }

ap="${ANSIBLE_PLAYBOOK:-$(command -v ansible-playbook || true)}"
if [[ -n "$ap" ]]; then
  core="$("$ap" --version 2>/dev/null | sed -n '1s/.*core \([0-9]*\.[0-9]*\).*/\1/p')"
  head -11 "$tmp/bad.yml" > "$tmp/hollow.yml"   # the assert only
  if "$ap" -i localhost, -c local "$tmp/hollow.yml" >"$tmp/run.log" 2>&1; then rc=0; else rc=1; fi
  if [[ "$(printf '%s\n' "$core" 2.19 | sort -V | head -1)" == 2.19 ]]; then
    [[ $rc == 1 ]] && grep -q 'must be strings' "$tmp/run.log" \
      && pass "ansible-core $core rejects the unquoted assert, as the check does" \
      || fail "ansible-core $core did not reject the unquoted assert"
  else
    [[ $rc == 0 ]] && pass "ansible-core $core passes the unquoted assert although it is false (why the check exists)" \
      || fail "ansible-core $core: unexpected result for the unquoted assert"
  fi
else
  echo "[SKIP] no ansible-playbook: runtime half not run"
fi

exit $(( fails > 0 ))
