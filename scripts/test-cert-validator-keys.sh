#!/usr/bin/env bash
# run-tests: docker network
# cert-validator.sh warns, without failing, about ECDSA P-256 keys in the served chain
# (the server's own key or a CA's): browsers are retiring trust in P-256 CA keys. It runs
# the REAL script in the REAL image the compose pins (alpine/openssl, busybox awk) against
# throwaway chains: P-384 only (no warning), P-256 leaf under a P-384 CA (one warning),
# P-384 leaf under a P-256 CA (one warning), and RSA (no warning). Every case must still
# exit 0, because a warning must never keep nginx from starting.
set -euo pipefail
cd "$(dirname "$0")/.."
S=$PWD/roles/la-compose/templates/cert-validator.sh
IMG=alpine/openssl:$(sed -nE "s/.*alpine_openssl_version \| default\('([^']+)'\).*/\1/p" \
    roles/la-compose/templates/docker-compose/infrastructure/nginx.yml.j2 | head -n1)
[ "$IMG" != "alpine/openssl:" ] || { echo "FAIL: no alpine/openssl version in nginx.yml.j2"; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

# chain <name> <leaf: prime256v1|secp384r1|rsa> <ca: prime256v1|secp384r1>
chain() {
  local d=$W/$1; mkdir -p "$d"
  openssl ecparam -name "$3" -genkey -noout -out "$d/ca.key"
  openssl req -x509 -new -key "$d/ca.key" -subj "/CN=$1 CA" -days 90 -out "$d/ca.pem" \
    -addext basicConstraints=critical,CA:TRUE 2>/dev/null
  if [ "$2" = rsa ]; then
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$d/privkey.pem" 2>/dev/null
  else
    openssl ecparam -name "$2" -genkey -noout -out "$d/privkey.pem"
  fi
  openssl req -new -key "$d/privkey.pem" -subj "/CN=$1.example.org" -out "$d/leaf.csr"
  openssl x509 -req -in "$d/leaf.csr" -CA "$d/ca.pem" -CAkey "$d/ca.key" -days 90 \
    -out "$d/leaf.pem" 2>/dev/null
  cat "$d/leaf.pem" "$d/ca.pem" > "$d/fullchain.pem"
  chmod 644 "$d"/*.pem
}
run() {
  set +e
  out=$(docker run --rm -v "$W/$1:/certs:ro" -v "$S:/cv.sh:ro" \
        -e SSL_CERT_DIR=/certs -e SSL_CERT_FILE=fullchain.pem -e SSL_KEY_FILE=privkey.pem \
        --entrypoint /bin/sh "$IMG" /cv.sh 2>&1)
  rc=$?
  set -e
  [ "$rc" = 0 ] || fail "$1: rc=$rc (a key warning must not fail): $out"
}
warns() { grep -c '^\[WARN\] ECDSA P-256 key' <<< "$out" || true; }

chain p384 secp384r1 secp384r1
chain leaf256 prime256v1 secp384r1
chain ca256 secp384r1 prime256v1
chain rsa rsa secp384r1

run p384;    [ "$(warns)" = 0 ] || fail "p384: $out"
run leaf256; [ "$(warns)" = 1 ] || fail "leaf256: $out"
grep -q 'P-256 key in the certificate chain: CN *= *leaf256.example.org' <<< "$out" || fail "leaf256 subject: $out"
grep -q 'Checks passed with 1 warning' <<< "$out" || fail "leaf256 summary: $out"
run ca256;   [ "$(warns)" = 1 ] || fail "ca256: $out"
grep -q 'P-256 key in the certificate chain: CN *= *ca256 CA' <<< "$out" || fail "ca256 subject: $out"
run rsa;     [ "$(warns)" = 0 ] || fail "rsa: $out"

echo "OK: cert-validator warns about ECDSA P-256 keys without failing ($IMG)"
