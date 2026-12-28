#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
app="$test_dir/IndicatorProbe.app"
mkdir -p "$app/Contents/MacOS"
cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.indicator-test.$(uuidgen)</string>
<key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundleName</key><string>IndicatorProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun swiftc Sources/Agent/IndicatorLauncher.swift Tests/IndicatorLauncherSelfCheck.swift -o "$test_dir/check"
cp "$test_dir/check" "$app/Contents/MacOS/Probe"
codesign --force --sign - "$app"
"$test_dir/check" "$app"
