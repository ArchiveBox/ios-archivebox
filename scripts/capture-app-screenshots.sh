#!/bin/bash
# Real headful XCTest capture. Run only on a disposable macOS CI runner.
set -euo pipefail
platform=${1:?Usage: capture-app-screenshots.sh iphone|ipad|macos|server OUTPUT_DIRECTORY smoke|full|gallery|servers|build}
output=${2:-build/screenshots/$platform}
mode=${3:-smoke}
case "$mode" in
  smoke) method=testLaunchScreenshot ;;
  full) method=testAllScreens ;;
  gallery) method=testGalleryScreens ;;
  servers)
    [[ "$platform" == iphone || "$platform" == macos ]] || exit 2
    : "${ARCHIVEBOX_TEST_SERVER:?}" "${ARCHIVEBOX_TEST_TOKEN:?}" "${ARCHIVEBOX_TEST_SECOND_SERVER:?}" "${ARCHIVEBOX_TEST_SECOND_TOKEN:?}"
    method=testServerSwitcher ;;
  build) [[ "$platform" == macos ]] || exit 2; method= ;;
  *) echo "Mode must be smoke, full, gallery, servers, or build (macOS only)." >&2; exit 2 ;;
esac
project=ArchiveBox.xcodeproj
class=ArchiveBoxScreenshotTests
mkdir -p "$output"
output=$(cd "$output" && pwd)
signing=(CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=)
case "$platform" in

  macos|server)
    scheme=ArchiveBoxMacScreenshots
    destination='platform=macOS'
    if [[ "$platform" == macos && -n "${ARCHIVEBOX_MAC_APP:-}" ]]; then
      # Compile XCTest on the same stable macOS/Xcode that runs it. The full
      # signed app was built separately with its required SDK; do not rebuild it.
      test -d "$ARCHIVEBOX_MAC_APP"
      codesign --verify --deep --strict "$ARCHIVEBOX_MAC_APP"
      cp ScreenshotTests/project.yml ScreenshotTests/ArchiveBoxScreenshotTests.swift "$output/"
      xcodegen generate --spec "$output/project.yml"
      project="$output/ArchiveBoxScreenshots.xcodeproj"
    else
    : "${DEVELOPER_ID_PROFILES:?}" "${DEVELOPER_ID_P12:?}" "${DEVELOPER_ID_PASSWORD:?}" "${RUNNER_TEMP:?}"
    credentials=$(mktemp -d "$RUNNER_TEMP/screenshot-credentials.XXXXXX")
    keychain="$credentials/signing.keychain-db"
    signing_spec=$(mktemp "$PWD/.screenshot-signing.XXXXXX.yml")
    cleanup() {
      security delete-keychain "$keychain" >/dev/null 2>&1 || true
      rm -rf "$credentials"
      rm -f "$signing_spec"
    }
    trap cleanup EXIT
    (umask 077; printf '%s' "$DEVELOPER_ID_P12" | /usr/bin/base64 --decode > "$credentials/signing.p12")
    profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
    mkdir -p "$profiles"
    printf '%s' "$DEVELOPER_ID_PROFILES" | /usr/bin/base64 --decode | tar -xzf - -C "$profiles"
    unset DEVELOPER_ID_PROFILES DEVELOPER_ID_P12
    security create-keychain -p "$DEVELOPER_ID_PASSWORD" "$keychain"
    security set-keychain-settings -lut 21600 "$keychain"
    security unlock-keychain -p "$DEVELOPER_ID_PASSWORD" "$keychain"
    security import "$credentials/signing.p12" -k "$keychain" -P "$DEVELOPER_ID_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$DEVELOPER_ID_PASSWORD" "$keychain" >/dev/null
    security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
    identity=$(security find-identity -v -p codesigning "$keychain" | awk '/"Developer ID Application:/ {print $2; exit}')
    [[ -n "$identity" ]] || { echo 'Developer ID Application identity missing' >&2; exit 1; }
    if [[ "$platform" == server ]]; then
      export ARCHIVEBOX_SIGNING_IDENTITY="$identity"
      bash ServerApp/build.sh
      export ARCHIVEBOX_SERVER_APP="$PWD/ServerApp/dist/ArchiveBox Server.app"
      scheme=ArchiveBoxServerScreenshots
      class=ServerScreenshotTests
      xcodegen generate
    else
    # Override signing only in the disposable CI project. Shipping entitlements remain intact.
    cat > "$signing_spec" <<YAML
include: project.yml
targets:
  ArchiveBoxMac:
    settings:
      base:
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: '$identity'
        DEVELOPMENT_TEAM: Q3VA4FKRSA
        PROVISIONING_PROFILE_SPECIFIER: ArchiveBox GitHub Developer ID
  ArchiveBoxMacShare:
    settings:
      base:
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: '$identity'
        DEVELOPMENT_TEAM: Q3VA4FKRSA
        PROVISIONING_PROFILE_SPECIFIER: ArchiveBox Share GitHub Developer ID
  ArchiveBoxMacSafari:
    settings:
      base:
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: '$identity'
        DEVELOPMENT_TEAM: Q3VA4FKRSA
        PROVISIONING_PROFILE_SPECIFIER: ArchiveBox Safari GitHub Developer ID
  ArchiveBoxMacWidgets:
    settings:
      base:
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: '$identity'
        DEVELOPMENT_TEAM: Q3VA4FKRSA
  ArchiveBoxMacScreenshots:
    settings:
      base:
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: '-'
        CODE_SIGNING_REQUIRED: NO
        DEVELOPMENT_TEAM: ''
schemes:
  ArchiveBoxMacScreenshots:
    test:
      config: Release
YAML
    xcodegen generate --spec "$signing_spec"
    signing=(-configuration Release)
    fi
    fi
    ;;
  iphone|ipad)
    scheme=ArchiveBoxScreenshots
    if [[ "$platform" == iphone ]]; then device_prefix=iPhone; else device_prefix=iPad; fi
    # CI prepares a clean device before capture. Reuse that
    # exact UDID so a second selection cannot accidentally boot another phone.
    device_id=${ARCHIVEBOX_SIMULATOR_UDID:-}
    if [[ -z "$device_id" ]]; then
      device_id=$(xcrun simctl list devices available -j | DEVICE_PREFIX="$device_prefix" node -e '
        let input=""; process.stdin.on("data", data => input += data); process.stdin.on("end", () => {
          const runtimes=Object.entries(JSON.parse(input).devices)
            .filter(([runtime]) => Number(runtime.match(/iOS-(\d+)/)?.[1]) >= 26)
            .sort(([a], [b]) => b.localeCompare(a, undefined, { numeric: true }));
          const device=runtimes.flatMap(([runtime, devices])=>devices.map(device=>({...device, runtime})))
            .find(device=>device.name.startsWith(process.env.DEVICE_PREFIX));
          if (!device) throw new Error(`No iOS 26+ ${process.env.DEVICE_PREFIX} simulator available`);
          process.stdout.write(device.udid);
        });')
    fi
    destination="platform=iOS Simulator,id=$device_id"
    if [[ "$platform" == iphone && -n "${ARCHIVEBOX_IPHONE_APP:-}" ]]; then
      test -d "$ARCHIVEBOX_IPHONE_APP"
      cp ScreenshotTests/project.yml ScreenshotTests/ArchiveBoxScreenshotTests.swift "$output/"
      xcodegen generate --spec "$output/project.yml"
      project="$output/ArchiveBoxScreenshots.xcodeproj"
      scheme=ArchiveBoxIPhoneScreenshots
      # Compile XCTest separately so it can run against the prebuilt app.
      xcodebuild -project "$project" -scheme "$scheme" \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$output/DerivedData" \
        "${signing[@]}" \
        ARCHIVEBOX_TEST_SERVER="${ARCHIVEBOX_TEST_SERVER:-}" \
        ARCHIVEBOX_TEST_SECOND_SERVER="${ARCHIVEBOX_TEST_SECOND_SERVER:-}" ARCHIVEBOX_TEST_SECOND_TOKEN="${ARCHIVEBOX_TEST_SECOND_TOKEN:-}" \
        ARCHIVEBOX_TEST_TOKEN="${ARCHIVEBOX_TEST_TOKEN:-}" build-for-testing
      # Give XCTest the built app so it can install it directly on the
      # prepared device without rebuilding against the runner's older SDK.
      runs=("$output"/DerivedData/Build/Products/"${scheme}"_*.xctestrun)
      [[ ${#runs[@]} == 1 && -f "${runs[0]}" ]]
      if [[ "$mode" == gallery ]]; then
        # Avoid competing with the Swift compiler while Safari establishes
        # its first loopback connection on the freshly booted simulator.
        xcrun simctl openurl "$device_id" "${ARCHIVEBOX_TEST_SERVER:?}/admin/login/"
        plutil -insert "$scheme.EnvironmentVariables.ARCHIVEBOX_SIMULATOR_UDID" -string "$device_id" "${runs[0]}"
      fi
      plutil -remove "$scheme.UseUITargetAppProvidedByTests" "${runs[0]}"
      plutil -insert "$scheme.DependentProductPaths.0" -string "$ARCHIVEBOX_IPHONE_APP" "${runs[0]}"
      plutil -insert "$scheme.UITargetAppPath" -string "$ARCHIVEBOX_IPHONE_APP" "${runs[0]}"
      plutil -insert "$scheme.UITargetAppBundleIdentifier" -string io.archivebox.ArchiveBox "${runs[0]}"
    else
      xcrun simctl bootstatus "$device_id" -b
    fi
    ;;
  *) echo "Unknown platform: $platform" >&2; exit 2 ;;
esac
if [[ "$mode" == build ]]; then
  xcodebuild -project "$project" -scheme ArchiveBoxMac \
    -destination "$destination" -derivedDataPath "$output/DerivedData" \
    "${signing[@]}" build
  app="$output/DerivedData/Build/Products/Release/ArchiveBox.app"
  codesign --verify --deep --strict "$app"
  ditto -c -k --sequesterRsrc --keepParent "$app" "$output/ArchiveBox.app.zip"
  exit 0
fi
if [[ "$platform" == macos ]]; then
  # Build outside the shipping app: gallery capture must not add app entitlements
  # or an alternate rendering path to the product being photographed.
  xcrun swiftc scripts/capture-mac-window.swift -o "$output/capture-mac-window"
  export ARCHIVEBOX_MAC_CAPTURE="$output/capture-mac-window"
fi
test_args=(-destination "$destination" -resultBundlePath "$output/Capture.xcresult"
  -parallel-testing-enabled NO -only-testing:"$scheme/$class/$method")
if [[ "$platform" == iphone && -n "${ARCHIVEBOX_IPHONE_APP:-}" ]]; then
  # Keep the xcresult and screenshot attachments, but avoid a ten-minute
  # simulator sysdiagnose after a failed UI assertion on CI.
  test_args=(-xctestrun "${runs[0]}" "${test_args[@]}" -collect-test-diagnostics never)
  test_action=test-without-building
else
  test_args=(-project "$project" -scheme "$scheme" -derivedDataPath "$output/DerivedData"
    "${test_args[@]}" "${signing[@]}"
    ARCHIVEBOX_MAC_APP="${ARCHIVEBOX_MAC_APP:-}"
    ARCHIVEBOX_MAC_CAPTURE="${ARCHIVEBOX_MAC_CAPTURE:-}"
    ARCHIVEBOX_SERVER_APP="${ARCHIVEBOX_SERVER_APP:-}"
    ARCHIVEBOX_TEST_SERVER="${ARCHIVEBOX_TEST_SERVER:-}"
    ARCHIVEBOX_TEST_SECOND_SERVER="${ARCHIVEBOX_TEST_SECOND_SERVER:-}" ARCHIVEBOX_TEST_SECOND_TOKEN="${ARCHIVEBOX_TEST_SECOND_TOKEN:-}" \
    ARCHIVEBOX_TEST_TOKEN="${ARCHIVEBOX_TEST_TOKEN:-}")
  test_action=test
fi
result=0
xcodebuild "${test_args[@]}" "$test_action" || {
    result=$?
    # Distinguish an app assertion from a stopped server or an exhausted runner.
    uptime
    sysctl hw.memsize hw.ncpu
    sysctl vm.swapusage
    memory_pressure -Q || true
    ps -A -o pid,ppid,%cpu,%mem,comm | sort -nr -k3 | head -20 || true
    if [[ -n "${ARCHIVEBOX_TEST_SERVER:-}" ]]; then
      curl --fail --silent --show-error --max-time 15 \
        "$ARCHIVEBOX_TEST_SERVER/api/v1/openapi.json" -o /dev/null || true
    fi
  }
# Earlier named captures are still valid when a later UI assertion fails.
# Export them before returning the test failure so CI can publish those images
# without turning the failed test green.
xcrun xcresulttool export attachments --path "$output/Capture.xcresult" --output-path "$output/attachments"
exit "$result"
