#!/bin/bash
set -euo pipefail

output=build/screenshots/macos
directory=$(mktemp -d "${TMPDIR:-/tmp}/archivebox-capture.XXXXXX")

capture_requests() {
  local request base status child=
  trap 'if [[ -n "$child" ]]; then kill "$child" 2>/dev/null || true; fi; exit 0' TERM
  while :; do
    for request in "$directory"/*.request; do
      [[ -f "$request" ]] || continue
      base=${request%.request}
      # The gallery script compiles this helper before it starts XCTest.
      "$output/capture-mac-window" "$base.png" >"$base.log" 2>&1 &
      child=$!
      if wait "$child"; then status=0; else status=$?; fi
      child=
      cat "$base.log"
      rm "$request"
      printf '%s\n' "$status" >"$base.status.tmp"
      mv "$base.status.tmp" "$base.status"
    done
    sleep 0.1
  done
}

# Capture from the GitHub job shell, which has Screen Recording permission.
# XCTest still drives the shipping app and waits for each real window PNG.
capture_requests &
worker=$!
trap 'kill "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true; rm -rf "$directory"' EXIT
TEST_RUNNER_ARCHIVEBOX_MAC_CAPTURE_REQUESTS="$directory" bash scripts/capture-app-screenshots.sh macos "$output" gallery
