#!/bin/bash
set -euo pipefail
# kw-init can fall back to a RAM disk if ext4 fails to mount.
grep -qx 'upper=data' /run/kw-base || exit 1
source /opt/archivebox/env.sh
mkdir -p "$HOME/data/tmp"
cd "$HOME/data"
export TMP_DIR="$PWD/tmp" BASE_URL="" ALLOWED_HOSTS=127.0.0.1 CSRF_TRUSTED_ORIGINS="$1"
export SERVER_SECURITY_MODE=safe-onedomain-nojsreplay WEB_CONCURRENCY=1
export SEARCH_BACKEND_ENGINE=ripgrep SEARCH_BACKEND_SONIC_ENABLED=False
export CHROME_PAGE_READY_TIMEOUT_MS=30000

# On a single virtual CPU, a second Chromium often fails to start before
# the crawl deadline. Save the original page, its assets and searchable text
# by default. An explicit plugin selection still belongs to the crawl.
export PLUGINS=wget,htmltotext
version=$(cat /opt/archivebox/version)
IFS= read -r password
if [ ! -f index.sqlite3 ] || [ "$(cat .archivebox_version 2>/dev/null || true)" != "$version" ]; then
    echo 'ARCHIVEBOX_STARTUP Preparing your collection…'
    # Existing collections always keep their own index. Let ArchiveBox create
    # the administrator, machine, signing key and persona on this device.
    if [ ! -e index.sqlite3 ]; then
        test -n "$password"
        gzip -dc /mnt/archivebox/index.sqlite3.gz > index.sqlite3
        ADMIN_USERNAME=admin ADMIN_PASSWORD="$password" archivebox init </dev/null
    else
        archivebox init </dev/null
    fi
    printf '%s\n' "$version" > .archivebox_version
fi
unset password
echo 'ARCHIVEBOX_STARTUP Starting ArchiveBox…'
echo 'ARCHIVEBOX_SERVER_START'
# On WebKit the supervisor's own Python imports exceed the CLI's five-second
# readiness deadline. The app owns the VM lifecycle, so launch the same two
# ArchiveBox workers directly and end the guest session if either exits.
export DATA_DIR="$PWD" MALLOC_ARENA_MAX=2
uv run --no-project --python /venv/bin/python python -m archivebox.workers.http_server \
    --host=127.0.0.1 --port=5797 >>logs/worker_uvicorn.log 2>&1 &
# On a single CPU, importing Django twice concurrently delays both the
# first request and Chrome recovery. Let the web worker finish loading first.
IFS= read -r ready
test "$ready" = ready
# Keep the background runner from competing with interactive HTTP requests
# on the only guest CPU, especially during its own Django startup.
nice -n 15 archivebox run --daemon >>logs/worker_runner.log 2>&1 &
wait -n
