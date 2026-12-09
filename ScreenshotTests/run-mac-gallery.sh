#!/bin/bash
set -euo pipefail

output=build/screenshots/macos
directory=$(mktemp -d "${TMPDIR:-/tmp}/archivebox-capture.XXXXXX")

# Capture from the GitHub job shell, which has Screen Recording permission.
# The sandboxed XCTest runner may connect to localhost, but cannot write here.
python3 -u ScreenshotTests/mac-gallery-broker.py "$output/capture-mac-window" "$directory" &
worker=$!
trap 'kill "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true; rm -rf "$directory"' EXIT
for ((i=0; i<50; ++i)); do
  [[ -f "$directory/ready" ]] && break
  kill -0 "$worker" 2>/dev/null || exit 1
  sleep 0.1
done
if [[ ! -f "$directory/ready" ]]; then echo 'Native window broker did not start' >&2; exit 1; fi
read -r port token < "$directory/ready"
TEST_RUNNER_ARCHIVEBOX_MAC_CAPTURE_URL="http://127.0.0.1:$port/capture" \
TEST_RUNNER_ARCHIVEBOX_MAC_CAPTURE_TOKEN="$token" \
  bash scripts/capture-app-screenshots.sh macos "$output" gallery
