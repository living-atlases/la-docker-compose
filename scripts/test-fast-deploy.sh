#!/usr/bin/env bash
# scripts/bundle/fast-deploy.sh (the la-toolkit's fast deploy) against a shimmed generated ansiblew,
# render.sh, la-bundle-apply.sh and ansible-inventory:
#   1. the deploy line comes from ansiblew itself: absolute inventories (hubs included), the
#      ssh user and the extra vars reach the render; the applier gets the ssh user; the render
#      dir and the cache are root-only;
#   2. the same line again is a cache hit: no render, the apply still runs;
#   3. an inventory change, or a local change in the branding checkout, renders again;
#   4. refused before any render: --limit/--tags, a VM playbook (hybrid line), a data hub;
#   5. only the newest --keep renders are kept;
#   6. a failed apply is the script's exit code;
#   7. without docker access, a clear error before anything runs;
#   9. docker_recreate_services (TASK-131) is an apply-time choice: it does not change the cache
#      key nor reach the render, and the applier gets it as --recreate-services;
#  10. the real hosts' facts (IP, memory, CPUs) are read once, are part of the key (a host with
#      more memory renders again: heaps and worker counts come from them) and reach the render
#      as --host-facts, so it renders with the facts the key saw;
#  11. a miss says why (#41): the variables that changed, by host and name, the facts, the
#      inventory files; the first render says there was none; --force-render says so. Names
#      and hashes only: no value is ever printed, and the cache entry keeps no value either.
# ~2s, no Docker, no Ansible.
set -eu
cd "$(dirname "$0")/.."

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
inv=$tmp/inv/lademo-inventories
mkdir -p "$inv" "$tmp/inv/hub1-inventories" "$tmp/bin" "$tmp/inv/lademo-branding" "$tmp/cache"
for f in lademo-inventory.ini lademo-local-extras.ini lademo-local-passwords.ini; do echo "[x]" >"$inv/$f"; done
echo "[h]" >"$tmp/inv/hub1-inventories/hub1-inventory.ini"
git -C "$tmp/inv/lademo-branding" init -q && echo a >"$tmp/inv/lademo-branding/a" &&
  git -C "$tmp/inv/lademo-branding" add a && git -C "$tmp/inv/lademo-branding" -c user.email=t@t -c user.name=t commit -qm a

# A generated ansiblew, reduced to what matters here: it builds the line and runs it via env.
cat >"$inv/ansiblew" <<'AW'
#!/bin/bash
extra=""; limit=""; play="/lad/playbooks/site.yml"
[ "$(printf '%s\n' "$@" | grep -c '^--nodryrun$')" = 1 ] || { echo "docopt: --nodryrun repeated" >&2; exit 1; }
for a in "$@"; do case "$a" in
  --extra=*) extra="${a#--extra=}" ;; --limit=*) limit="--limit ${a#--limit=}" ;;
  --vm) play="/lad/playbooks/site.yml /ai/ansible/collectory.yml" ;;
  --hub) extra="$extra la_hub_only=hub1" ;;
esac; done
exec env ANSIBLE_ROLES_PATH=/lad/roles ANSIBLE_LOG_PATH=/logs/run-$RANDOM.log sh -c "ansible-playbook -u ubuntu -i lademo-inventory.ini -i lademo-local-extras.ini -i ../hub1-inventories/hub1-inventory.ini -i lademo-local-passwords.ini $play $limit --extra-vars '$extra' --extra-vars 'target=all'"
AW
chmod +x "$inv/ansiblew"
printf '#!/bin/sh\nexit ${DOCKER_RC:-0}\n' >"$tmp/bin/docker"
echo '{"_meta": {"hostvars": {"h1": {"branding_source": "../lademo-branding", "collectory_url": "https://c"}}}}' >"$tmp/hostvars.json"
cat >"$tmp/bin/ansible-inventory" <<EOF
#!/bin/sh
cat "$tmp/hostvars.json"
EOF
# The read-only fact gathering: one tree file per host, memory from FACT_MEM.
cat >"$tmp/bin/ansible" <<EOF
#!/bin/bash
echo "ansible \$*" >>"$tmp/calls"
while [ \$# -gt 0 ]; do [ "\$1" = --tree ] && tree=\$2; shift; done
mkdir -p "\$tree"
echo '{"ansible_facts": {"ansible_default_ipv4": {"address": "10.0.0.9"}, "ansible_memtotal_mb": '\${FACT_MEM:-2048}', "ansible_processor_vcpus": 4, "ansible_processor_count": 4}}' >"\$tree/h1"
EOF
cat >"$tmp/render.sh" <<EOF
#!/bin/bash
echo "render \$* roles=\$ANSIBLE_ROLES_PATH umask=\$(umask)" >>"$tmp/calls"
while [ \$# -gt 0 ]; do [ "\$1" = --out ] && out=\$2; shift; done
mkdir -p "\$out/export"; echo "h1 vm-1" >"\$out/hosts"
EOF
cat >"$tmp/apply.sh" <<EOF
#!/bin/bash
echo "apply \$*" >>"$tmp/calls"
exit \${APPLY_RC:-0}
EOF
chmod +x "$tmp/bin/"* "$tmp/render.sh" "$tmp/apply.sh"
export PATH="$tmp/bin:$PATH" LA_BUNDLE_RENDER=$tmp/render.sh LA_BUNDLE_APPLY=$tmp/apply.sh

fd() { : >"$tmp/calls"
  bash scripts/bundle/fast-deploy.sh --inventory-dir "$inv" --cache-dir "$tmp/cache" "$@" >"$tmp/out" 2>&1; }
std=(-- --alainstall=/ai --nodryrun --ladocker=/lad "--extra=auto_deploy=true skip_services=sds-static-home" --user ubuntu all)

# 1. first run
fd "${std[@]}" || { cat "$tmp/out" >&2; fail "1: failed"; }
grep -q "^render --out $tmp/cache/[0-9a-f]\{16\} --inventory-args  -i $inv/lademo-inventory.ini -i $inv/lademo-local-extras.ini -i $tmp/inv/hub1-inventories/hub1-inventory.ini -i $inv/lademo-local-passwords.ini --user ubuntu --extra-vars auto_deploy=true skip_services=sds-static-home --extra-vars target=all --export --host-facts $tmp/cache/[0-9a-f]\{16\}/host-facts.json roles=/lad/roles umask=0077$" "$tmp/calls" ||
  { cat "$tmp/calls" >&2; fail "1: the render did not get ansiblew's line"; }
grep -q "^apply --export-dir $tmp/cache/[0-9a-f]*/export --hosts $tmp/cache/[0-9a-f]*/hosts --ssh-user ubuntu$" "$tmp/calls" ||
  { cat "$tmp/calls" >&2; fail "1: the apply did not get the ssh user"; }
grep -q '^FAST-DEPLOY key=[0-9a-f]* render=new$' "$tmp/out" && grep -q '^FAST-DEPLOY step=total .* rc=0$' "$tmp/out" || fail "1: no summary"
[ "$(stat -c %a "$tmp/cache")" = 700 ] || fail "1: the cache dir is not root-only"
pass "the deploy line comes from ansiblew; render and apply get its inventories, user and vars"

# 2. cache hit, although ansiblew's environment changes every run
fd "${std[@]}" || fail "2: failed"
grep -q '^render ' "$tmp/calls" && fail "2: rendered again with nothing changed"
grep -q '^apply ' "$tmp/calls" && grep -q 'render=cached' "$tmp/out" || fail "2: no apply or no cache report"
pass "the same line again reuses the render and still applies"

# 3. an inventory change, then a local branding change, render again
echo "[y]" >>"$inv/lademo-local-extras.ini"
fd "${std[@]}" && grep -q '^render ' "$tmp/calls" || fail "3: an inventory change hit the cache"
echo b >"$tmp/inv/lademo-branding/a"
fd "${std[@]}" && grep -q '^render ' "$tmp/calls" || fail "3: a branding change hit the cache"
pass "an inventory or branding change renders again"

# 4. refused before any render
for bad in "--limit=vm-1" "--vm" "--hub"; do
  rc=0; fd -- --alainstall=/ai --ladocker=/lad "$bad" --user ubuntu all || rc=$?
  [ "$rc" -ne 0 ] && grep -q '^FAST-DEPLOY-FAILED' "$tmp/out" || { cat "$tmp/out" >&2; fail "4: $bad was not refused"; }
  [ -s "$tmp/calls" ] && fail "4: $bad reached the render or the apply"
done
pass "--limit, a hybrid VM playbook and a data hub are refused before anything runs"

# 5. keep the newest renders only
echo "[z]" >>"$inv/lademo-local-extras.ini"
fd --keep 2 "${std[@]}" || fail "5: failed"
[ "$(find "$tmp/cache" -mindepth 1 -maxdepth 1 -type d | wc -l)" = 2 ] || fail "5: $(ls "$tmp/cache" | wc -l) renders kept, not 2"
pass "only the newest --keep renders are kept"

# 6. a failed apply
rc=0; APPLY_RC=3 fd "${std[@]}" || rc=$?
[ "$rc" = 3 ] && grep -q '^FAST-DEPLOY step=total .* rc=3$' "$tmp/out" || fail "6: rc=$rc"
pass "a failed apply is the exit code"

# 7. no docker access: a clear message before anything else
rc=0; DOCKER_RC=1 fd "${std[@]}" || rc=$?
[ "$rc" -ne 0 ] && grep -q '^FAST-DEPLOY-FAILED: no docker here: .*uncomment the /var/run/docker.sock volume.*DOCKER_GID=$(getent group docker' "$tmp/out" || fail "7: no docker went unnoticed, or no how-to"
[ -s "$tmp/calls" ] && fail "7: rendered or applied without docker"
pass "without docker access it says how to fix it, before anything runs"

# 8. times for people: minutes past one minute, and a closing line
eval "$(grep '^human()' scripts/bundle/fast-deploy.sh)"
[ "$(human 1826)" = "30 min 26 s" ] && [ "$(human 59)" = "59 s" ] && [ "$(human 60)" = "1 min 0 s" ] ||
  fail "8: human() gives '$(human 1826)', '$(human 59)', '$(human 60)'"
fd "${std[@]}" >/dev/null || true
grep -q '^FAST-DEPLOY step=total seconds=[0-9]* ([0-9]* s) rc=0$' "$tmp/out" &&
  grep -q '^Fast deploy finished in [0-9]* s\.$' "$tmp/out" || { cat "$tmp/out" >&2; fail "8: no readable total"; }
pass "times read in minutes, and the run ends with a plain finished line"

# 9. docker_recreate_services: same cache entry, passed to the apply only
fd "${std[@]}" >/dev/null || fail "9: baseline failed"
key0=$(sed -n 's/^FAST-DEPLOY key=\([0-9a-f]*\).*/\1/p' "$tmp/out")
fd -- --alainstall=/ai --nodryrun --ladocker=/lad "--extra=auto_deploy=true skip_services=sds-static-home docker_recreate_services=collectory,alerts" --user ubuntu all ||
  { cat "$tmp/out" >&2; fail "9: failed"; }
key1=$(sed -n 's/^FAST-DEPLOY key=\([0-9a-f]*\).*/\1/p' "$tmp/out")
[ "$key0" = "$key1" ] && grep -q 'render=cached' "$tmp/out" || fail "9: docker_recreate_services changed the cache key ($key0 -> $key1)"
grep -q '^apply .* --recreate-services collectory,alerts' "$tmp/calls" || { cat "$tmp/calls" >&2; fail "9: the applier did not get --recreate-services"; }
rm -rf "$tmp/cache"/*
fd -- --alainstall=/ai --nodryrun --ladocker=/lad "--extra=auto_deploy=true docker_recreate_services=collectory" --user ubuntu all || fail "9: render run failed"
grep -q '^render .*docker_recreate_services' "$tmp/calls" && fail "9: docker_recreate_services reached the render"
grep -q '^render .*--extra-vars auto_deploy=true --extra-vars' "$tmp/calls" || { cat "$tmp/calls" >&2; fail "9: the other extra vars were lost"; }
fd -- --alainstall=/ai --nodryrun --ladocker=/lad "--extra=auto_deploy=true msg=\"a b\" docker_recreate_services=collectory" --user ubuntu all || fail "9: quoted run failed"
grep -q '^render .*--extra-vars auto_deploy=true msg="a b" --extra-vars target=all' "$tmp/calls" ||
  { cat "$tmp/calls" >&2; fail "9: the rest of the extra vars lost their quoting"; }
pass "docker_recreate_services goes to the apply, not to the cache key nor the render"

# 10. the hosts' facts: read once, in the key, given to the render
rm -rf "$tmp/cache"/*
fd "${std[@]}" || { cat "$tmp/out" >&2; fail "10: failed"; }
[ "$(grep -c '^ansible .*-m ansible.builtin.setup' "$tmp/calls")" = 1 ] || { cat "$tmp/calls" >&2; fail "10: the facts were not read exactly once"; }
f=$(sed -n 's/^render .*--host-facts \([^ ]*\).*/\1/p' "$tmp/calls")
[ -n "$f" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["h1"]["memtotal_mb"]==2048, d' "$f" ||
  fail "10: the render did not get the facts the key saw ($f)"
fd "${std[@]}" && grep -q 'render=cached' "$tmp/out" || fail "10: same facts, no hit"
FACT_MEM=4096 fd "${std[@]}" && grep -q 'render=new' "$tmp/out" || fail "10: a host with more memory hit the cache"
pass "the hosts' facts are read once, are part of the key and reach the render"

# 11. why it missed
grep -q '^FAST-DEPLOY miss: host-facts h1 changed$' "$tmp/out" || { cat "$tmp/out" >&2; fail "11: the facts change is not named"; }
python3 - "$tmp/hostvars.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1])); d["_meta"]["hostvars"]["h1"]["collectory_url"] = "https://other"
d["_meta"]["hostvars"]["h1"]["new_secret"] = "s3cr3t-value"; json.dump(d, open(sys.argv[1], "w"))
EOF
FACT_MEM=4096 fd "${std[@]}" || fail "11: failed"
grep -q '^FAST-DEPLOY miss: var h1:collectory_url changed$' "$tmp/out" &&
  grep -q '^FAST-DEPLOY miss: var h1:new_secret added$' "$tmp/out" || { cat "$tmp/out" >&2; fail "11: the variables that changed are not named"; }
grep -rq 'https://other\|s3cr3t-value' "$tmp/out" "$tmp/cache"/*/key.json && fail "11: a value was printed or kept in the key"
echo "[w]" >>"$inv/lademo-local-extras.ini"
FACT_MEM=4096 fd "${std[@]}" || fail "11: failed"
grep -q "^FAST-DEPLOY miss: inventory $inv/lademo-local-extras.ini changed$" "$tmp/out" || { cat "$tmp/out" >&2; fail "11: the inventory file is not named"; }
# A shared variable ([all:vars]) on several host aliases: one line, the hosts counted.
python3 - "$tmp/hostvars.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1])); hv = d["_meta"]["hostvars"]
for h in ("h1", "h2.collectory", "h2.cas", "h3.logger"):
    hv.setdefault(h, {})["shared_url"] = "https://a"
json.dump(d, open(sys.argv[1], "w"))
EOF
FACT_MEM=4096 fd "${std[@]}" || fail "11: failed"
sed -i 's|https://a|https://b|g' "$tmp/hostvars.json"
FACT_MEM=4096 fd "${std[@]}" || fail "11: failed"
[ "$(grep -c '^FAST-DEPLOY miss: var .*shared_url' "$tmp/out")" = 1 ] &&
  grep -q '^FAST-DEPLOY miss: var shared_url changed on 4 hosts (h1, h2.cas, h2.collectory, ...)$' "$tmp/out" ||
  { cat "$tmp/out" >&2; fail "11: a variable shared by several hosts is not one counted line"; }
rm -rf "$tmp/cache"/*
FACT_MEM=4096 fd "${std[@]}" && grep -q '^FAST-DEPLOY miss: no previous render in the cache$' "$tmp/out" || fail "11: the first render does not say so"
FACT_MEM=4096 fd --force-render "${std[@]}" && grep -q '^FAST-DEPLOY miss: --force-render$' "$tmp/out" || fail "11: --force-render does not say so"
pass "a miss names the variables (one line per shared variable), facts or inventory files that changed, never a value"

echo "ALL PASS: fast deploy"
