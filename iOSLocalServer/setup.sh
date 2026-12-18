#!/bin/bash
set -euo pipefail
# kw-init can fall back to a RAM disk if ext4 fails to mount.
grep -qx 'upper=data' /run/kw-base || exit 1
source /opt/archivebox/env.sh
# Chrome makes a private profile and unpacks extensions for each crawl.
# Keep these disposable working files on Linux tmpfs so their metadata
# writes don't cross WebKit's disk socket. Saved personas stay on the collection disk.
mkdir -p -m 700 /tmp/archivebox "$HOME/data/tmp"
cd "$HOME/data"
export TMP_DIR=/tmp/archivebox BASE_URL="" ALLOWED_HOSTS=127.0.0.1 CSRF_TRUSTED_ORIGINS="$1"
export SERVER_SECURITY_MODE=safe-onedomain-nojsreplay WEB_CONCURRENCY=1
export SEARCH_BACKEND_ENGINE=ripgrep SEARCH_BACKEND_SONIC_ENABLED=False
export CHROME_PAGE_READY_TIMEOUT_MS=30000

# Leave plugin selection to ArchiveBox and the active persona. The server
# records any process-wide PLUGINS override on every new crawl.
export DATA_DIR="$PWD" MALLOC_ARENA_MAX=2
# The WebKit guest has a single virtual CPU and no hardware graphics
# device. Use the same software raster settings as the Windows guest.
export CHROME_ARGS_EXTRA='["--disable-gpu","--num-raster-threads=1"]'
export NODE_COMPILE_CACHE="$PWD/tmp/node-compile-cache"
if [ "${2:-}" = runner ]; then
    # Chromium inherits the runner priority, including during its startup deadline.
    exec archivebox run --daemon >>logs/worker_runner.log 2>&1
fi
test "$1" = --prepare
stty -echo -onlcr
export CSRF_TRUSTED_ORIGINS=""
test ! -e index.sqlite3
gzip -dc /mnt/archivebox/index.sqlite3.gz > index.sqlite3
mkdir -p logs archive sources users
exec uv run --no-project --python /venv/bin/python python -u /mnt/archivebox/server.py "$1"
