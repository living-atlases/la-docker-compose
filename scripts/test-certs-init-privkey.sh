#!/usr/bin/env bash
# run-tests: docker network
# certs-init (use_la_site_certs=true) unpacks the l-a.site certificate into the
# la-site-certs volume. It used to `chmod 644` every *.pem, private key included, so
# the key was world-readable inside the volume and in every container mounting it.
# The key must end up 0600 -- also on a volume that already holds a 0644 key from an
# older run, where `cat >` keeps the old mode -- while cert-validator still validates
# it and nginx (master runs as root) still serves TLS with it.
#
# Renders the REAL nginx.yml.j2, takes certs-init's command from it and runs it in a
# throwaway container against a throwaway volume, then runs the real cert-validator.sh
# and a real nginx on that volume. Also checks that the use_la_site_certs drift task
# recreates certs-init, so a deployed host picks up the new command. ~15s.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
ANSIBLE_PLAYBOOK=${ANSIBLE_PLAYBOOK:-$(command -v ansible-playbook || echo .venv-molecule/bin/ansible-playbook)}
NGINX_IMAGE=nginx:$(sed -n 's/^docker_nginx_version: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' roles/la-compose/defaults/main.yml)
OPENSSL_IMAGE=alpine/openssl:3.5.8
SHELL_IMAGE=alpine:3
DOMAIN=l-a.example.org

fail=0
pass() { printf '[PASS] %s\n' "$*"; }
bad() { printf '[FAIL] %s\n' "$*"; fail=1; }

T=$(mktemp -d)
ID=certs-init-test-$$
cleanup() {
  docker rm -f "$ID-nginx" >/dev/null 2>&1 || true
  docker volume rm -f "$ID" >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT

# ── 1. the drift task recreates certs-init, not only nginx ────────────────────────
python3 - roles/la-compose/tasks/generate-compose.yml <<'PY' && pass "drift task recreates a stale certs-init" || bad "drift task leaves a stale certs-init (it keeps running the old command on --no-recreate)"
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
t = next(t for t in tasks if t.get("name", "").startswith("nginx: recreate if its own definition drifted (use_la_site_certs"))
sh = t["ansible.builtin.shell"]
case = next(l for l in sh.splitlines() if l.strip().startswith("case "))
sys.exit(0 if "certs-init" in case else 1)
PY

# ── 2. render the real template ────────────────────────────────────────────────────
cat > "$T/play.yml" <<PLAY
- hosts: all
  gather_facts: false
  vars:
    inventory_dir: /CONTROLLER-ONLY
    group_names: []
    physical_server_groups: []
    skip_services: []
    services_enabled: []
    data_dir: /data
    nginx_conf_dir: /data/docker-compose/nginx
    branding_url: branding
    docker_network: internal
    docker_extra_hosts_dict: {}
    nginx_docker_internal_aliases: false
    server_tz: Europe/Madrid
    host_private_ip: 127.0.0.1
    ssl_cert_file: fullchain.pem
    ssl_key_file: privkey.pem
    use_la_site_certs: true
    ssl_certificate_server_dir: /etc/letsencrypt/live/$DOMAIN
  tasks:
    - ansible.builtin.copy:
        content: "{{ lookup('template', '$repo/roles/la-compose/templates/docker-compose/infrastructure/nginx.yml.j2') }}"
        dest: "$T/nginx.yml"
        mode: "0644"
PLAY
printf 'localhost ansible_connection=local ansible_python_interpreter=%s\n' "$(command -v python3)" > "$T/inv.ini"
if ! "$ANSIBLE_PLAYBOOK" -i "$T/inv.ini" "$T/play.yml" > "$T/render.log" 2>&1; then
  tail -20 "$T/render.log"; echo "[FAIL] could not render nginx.yml.j2"; exit 1
fi
# certs-init: entrypoint /bin/sh, command "-c '<script>'" -> the script alone
python3 - "$T/nginx.yml" "$T/certs-init.sh" <<'PY'
import sys, yaml, shlex
svc = yaml.safe_load(open(sys.argv[1]))["services"]["certs-init"]
args = shlex.split(svc["command"])
assert svc["entrypoint"] == "/bin/sh" and args[0] == "-c", (svc["entrypoint"], args[:1])
open(sys.argv[2], "w").write(args[1])
PY

if ! docker info >/dev/null 2>&1; then
  echo "[SKIP] docker is not reachable: the certs-init run, cert-validator and nginx TLS checks did not run"
  exit $fail
fi

# ── 3. a fake l-a-site-certs payload, and a volume left by an older certs-init ─────
mkdir -p "$T/certs"
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=*.$DOMAIN" \
  -keyout "$T/certs/privkey.pem" -out "$T/certs/fullchain.pem" >/dev/null 2>&1
cp "$T/certs/fullchain.pem" "$T/certs/chain.pem"
chmod 644 "$T/certs/"*.pem
docker volume create "$ID" >/dev/null
docker run --rm -v "$ID:/out" "$SHELL_IMAGE" sh -c \
  "mkdir -p /out/$DOMAIN && echo stale > /out/$DOMAIN/privkey.pem && chmod 644 /out/$DOMAIN/privkey.pem"

# ── 4. run certs-init's own command ────────────────────────────────────────────────
if docker run --rm -v "$ID:/out" -v "$T/certs:/certs:ro" -v "$T/certs-init.sh:/certs-init.sh:ro" \
     "$SHELL_IMAGE" sh /certs-init.sh > "$T/init.log" 2>&1; then
  pass "certs-init command succeeds"
else
  cat "$T/init.log"; bad "certs-init command failed"
fi
modes=$(docker run --rm -v "$ID:/out:ro" "$SHELL_IMAGE" sh -c "cd /out/$DOMAIN && stat -c '%n %a %u' *.pem")
echo "$modes" | sed 's/^/    /'
want_mode() {
  if echo "$modes" | grep -qx "$1 $2 0"; then pass "$1 is $2 root"; else bad "$1 should be $2 root"; fi
}
want_mode privkey.pem 600
want_mode fullchain.pem 644
want_mode chain.pem 644
if docker run --rm --user 65534:65534 -v "$ID:/out:ro" "$SHELL_IMAGE" cat "/out/$DOMAIN/privkey.pem" >/dev/null 2>&1; then
  bad "a non-root user in a container mounting la-site-certs can read the private key"
else
  pass "a non-root user cannot read the private key"
fi

# ── 5. cert-validator still reads it (same image, mount and env as the template) ───
if docker run --rm -v "$ID:/etc/letsencrypt/live:ro" \
     -v "$repo/roles/la-compose/templates/cert-validator.sh:/scripts/cert-validator.sh:ro" \
     -e SSL_CERT_DIR="/etc/letsencrypt/live/$DOMAIN" -e SSL_CERT_FILE=fullchain.pem -e SSL_KEY_FILE=privkey.pem \
     --entrypoint /bin/sh "$OPENSSL_IMAGE" /scripts/cert-validator.sh > "$T/validator.log" 2>&1; then
  pass "cert-validator accepts the 0600 key"
else
  tail -20 "$T/validator.log"; bad "cert-validator rejects the extracted certificate/key"
fi

# ── 6. nginx starts and serves TLS with it ─────────────────────────────────────────
cat > "$T/tls.conf" <<CONF
server {
  listen 443 ssl;
  server_name _;
  ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
  location / { return 200 "tls-ok\n"; }
}
CONF
docker run -d --name "$ID-nginx" -v "$ID:/etc/letsencrypt/live:ro" \
  -v "$T/tls.conf:/etc/nginx/conf.d/default.conf:ro" "$NGINX_IMAGE" >/dev/null
body=""
for _ in $(seq 1 20); do
  body=$(docker exec "$ID-nginx" curl -sk https://127.0.0.1/ 2>/dev/null) && [ -n "$body" ] && break
  sleep 0.5
done
if [ "$body" = "tls-ok" ]; then
  pass "nginx ($NGINX_IMAGE) serves TLS with the 0600 key"
else
  docker logs "$ID-nginx" 2>&1 | tail -10; bad "nginx did not serve TLS (got: '$body')"
fi

[ $fail -eq 0 ] && echo "ALL PASS: certs-init private key permissions"
exit $fail
