#!/usr/bin/env bash
# Builds the app and installs it on a connected iPhone.
#
#   DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh [device-udid]
#
# Prerequisites: Xcode installed and selected, the iPhone connected and
# trusted, Developer Mode on, and the Apple ID signed into Xcode's Accounts.
# The free personal team re-signs every 7 days; rerun this script (or
# scripts/resign.sh) before the profile expires.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="${1:-}"

if ! xcodebuild -version 2>/dev/null | head -1 | grep -q "^Xcode"; then
  if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    echo "xcodebuild is using CommandLineTools, not Xcode." >&2
    echo "either run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
    echo "or export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer" >&2
    exit 1
  fi
fi

if [[ -z "${DEVELOPMENT_TEAM:-}" ]]; then
  echo "set DEVELOPMENT_TEAM to your 10-character team id" >&2
  echo "Xcode → Settings → Accounts shows it at the end of the team row" >&2
  exit 1
fi

if [[ -z "$device" ]]; then
  device="$(xcrun devicectl list devices 2>/dev/null \
    | awk '/connected|available/ && /iPhone|iPad/ {print $3; exit}')"
fi
if [[ -z "$device" ]]; then
  echo "no connected iPhone found; pass its UDID as the first argument" >&2
  xcrun devicectl list devices >&2 || true
  exit 1
fi

cd "$root/ios"
spec="project.yml"
if [[ "${FOCUS_SCREEN_TIME:-0}" == "1" ]]; then
  spec="project-screen-time.yml"
  echo "FOCUS_SCREEN_TIME=1: the Family Controls entitlement needs a paid Apple Developer Program team." >&2
fi
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen is required (brew install xcodegen)" >&2
  exit 1
fi
xcodegen generate --spec "$spec"

# Release by default: the device build runs optimized Swift, which matters
# for the per-frame Markdown/streaming path. Override with CONFIGURATION=Debug.
configuration="${CONFIGURATION:-Release}"
xcodebuild \
  -project BnoteMobile.xcodeproj \
  -scheme BnoteMobile \
  -configuration "$configuration" \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  CODE_SIGN_STYLE=Automatic \
  build

app="$root/ios/build/Build/Products/${configuration}-iphoneos/bnote.app"
if [[ ! -d "$app" ]]; then
  echo "build finished but $app is missing" >&2
  exit 1
fi

xcrun devicectl device install app --device "$device" "$app"
echo "installed on $device; first launch needs Settings → General → VPN & Device Management → trust the developer certificate"
