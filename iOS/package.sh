#!/bin/bash
# Produce a device build suitable for signing later. This does not select an Apple account or install to a device.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -project iOS/Liny.xcodeproj -scheme Liny -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath .build/ios/device CODE_SIGNING_ALLOWED=NO build
app=".build/ios/device/Build/Products/Release-iphoneos/Liny.app"
plist="$app/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw "$plist")"
build="$(plutil -extract CFBundleVersion raw "$plist")"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == "cn.laolin.minicode.ios" ]]
[[ "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$plist")" == "iPhoneOS" ]]
[[ "$(plutil -extract UIDeviceFamily.0 raw "$plist")" == "1" ]]
[[ -n "$(plutil -extract NSCameraUsageDescription raw "$plist")" ]]
[[ -n "$(plutil -extract NSLocalNetworkUsageDescription raw "$plist")" ]]
[[ -f "$app/Assets.car" && ! -d "$app/_CodeSignature" && ! -d "$app/PlugIns" ]]
xcrun lipo "$app/Liny" -verify_arch arm64
if LC_ALL=C grep -aEq '127\.0\.0\.1:18973|reset-test-device|local-relay' "$app/Liny"; then
    echo "Release build contains simulator settings" >&2
    exit 1
fi
mkdir -p .dist
name="Liny-iPhone-$version-$build-unsigned.ipa"
work="$(mktemp -d "$PWD/.build/ios/ipa.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/Payload"
ditto --noextattr --noqtn --norsrc "$app" "$work/Payload/Liny.app"
(cd "$work" && /usr/bin/zip -q -r -y "$name" Payload && /usr/bin/unzip -tq "$name")
mv "$work/$name" ".dist/$name"
(cd .dist && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
