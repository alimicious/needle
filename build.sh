#!/bin/bash
# Builds Needle into ./build.
#   --universal  build for both Apple Silicon and Intel Macs (used for releases)
#   --install    copy the app to /Applications and launch it
# NEEDLE_SCRATCH=<dir> keeps SwiftPM's intermediate files there instead of in .build.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Needle"
DISPLAY_NAME="Needle"
BUNDLE_ID="com.alimicious.needle"
# A self-signed certificate in your Keychain. Signing every build with the same one keeps the
# "control Spotify" permission across updates; without it the build is signed ad hoc, and macOS
# asks for the permission again after every update.
IDENTITY="ShotShelf Code Signing"

VERSION=$(cat VERSION)
UNIVERSAL=false
INSTALL=false
for arg in "$@"; do
    case "$arg" in
        --universal) UNIVERSAL=true ;;
        --install) INSTALL=true ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

FLAGS=(-c release)
if $UNIVERSAL; then FLAGS+=(--arch arm64 --arch x86_64); fi
if [[ -n "${NEEDLE_SCRATCH:-}" ]]; then FLAGS+=(--scratch-path "$NEEDLE_SCRATCH"); fi
swift build "${FLAGS[@]}"
BIN=$(swift build "${FLAGS[@]}" --show-bin-path)

APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
# Drop debug symbols: they record the build machine's absolute source paths (home folder included).
strip -S -x "$APP/Contents/MacOS/$APP_NAME"

# The app draws its own icon; iconutil packs the sizes into an .icns.
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"
"$APP/Contents/MacOS/$APP_NAME" --iconset "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAppleEventsUsageDescription</key><string>Needle plays, pauses and scrubs Spotify or Apple Music, and shows the song that's playing.</string>
</dict>
</plist>
PLIST

if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
    # The Keychain occasionally refuses the first request, so try twice.
    codesign --force --sign "$IDENTITY" "$APP" || codesign --force --sign "$IDENTITY" "$APP"
else
    echo "No \"$IDENTITY\" certificate in the Keychain; signing ad hoc (the Spotify permission won't survive updates)." >&2
    codesign --force --sign - "$APP"
fi
echo "Built $APP ($VERSION, $(lipo -archs "$APP/Contents/MacOS/$APP_NAME"))"

if $INSTALL; then
    pkill -x "$APP_NAME" && sleep 1 || true
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP" /Applications/
    open "/Applications/$APP_NAME.app"
    echo "Installed to /Applications and launched"
fi
