#!/bin/sh
# Builds "Phone-O-Mac.app" (Apple Silicon + Intel) and dist/Phone-O-Mac-<version>.dmg.
#
# Without an Apple Developer ID the app is ad-hoc signed, and other people have
# to approve it by hand the first time. To sign and notarize instead:
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=phoneomac sh mac/build.sh
set -eu

VERSION=1.3.0
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIST="$ROOT/dist"
APP="$DIST/Phone-O-Mac.app"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

rm -rf "$APP" "$DIST/Phone-O-Mac-$VERSION.dmg"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

for arch in arm64 x86_64; do
  swiftc -swift-version 5 -O -target "$arch-apple-macos11.0" "$ROOT/mac/main.swift" "$ROOT/mac/mtp.swift" "$ROOT/mac/drive.swift" "$ROOT/mac/player.swift" -o "$WORK/$arch"
done
lipo -create "$WORK/arm64" "$WORK/x86_64" -output "$APP/Contents/MacOS/PhoneOMac"

cp "$ROOT/index.html" "$APP/Contents/Resources/"
swift "$ROOT/mac/icon.swift" "$WORK/AppIcon.iconset"
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Phone-O-Mac</string>
  <key>CFBundleDisplayName</key><string>Phone-O-Mac</string>
  <key>CFBundleIdentifier</key><string>io.github.satvik2131.phoneomac</string>
  <key>CFBundleExecutable</key><string>PhoneOMac</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF

if [ -n "${SIGN_ID:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
else
  codesign --force --sign - "$APP"
fi

mkdir "$WORK/dmg"
cp -R "$APP" "$WORK/dmg/"
ln -s /Applications "$WORK/dmg/Applications"
[ -n "${NOTARY_PROFILE:-}" ] || cp "$ROOT/mac/How to open.txt" "$WORK/dmg/"
hdiutil create -quiet -volname "Phone-O-Mac" -srcfolder "$WORK/dmg" -format UDZO "$DIST/Phone-O-Mac-$VERSION.dmg"

if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$DIST/Phone-O-Mac-$VERSION.dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DIST/Phone-O-Mac-$VERSION.dmg"
fi
echo "Built $DIST/Phone-O-Mac-$VERSION.dmg"
