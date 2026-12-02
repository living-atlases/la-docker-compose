#!/bin/bash
#
# host-reset-docker.sh --yes
#
# The 'Pre-Deploy Docker Cleanup' of a CI host (#42): stop docker, delete /var/lib/docker
# entirely (containers, images, networks, build cache), start it again and wait until it
# answers. The deploy that follows then starts from a docker as freshly installed. The
# portal's data under /data is not touched (its bind mounts and external volumes live
# there).
#
# Runs ON the host, as a user with sudo, sent by scripts/ci/on-host.sh. DESTRUCTIVE. The
# Jenkinsfile only sends it to hosts that match CLEAN_HOSTS_ALLOW_REGEX; this script
# refuses on its own as well: without --yes, and on a host whose compose dir says
# la_env=production (.bundle-meta.json; only a host the bundle render reached carries
# it, so on an Ansible-deployed one the allow-regex is the guard).
#
#   LA_CI_DATA_DIR        where the compose dir lives (default /data)
#   LA_CI_SLEEP           seconds for every pause (default: as before, 2-10; the test sets 0)
#   LA_CI_DOCKER_RETRIES  docker info attempts before the last restart (default 40, ~120 s)
set -eu

DATA="${LA_CI_DATA_DIR:-/data}"
[ "${1:-}" = "--yes" ] || { echo "host-reset-docker.sh: refusing to wipe /var/lib/docker on $(hostname) without --yes" >&2; exit 2; }
if grep -qs '"la_env": *"production"' "$DATA/docker-compose/.bundle-meta.json"; then
    echo "host-reset-docker.sh: $DATA/docker-compose says la_env=production; refusing on $(hostname)" >&2
    exit 3
fi
pause() { sleep "${LA_CI_SLEEP:-$1}"; }

echo "==> Pre-deploy Docker cleanup on $(hostname)"
echo "==> NUCLEAR Docker cleanup (simulating clean machine)"

if ! command -v docker >/dev/null 2>&1; then
    echo "  ⚠ Docker not installed, skipping cleanup"
    exit 0
fi

# 1. Stop Docker daemon AND socket to prevent auto-restart
echo "  - Stopping Docker daemon and socket..."
sudo systemctl stop docker.socket 2>/dev/null || true
sudo systemctl stop docker
pause 2

# 2. NUCLEAR: Remove ALL Docker state (simulates fresh install). This removes containers,
# images, networks, build cache BUT preserves the external volumes at /data/ (mysql,
# solr, etc).
echo "  - NUCLEAR: Removing /var/lib/docker/* (preserving external volumes in /data/)"
sudo rm -rf /var/lib/docker/*
echo "    ✓ Docker state completely removed"

# 3. Start Docker fresh (will reinitialize from scratch)
echo "  - Starting Docker daemon from clean state..."
sudo systemctl start docker
pause 5

# 4. Verify Docker is healthy with more retries (it takes longer after nuclear cleanup)
echo "  - Verifying Docker is ready..."
retry_count=0
max_retries="${LA_CI_DOCKER_RETRIES:-40}"
while [ "$retry_count" -lt "$max_retries" ]; do
    if sudo docker info >/dev/null 2>&1; then
        echo "    ✓ Docker is responding and healthy"
        break
    fi
    retry_count=$((retry_count + 1))
    if [ "$retry_count" -lt "$max_retries" ]; then
        echo "    Retry $retry_count/$max_retries, waiting for Docker..."
        pause 3
    fi
done

if [ "$retry_count" -eq "$max_retries" ]; then
    echo "ERROR: Docker not responding after nuclear cleanup (waited ~120s)"
    echo "  - one last restart attempt before giving up..."
    sudo systemctl restart docker 2>/dev/null || sudo systemctl start docker 2>/dev/null || true
    pause 10
    if sudo docker info >/dev/null 2>&1; then
        echo "    ✓ Docker recovered after final restart"
    else
        echo "  - dumping docker daemon state for diagnosis:"
        sudo systemctl status docker --no-pager 2>&1 | tail -n 20 || true
        sudo journalctl -u docker --no-pager -n 40 2>&1 || true
        exit 1
    fi
fi

# 5. Confirm clean state
echo "  - Confirming clean Docker state..."
container_count=$(sudo docker ps -a -q | wc -l)
image_count=$(sudo docker images -q | wc -l)
echo "    Containers: $container_count, Images: $image_count (clean state)"

echo "  ✓ NUCLEAR cleanup complete - Docker reinitialized from scratch"
