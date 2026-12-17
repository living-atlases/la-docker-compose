#!/usr/bin/env bash
# The geoserver image tag used to be a separate knob (geoserver_image_tag, hardcoded
# default 2.23.2) that ignored ala-install's geoserver_version, so an inventory pinned
# for VMs deployed a different -- older -- GeoServer in docker. A GeoServer data dir
# cannot be downgraded. The tag must follow geoserver_version (inventory first, then the
# ala-install geoserver role default), with geoserver_image_tag as explicit override.
# The image is the official OSGeo one, or livingatlases/<tag>-brotli for the versions
# la-docker-images derives (geoserver_derived_versions); geoserver_image overrides both.
# Likewise the plugins: the VM WAR install adds ala-install's geoserver_extension_urls
# (pyramid, vectortiles); the container must get the same STABLE_EXTENSIONS, as bare names,
# plus control-flow (kartoza bundled it, the official image does not), from the staged zips.
# And the heap: EXTRA_JAVA_OPTS (the image's CATALINA_OPTS overrides JAVA_OPTS), and the
# default thread stack must not be 256k (GetCapabilities SIGSEGV).
# A kartoza-era -brotli pin of a release with no derived image moves to the default release when
# that is not older (the official image of that release lacks the fixes the tag stood for), never
# downward; a release without the CVE-2026-129243 fix (below 2.28.6, 3.0.0-3.0.1) is flagged.
# Runs real ansible so variable precedence (role defaults < inventory < -e) is exercised.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-$(command -v ansible-playbook || echo .venv-molecule/bin/ansible-playbook)}

# ala-install's Tomcat 9 line: its geoserver_version is either a version or an expression on
# the host's Tomcat ("{{ '3.0.2' if ... >= 10 else '2.28.6' }}"), whose else is that line.
ala_default=$(python3 -c 'import re, yaml
v = str(yaml.safe_load(open("ala-install/ansible/roles/geoserver/defaults/main.yml"))["geoserver_version"])
m = re.fullmatch(r"[0-9.]+", v) or re.search(r"else\s+.([0-9.]+).\s*}}", v)
print(m.group(1) if m and m.groups() else (m.group(0) if m else ""))')
[ -n "$ala_default" ] || { echo "[FAIL] no Tomcat 9 geoserver_version in ala-install geoserver defaults" >&2; exit 1; }
compose_default=$(sed -n 's/^geoserver_container_release: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' roles/la-compose/defaults/main.yml)
if [ "$compose_default" = "$ala_default" ]; then
  echo "[PASS] geoserver_container_release ($compose_default) is ala-install's Tomcat 9 line"
else
  echo "[FAIL] geoserver_container_release is '$compose_default', ala-install's Tomcat 9 line is $ala_default: follow it (a data dir cannot be downgraded, so only upward)" >&2; exit 1
fi

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/roles/gs/tasks"
ln -s "$repo/roles/la-compose/defaults" "$tmp/roles/gs/defaults"
cat > "$tmp/roles/gs/tasks/main.yml" <<EOF
- ansible.builtin.template:
    src: $repo/roles/la-compose/templates/docker-compose/services/geoserver.yml.j2
    dest: "{{ out }}"
- ansible.builtin.copy:
    content: "replaced={{ geoserver_legacy_tag_replaced | bool }} lacks_fix={{ geoserver_release_lacks_cve_fix | bool }}\n"
    dest: "{{ out }}.flags"
EOF
cat > "$tmp/play.yml" <<'EOF'
- hosts: all
  gather_facts: false
  vars: {data_dir: /data, datastore_endpoints: {}}
  roles: [gs]
EOF

fail=0
want_ext=$(python3 -c 'import re, yaml
d = yaml.safe_load(open("ala-install/ansible/roles/geoserver/defaults/main.yml"))
print(",".join([re.sub(r"^.*/geoserver-[^/-]+-([a-z0-9-]+)-plugin\.zip$", r"\1", u) for u in d["geoserver_extension_urls"]] + ["control-flow"]))')
[ -n "$want_ext" ] || { echo "[FAIL] no plugins in ala-install geoserver_extension_urls" >&2; exit 1; }

run() {  # label, expected image, inventory host vars, extra args...
  local label=$1 want=$2 hv=$3; shift 3
  printf 'localhost ansible_connection=local ansible_python_interpreter=%s la_compose_ala_install_dir=%s %s\n' \
    "$(command -v python3)" "$repo/ala-install" "$hv" > "$tmp/inv.ini"
  if ! "$ANSIBLE_PLAYBOOK" -i "$tmp/inv.ini" "$tmp/play.yml" -e out="$tmp/out.yml" "$@" > "$tmp/log" 2>&1; then
    echo "[FAIL] $label: render failed"; tail -20 "$tmp/log"; fail=1; return
  fi
  local got; got=$(sed -n 's/^ *image: *//p' "$tmp/out.yml" | sed -E 's/^\$\{[A-Z0-9_]+:-(.*)\}$/\1/')
  if [ "$got" = "$want" ]; then echo "[PASS] $label -> $got"
  else echo "[FAIL] $label: want $want, got $got"; fail=1; fi
  local ext; ext=$(sed -n 's/^ *STABLE_EXTENSIONS: *"\(.*\)"$/\1/p' "$tmp/out.yml")
  if [ "$ext" = "$want_ext" ]; then echo "[PASS] $label -> STABLE_EXTENSIONS=$ext"
  else echo "[FAIL] $label: want STABLE_EXTENSIONS=$want_ext, got '$ext'"; fail=1; fi
  local opts; opts=$(sed -n 's/^ *EXTRA_JAVA_OPTS: *"\(.*\)"$/\1/p' "$tmp/out.yml")
  if [ "$opts" = "${want_opts:--Xmx1g -Xms128m -Xss2m}" ]; then echo "[PASS] $label -> EXTRA_JAVA_OPTS=$opts"
  else echo "[FAIL] $label: want EXTRA_JAVA_OPTS=${want_opts:--Xmx1g -Xms128m -Xss2m}, got '$opts'"; fail=1; fi
  if grep -q '^ *JAVA_OPTS:\|RUN_AS_ROOT\|-plugin' "$tmp/out.yml"; then
    echo "[FAIL] $label: kartoza-only settings left in the render"; fail=1; fi
  local rel=${want##*:}; rel=${rel%%-*}
  if grep -q "^ *- /data/geoserver-extensions/$rel:/opt/additional_libs:ro$" "$tmp/out.yml" &&
     grep -q '^ *INSTALL_EXTENSIONS: *"false"$' "$tmp/out.yml"; then
    echo "[PASS] $label -> extensions from /data/geoserver-extensions/$rel"
  else echo "[FAIL] $label: staged extensions dir for $rel not mounted, or INSTALL_EXTENSIONS not false"; fail=1; fi
  python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$tmp/out.yml" || { echo "[FAIL] $label: not valid YAML"; fail=1; }
  if [ -n "${want_flags:-}" ]; then
    local flags; flags=$(cat "$tmp/out.yml.flags")
    if [ "$flags" = "$want_flags" ]; then echo "[PASS] $label -> $flags"
    else echo "[FAIL] $label: want $want_flags, got $flags"; fail=1; fi
  fi
}

derived=$(sed -n 's/^geoserver_derived_versions: *\[\(.*\)\]$/\1/p' roles/la-compose/defaults/main.yml | tr -d '" ')
case ",$derived," in
  *",$ala_default,"*) default_img="livingatlases/geoserver:$ala_default-brotli" ;;
  *) default_img="docker.osgeo.org/geoserver:$ala_default" ;;
esac
run "ala-install default" "$default_img" ""
run "inventory geoserver_version" "docker.osgeo.org/geoserver:2.25.2" "geoserver_version=2.25.2"
run "derived version" "livingatlases/geoserver:2.28.6-brotli" "geoserver_version=2.28.6"
run "inventory geoserver_image_tag override" "docker.osgeo.org/geoserver:2.28.5" "geoserver_version=2.25.2 geoserver_image_tag=2.28.5"
run "-e geoserver_image_tag override" "docker.osgeo.org/geoserver:2.28.5" "geoserver_version=2.25.2" -e geoserver_image_tag=2.28.5
want_flags="replaced=True lacks_fix=False" run "kartoza-era -brotli tag moves to the default release" "$default_img" "geoserver_image_tag=2.28.3-brotli"
want_flags="replaced=False lacks_fix=False" run "kartoza-era -brotli tag newer than the default keeps its release" "docker.osgeo.org/geoserver:2.29.1" "geoserver_image_tag=2.29.1-brotli"
want_flags="replaced=True lacks_fix=False" run "kartoza-era -brotli tag follows an inventory geoserver_version" "livingatlases/geoserver:2.28.6-brotli" "geoserver_version=2.28.6 geoserver_image_tag=2.28.3-brotli"
want_flags="replaced=False lacks_fix=True" run "a deliberate old pin deploys, flagged" "docker.osgeo.org/geoserver:2.28.3" "geoserver_version=2.28.3"
want_flags="replaced=False lacks_fix=True" run "3.0.1 is flagged" "docker.osgeo.org/geoserver:3.0.1" "geoserver_version=3.0.1"
want_flags="replaced=False lacks_fix=False" run "3.0.2 is not flagged" "docker.osgeo.org/geoserver:3.0.2" "geoserver_version=3.0.2"
run "kartoza-era -brotli tag of a derived version" "livingatlases/geoserver:2.28.6-brotli" "geoserver_image_tag=2.28.6-brotli"
run "geoserver_image override" "docker.osgeo.org/geoserver:2.28.6" "geoserver_version=2.28.6 geoserver_image=docker.osgeo.org/geoserver:2.28.6"
want_opts="-Xmx4g -Xms1g -Xss2m" run "inventory geoserver_java_opts" "$default_img" "geoserver_java_opts='-Xmx4g -Xms1g -Xss2m'"
exit $fail
