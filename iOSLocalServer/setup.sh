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
export DATA_DIR="$PWD" MALLOC_ARENA_MAX=2
if [ "${2:-}" = runner ]; then
    # Favor interactive requests over the runner on the single guest CPU.
    exec nice -n 15 archivebox run --daemon >>logs/worker_runner.log 2>&1
fi
if [ "$1" = --prepare ]; then
    stty -echo -onlcr
    export CSRF_TRUSTED_ORIGINS=""
    test ! -e index.sqlite3
    gzip -dc /mnt/archivebox/index.sqlite3.gz > index.sqlite3
    mkdir -p logs archive sources users
else
    test -s index.sqlite3
fi
exec uv run --no-project --python /venv/bin/python python -u /mnt/archivebox/server.py "$1"
