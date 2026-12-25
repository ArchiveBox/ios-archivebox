#!/bin/bash
# Bootstrap a real, disposable ArchiveBox collection on a hosted screenshot runner.
set -euo pipefail
# Reuse ArchiveBox's existing screenshot-only setting before any CLI can own
# the runtime. Hosted-runner load should not decorate the app gallery; disk,
# memory, routing and security warnings remain enabled.
export UI_SCREENSHOT_HIDE_HIGH_LOAD_WARNING=1
umask 077
backend=${1:?Usage: start-screenshot-server.sh BACKEND_CHECKOUT FRESH_DATA_DIRECTORY}
data=${2:?Usage: start-screenshot-server.sh BACKEND_CHECKOUT FRESH_DATA_DIRECTORY}
backend=$(cd "$backend" && pwd)
mkdir -p "$data"
data=$(cd "$data" && pwd)
if [[ -n "$(ls -A "$data")" ]]; then
    echo "Screenshot data directory must be empty: $data" >&2
    exit 1
fi
port=${SCREENSHOT_SERVER_PORT:-5797}
export BASE_URL="http://127.0.0.1:$port" BIND_ADDR="127.0.0.1:$port"
export ARCHIVEBOX_TEST_SERVER="$BASE_URL"
export SCREENSHOT_USERNAME=archivebox-screenshots
export SCREENSHOT_PASSWORD
SCREENSHOT_PASSWORD=$(openssl rand -hex 24)
export SCREENSHOT_API_KEY_FILE="$data/api-key"
# Fail before populating the archive if another service owns this port.
uv run --no-sync --project "$backend" python - "$port" <<'PY'
import socket
import sys
with socket.socket() as sock:
    sock.bind(("127.0.0.1", int(sys.argv[1])))
PY
cd "$data"
abx() { uv run --no-sync --project "$backend" archivebox "$@"; }
abx init --quick
abx manage shell --no-imports -c '
import os
from pathlib import Path
from django.contrib.auth import get_user_model
from archivebox.api.models import APIToken
user = get_user_model().objects.create_superuser(username=os.environ["SCREENSHOT_USERNAME"], password=os.environ["SCREENSHOT_PASSWORD"])
Path(os.environ["SCREENSHOT_API_KEY_FILE"]).write_text(APIToken.objects.create(created_by=user).token)
'
abx persona create 'Research Browser'
# Match the main app screenshot collector: configure its real AI interface before startup.
opencode_port=$(uv run --no-sync --project "$backend" python - <<'PYPORT'
import socket
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PYPORT
)
# Use the built-in SQLite search backend for this disposable collection.
abx config --set SEARCH_BACKEND_ENGINE=sqlite SEARCH_BACKEND_SONIC_ENABLED=False SEARCH_BACKEND_SQLITE_ENABLED=True \
    PLUGINS= PDF_ENABLED=True OPENCODE_ENABLED=True "OPENCODE_PORT=$opencode_port"
abx manage shell --no-imports -c '
from archivebox.config.common import get_config
config = get_config()
assert config.OPENCODE_ENABLED is True, "The AI Agent must be enabled for capture"
assert config.SEARCH_BACKEND_ENGINE == "sqlite", "Crawls must use SQLite search"
assert config.SEARCH_BACKEND_SQLITE_ENABLED is True, "SQLite search must be enabled"
assert config.SEARCH_BACKEND_SONIC_ENABLED is False, "This collection uses SQLite search"
'
abx install opencode --binproviders=env,pnpm
if [[ -n "${SCREENSHOT_IMPORT:-}" ]]; then
    # Restore only the archived pages into this runner's fresh collection.
    # The API key, users, browser profiles and host tools stay on their own Mac.
    tar -xf "$SCREENSHOT_IMPORT"
    abx update --rescan --migrate-only
else
    # Install the full enabled plugin set so product screenshots show complete captures.
    abx install
    # Capture real public pages so the gallery shows useful saved content and its outputs.
    abx add --depth=0 --tag=space,science \
        https://science.nasa.gov/mission/voyager/spacecraft/ \
        https://science.nasa.gov/missions/webb/nasas-webb-takes-star-filled-portrait-of-pillars-of-creation/
fi
abx manage shell --no-imports -c '
from pathlib import Path
from archivebox.core.models import Snapshot, ArchiveResult
snapshots = list(Snapshot.objects.filter(status=Snapshot.StatusChoices.SEALED))
assert len(snapshots) == 2, f"Expected two complete snapshots, got {len(snapshots)}"
for snapshot in snapshots:
    for plugin in ("title", "wget", "singlefile", "screenshot", "pdf", "dom", "readability", "mercury"):
        assert ArchiveResult.objects.filter(snapshot=snapshot, plugin=plugin, status="succeeded").exists(), f"Missing {plugin} result for {snapshot.url}"
    # A sealed snapshot can still have failed plugins; check saved content before publishing images.
    for relative in ("singlefile/singlefile.html", "pdf/output.pdf", "readability/content.txt"):
        output = Path(snapshot.output_dir) / relative
        assert output.is_file() and output.stat().st_size > 0, f"Missing saved output: {output}"
    image = Path(snapshot.output_dir) / "screenshot" / "screenshot.png"
    assert image.is_file() and image.stat().st_size > 0, f"Missing screenshot image: {image}"
'
if [[ -n "${SCREENSHOT_EXPORT:-}" ]]; then
    # The snapshot indexes and saved files are portable. Never export the
    # database, credentials or collection configuration to an Actions artifact.
    COPYFILE_DISABLE=1 tar -cf "$SCREENSHOT_EXPORT" archive/users/*/snapshots
    exit 0
fi
server_pid=''
ready=0
complete=0
cleanup_failure() {
    if [[ "$complete" != 1 && -n "$server_pid" ]]; then
        for child in $(pgrep -P "$server_pid" || true); do kill "$child" 2>/dev/null || true; done
        kill "$server_pid" 2>/dev/null || true
    fi
}
trap cleanup_failure EXIT
# Keep the runner's tracking ID: GitHub cleans up the process tree at job end.
# nohup keeps this server available to subsequent steps after this shell exits.
server=(archivebox server "$BIND_ADDR")
if [[ -n "${ARCHIVEBOX_IPHONE_APP:-}" ]]; then
    # The two real crawls finished above. During Simulator boot serve their
    # pages with the same ASGI worker, freeing memory held by idle workers.
    server=(python -m archivebox.workers.http_server --host=127.0.0.1 --port="$port" --workers=1)
fi
nohup uv run --no-sync --project "$backend" "${server[@]}" \
    > "$data/server.log" 2>&1 < /dev/null &
server_pid=$!
printf '%s\n' "$server_pid" > "$data/server.pid"
for attempt in $(seq 1 60); do
    if ! kill -0 "$server_pid" 2>/dev/null; then
        echo 'ArchiveBox exited before readiness.' >&2
        tail -100 "$data/server.log" >&2
        exit 1
    fi
    if curl --fail --silent --max-time 2 "$BASE_URL/admin/login/" > /dev/null; then
        ready=1
        break
    fi
    sleep 1
done
if [[ "$ready" != 1 ]]; then
    echo 'ArchiveBox did not become ready within 60 checks.' >&2
    tail -100 "$data/server.log" >&2
    exit 1
fi
export ARCHIVEBOX_TEST_TOKEN
ARCHIVEBOX_TEST_TOKEN=$(cat "$SCREENSHOT_API_KEY_FILE")
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    printf '::add-mask::%s\n' "$ARCHIVEBOX_TEST_TOKEN"
fi
# Discovery uses the OpenAPI schema, so validate that endpoint before starting the app.
curl --fail --silent --show-error --max-time 15 \
    "$BASE_URL/api/v1/openapi.json" > "$data/openapi.json"
uv run --no-sync --project "$backend" python - "$data/openapi.json" <<'PY'
import json
import sys
schema = json.load(open(sys.argv[1]))
assert "archivebox" in schema["info"]["title"].lower()
for endpoint in ("/cli/add", "/auth/check_api_token"):
    assert any(path.endswith(endpoint) for path in schema["paths"]), endpoint
PY
# Validate the same authenticated API the native app consumes without logging the key.
curl --fail --silent --show-error --max-time 15 \
    -H "X-ArchiveBox-API-Key: $ARCHIVEBOX_TEST_TOKEN" \
    "$BASE_URL/api/v1/core/snapshots" > "$data/snapshots.json"
uv run --no-sync --project "$backend" python - "$data/snapshots.json" <<'PY'
import json
import sys
response = json.load(open(sys.argv[1]))
assert response["count"] == 2, response["count"]
snapshots = response["items"]
assert len(snapshots) == 2, f"Expected two API snapshots, got {len(snapshots)}"
assert all(snapshot["title"] for snapshot in snapshots), "Missing API snapshot titles"

# Home reads totals from a separate, asynchronously sampled endpoint.
# Check the real admin session and wait for the two saved captures there too.
import os
import time
import requests

server = os.environ["ARCHIVEBOX_TEST_SERVER"]
with requests.Session() as client:
    login = client.post(f"{server}/api/v1/auth/browser_session", json={},
                        headers={"X-ArchiveBox-API-Key": os.environ["ARCHIVEBOX_TEST_TOKEN"]}, timeout=15)
    login.raise_for_status()
    deadline = time.monotonic() + 15
    while True:
        progress = client.get(f"{server}/progress.json?poll=1&collection=1", timeout=15)
        progress.raise_for_status()
        totals = progress.json().get("collection")
        if totals is not None:
            break
        assert time.monotonic() < deadline, "Missing collection totals"
        time.sleep(1)
    assert totals["snapshots"] == len(snapshots) and totals["bytes"] > 0, totals
PY
for variable in ARCHIVEBOX_TEST_SERVER ARCHIVEBOX_TEST_TOKEN; do
    printf '%s=%s\n' "$variable" "${!variable}" >> "$data/connection.env"
    if [[ -n "${GITHUB_ENV:-}" ]]; then
        printf '%s=%s\n' "$variable" "${!variable}" >> "$GITHUB_ENV"
    fi
done
complete=1
echo "ArchiveBox screenshot server ready at $BASE_URL with two archived pages."
