#!/bin/bash
#
# host-clean.sh --yes
#
# CLEAN_MACHINE on one CI host (the 'Clean machines' stage, #42): stop and remove the
# portal's containers and its small external datastores, prune docker, wipe /data, and
# leave docker installed with its images, so the next deploy is a cold install that does
# not download every image again.
#
# Runs ON the host, as a user with sudo, sent by scripts/ci/on-host.sh. DESTRUCTIVE: it
# deletes everything under /data. The Jenkinsfile only sends it to hosts that match
# CLEAN_HOSTS_ALLOW_REGEX; this script refuses on its own as well:
#   - without --yes (so running it by mistake does nothing);
#   - on a host whose compose dir says la_env=production (.bundle-meta.json). Only a
#     host the bundle render reached carries that file: on an Ansible-deployed one this
#     check sees nothing, and the allow-regex is the guard.
#
# Kept on purpose: /data/lost+found, /data/var-lib-containerd (the volume cache), the
# docker images and the docker packages. /etc/docker/*.json goes, daemon.json included,
# whatever the note at the end says: the deploy's docker role writes it again.
#
#   LA_CI_DATA_DIR   the directory to wipe (default /data; the test points it elsewhere)
#   LA_CI_SLEEP      seconds for every pause (default: as before, 1-5; the test sets 0)
set -eu

DATA="${LA_CI_DATA_DIR:-/data}"
[ "${1:-}" = "--yes" ] || { echo "host-clean.sh: refusing to wipe $DATA on $(hostname) without --yes" >&2; exit 2; }
if grep -qs '"la_env": *"production"' "$DATA/docker-compose/.bundle-meta.json"; then
    echo "host-clean.sh: $DATA/docker-compose says la_env=production; refusing to wipe $(hostname)" >&2
    exit 3
fi

echo "==> Cleaning on $(hostname)"

# 1. Stop and clean Docker state (keep images for speed)
if command -v docker >/dev/null 2>&1; then
    echo "Cleaning Docker state (preserving images for cache)..."

    # Stop all running containers
    if [ -d "$DATA/docker-compose" ]; then
        echo "  - Stopping compose containers..."
        sudo find "$DATA/docker-compose" -maxdepth 2 -name "docker-compose.yml" -execdir docker compose down -v \; </dev/null || true
    fi

    # Remove phantom containers in terminal states (prevents accumulation)
    echo "  - Removing exited and created containers..."
    sudo docker ps -aq -f 'status=exited' | xargs -r sudo docker rm -f 2>/dev/null || true
    sudo docker ps -aq -f 'status=created' | xargs -r sudo docker rm -f 2>/dev/null || true

    # CLEAN_MACHINE must truly wipe the datastores: `docker compose down -v` does NOT
    # remove external:true volumes, so la_mysql-data / la_mongodb-data / la_ala-i18n-data
    # persisted across "clean" deploys (emmet stayed 0900 since 2026-02, masking
    # schema/init changes). Force-remove them here. Scoped to these small auth/i18n
    # datastores by name; solr/cassandra volumes (other names / hosts) are intentionally
    # NOT wiped to avoid an expensive re-index.
    echo "  - Force-removing external datastore volumes (mysql/mongo/i18n)..."
    sudo docker rm -f la_mysql la_mongodb la_ala-i18n 2>/dev/null || true
    sudo docker volume rm -f la_mysql-data la_mongodb-data la_ala-i18n-data 2>/dev/null || true

    # Clean BuildKit cache and dangling resources
    echo "  - Pruning BuildKit cache..."
    sudo docker builder prune -af 2>/dev/null || true

    echo "  - Pruning dangling images, volumes, and networks..."
    sudo docker system prune -f --volumes 2>/dev/null || true

    # Restart Docker to ensure clean state
    echo "  - Restarting Docker daemon..."
    sudo systemctl restart docker containerd 2>/dev/null || true
    sleep "${LA_CI_SLEEP:-2}"
fi

# 2. Kill unattended-upgrades (safe: CI nodes are being wiped anyway)
echo "  - Stopping unattended-upgrades if running..."
sudo systemctl stop unattended-upgrades 2>/dev/null || true
sudo pkill -9 -x unattended-upgrades 2>/dev/null || true
# Wait for dpkg lock-frontend to be released (max 2 min).
# flock rc=0 means lock acquired (free), rc=1 means locked.
i=0
while ! sudo flock --nonblock /var/lib/dpkg/lock-frontend true 2>/dev/null; do
    i=$((i+1))
    echo "  - dpkg lock held, waiting... (${i}/24)"
    if [ "$i" -ge 24 ]; then echo "ERROR: dpkg lock busy for too long"; exit 1; fi
    sleep "${LA_CI_SLEEP:-5}"
done
echo "  - dpkg lock free, continuing"

# 3. Wipe /data (preserving lost+found and var-lib-containerd for volume caching)
if [ -d "$DATA" ]; then
    echo "Cleaning $DATA directory..."
    sudo find "$DATA" -mindepth 1 -maxdepth 1 -not -name lost+found -not -name var-lib-containerd -print -exec rm -rf -- {} + || true
fi

# 4. Clean docker config but keep images and daemon settings for idempotence
echo "Cleaning Docker config directories..."
sudo rm -rf /etc/docker/certs.d /etc/docker/*.json /etc/systemd/system/docker.service.d || true
sudo rm -f /var/run/docker.sock || true

# 5. Recreate Docker socket for API connectivity
echo "  - Recreating Docker socket..."
sudo systemctl restart docker.socket 2>/dev/null || true
sleep "${LA_CI_SLEEP:-1}"

# Note: NOT removing the Docker packages: this preserves the Docker installation for
# faster playbook runs. (/etc/docker/*.json above does take daemon.json.)
