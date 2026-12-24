#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${1:-release}"

stamp_macos_sdk_version() {
    local binary="$1"
    local sdk_version
    sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
    xcrun vtool -set-build-version macos 14.0 "$sdk_version" -replace -output "$binary" "$binary"
}

if [[ "$CONFIGURATION" != "debug" && "$CONFIGURATION" != "release" ]]; then
    echo "Usage: $0 [debug|release]" >&2
    exit 2
fi

swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --product Neatelle
BIN_PATH="$(swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --show-bin-path)"
EXECUTABLE="$BIN_PATH/Neatelle"

if [[ ! -x "$EXECUTABLE" ]]; then
    echo "Neatelle executable not found: $EXECUTABLE" >&2
    exit 1
fi

APP_PATH="$ROOT/dist/Neatelle.app"
STAGING_PATH="$ROOT/dist/Neatelle-staging.app"
CONTENTS="$STAGING_PATH/Contents"

rm -rf "$STAGING_PATH"
mkdir -p "$CONTENTS/MacOS"
cp "$EXECUTABLE" "$CONTENTS/MacOS/Neatelle"
stamp_macos_sdk_version "$CONTENTS/MacOS/Neatelle"
mkdir -p "$CONTENTS/Resources"
ICON_RENDERER="$(mktemp -t neatelle-icon-renderer.XXXXXX)"
trap 'rm -f "$ICON_RENDERER"' EXIT
clang++ -std=c++23 -O2 "$ROOT/Sources/NeatelleIcon/IconRenderer.cpp" \
    -framework CoreGraphics -framework CoreFoundation -framework ImageIO \
    -o "$ICON_RENDERER"
"$ICON_RENDERER" --icns "$CONTENTS/Resources/Neatelle.icns"
rm -f "$ICON_RENDERER"
# macOS 14+ already ships byte-identical STIX Two Text variable fonts in
# /System/Library/Fonts/Supplemental/, so do not duplicate them in the bundle.
if [[ "$CONFIGURATION" == "release" ]]; then
    /usr/bin/strip -x "$CONTENTS/MacOS/Neatelle"
fi

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Neatelle</string>
    <key>CFBundleDisplayName</key>
    <string>Neatelle</string>
    <key>CFBundleIdentifier</key>
    <string>com.sinamombeiny.neatelle</string>
    <key>CFBundleExecutable</key>
    <string>Neatelle</string>
    <key>CFBundleIconFile</key>
    <string>Neatelle.icns</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSEnvironment</key>
    <dict>
        <key>MallocAggressiveMadvise</key>
        <string>1</string>
        <key>MallocLargeCache</key>
        <string>0</string>
    </dict>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${NEATELLE_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Neatelle Dev"'; then
        SIGN_IDENTITY="Neatelle Dev"
    elif security find-identity -v -p codesigning 2>/dev/null | grep -q 'Apple Development'; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')"
    else
        SIGN_IDENTITY="-"
    fi
fi

/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$STAGING_PATH"
rm -rf "$APP_PATH"
mv "$STAGING_PATH" "$APP_PATH"
if [[ "${CI:-}" == "true" ]]; then
    echo "Created $APP_PATH"
else
    /usr/bin/open "$APP_PATH"
    echo "Opened $APP_PATH"
fi
