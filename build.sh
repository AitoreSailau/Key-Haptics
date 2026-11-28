#!/bin/bash
# Builds a universal (Apple Silicon + Intel) KeyHaptics.app into ./build
#
# Optional environment:
#   SIGN_IDENTITY  codesign identity (name or SHA-1 of a certificate). Default: ad-hoc ("-").
#                  The self-updater only works for builds signed with a stable identity.
#   KEYCHAIN       keychain that holds SIGN_IDENTITY (default: the usual search list)
#   VERSION        e.g. 1.2 - written into the app's Info.plist (CI sets it from the git tag)
#   BUILD_NUMBER   CFBundleVersion (default: VERSION)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/KeyHaptics.app"
SIGN="${SIGN_IDENTITY:--}"
rm -rf build
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -target arm64-apple-macos12.0  main.swift Updater.swift -o build/kh_arm
swiftc -O -swift-version 5 -target x86_64-apple-macos12.0 main.swift Updater.swift -o build/kh_x86
lipo -create build/kh_arm build/kh_x86 -output "$APP/Contents/MacOS/KeyHaptics"
rm build/kh_arm build/kh_x86

cp Info.plist "$APP/Contents/Info.plist"
if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-$VERSION}" "$APP/Contents/Info.plist"
fi

codesign --force --sign "$SIGN" ${KEYCHAIN:+--keychain "$KEYCHAIN"} "$APP"
codesign --verify --strict "$APP"

echo "Built: $(pwd)/$APP"
if [ "$SIGN" = "-" ]; then
  echo "Signed ad-hoc: auto-update is disabled for this build"
else
  codesign -d -r- "$APP" 2>&1 | grep '^designated' || true
fi
