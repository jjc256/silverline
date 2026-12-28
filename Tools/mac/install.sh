#!/bin/sh
# Builds Silverline for this Mac and installs it in /Applications.
# Usage: DEVELOPMENT_TEAM=<team id> SILVERLINE_BUNDLE_ID=<bundle id> Tools/mac/install.sh [version] [build]
# Use the iPhone app's team and bundle ID, so Google sign-in works for both. With a free Apple
# account the signature lasts 7 days; run this again to renew it. The library is kept.
set -eu
cd "$(dirname "$0")/../.."
: "${DEVELOPMENT_TEAM:?Set your Apple development team ID}" "${SILVERLINE_BUNDLE_ID:?Set the bundle ID of the iPhone app}"
build="${BUILD_DIR:-${TMPDIR:-/tmp}/silverline-mac}"
mkdir -p "$build"
set -- "${1:-}" "${2:-}"
if ! xcodebuild -project FilmCamera.xcodeproj -scheme Silverline -configuration Release \
  -destination "platform=macOS,variant=Mac Catalyst,arch=arm64" -derivedDataPath "$build" \
  ${PACKAGES_DIR:+-clonedSourcePackagesDirPath "$PACKAGES_DIR"} \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" SILVERLINE_BUNDLE_ID="$SILVERLINE_BUNDLE_ID" CODE_SIGN_STYLE=Automatic \
  ${1:+MARKETING_VERSION="$1"} ${2:+CURRENT_PROJECT_VERSION="$2"} build > "$build/build.log" 2>&1; then
  grep -E "error:" "$build/build.log" | sort -u >&2
  exit 1
fi
app="$build/Build/Products/Release-maccatalyst/Silverline.app"
codesign --verify --deep --strict "$app"
if ps -axo comm= | grep -q '^/Applications/Silverline.app/'; then
  echo "Built. Quit Silverline, then run this again to install it." >&2
  exit 1
fi
# Never replace another app that happens to have this name.
old="/Applications/Silverline.app/Contents/Info.plist"
if [ -e /Applications/Silverline.app ] && [ "$(plutil -extract CFBundleIdentifier raw "$old" 2>/dev/null)" != "$SILVERLINE_BUNDLE_ID" ]; then
  echo "/Applications/Silverline.app is a different app. Move it, then run this again." >&2
  exit 1
fi
rm -rf /Applications/Silverline.app
ditto "$app" /Applications/Silverline.app
echo "Installed Silverline $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist"). Signed until $(security cms -D -i "$app/Contents/embedded.provisionprofile" 2>/dev/null | plutil -extract ExpirationDate raw - 2>/dev/null || echo unknown)."
