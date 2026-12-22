#!/bin/bash
# Builds and signs LocalType.app.
set -e
cd "$(dirname "$0")"
identity="${SIGN_ID:--}"
signing=(--force --sign "$identity")
if [[ "${LOCALTYPE_DISTRIBUTION_SIGNING:-0}" == 1 ]]; then
  if [[ "$identity" == - ]]; then
    echo "Set SIGN_ID to a Developer ID Application identity for distribution." >&2
    exit 1
  fi
  signing+=(--options runtime --timestamp)
fi
./scripts/fetch-coreai.sh
swift build -c release
APP="${LOCALTYPE_APP_PATH:-LocalType.app}"
VERSION=$(cat VERSION)
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/release/LocalType "$APP/Contents/MacOS/"
mkdir -p "$APP/Contents/Frameworks"
cp Vendor/coreai/*.dylib "$APP/Contents/Frameworks/"
mkdir -p "$APP/Contents/Resources"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Vendor/coreai/LICENSE "$APP/Contents/Resources/LICENSE-LiteRT-LM"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.ramirobuisan.localtype</string>
<key>CFBundleName</key><string>LocalType</string>
<key>CFBundleExecutable</key><string>LocalType</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>CFBundleURLTypes</key><array><dict>
  <key>CFBundleURLName</key><string>LocalType settings</string>
  <key>CFBundleURLSchemes</key><array><string>localtype</string></array>
</dict></array>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>27.0</string>
<key>NSAppleEventsUsageDescription</key><string>Needed to insert suggestions.</string>
</dict></plist>
PL
# Drop debug symbols (they list build paths) before signing.
strip -S -x "$APP/Contents/MacOS/LocalType"
for library in "$APP/Contents/Frameworks/"*.dylib; do
  codesign "${signing[@]}" "$library"
done
codesign "${signing[@]}" "$APP"
echo "Built $APP"
