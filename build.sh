#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="/Applications/Open AG Patcher.app"
BIN_NAME="Open AG Patcher"
VERSION="2.2.0"
BUILD_NUM="220"

cd "$SCRIPT_DIR"

package_app() {
    local bin_src="$1"
    local out_app="$2"

    rm -rf "$out_app"
    mkdir -p "$out_app/Contents/MacOS" "$out_app/Contents/Resources"

    cp "$bin_src" "$out_app/Contents/MacOS/$BIN_NAME"
    chmod +x "$out_app/Contents/MacOS/$BIN_NAME"
    strip -x "$out_app/Contents/MacOS/$BIN_NAME" || true

    if [[ -f "$SCRIPT_DIR/icon.icns" ]]; then
        cp "$SCRIPT_DIR/icon.icns" "$out_app/Contents/Resources/icon.icns"
    fi

    cat > "$out_app/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>Open AG Patcher</string>
	<key>CFBundleExecutable</key>
	<string>Open AG Patcher</string>
	<key>CFBundleIconFile</key>
	<string>icon.icns</string>
	<key>CFBundleIdentifier</key>
	<string>com.avencores.openagpatcher.gui</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Open AG Patcher</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD_NUM}</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
</dict>
</plist>
EOF

    codesign --force --deep --sign - "$out_app"
    codesign -vv --strict "$out_app"
}

if [[ "${1:-}" == "--release-archives" ]]; then
    DIST_DIR="$SCRIPT_DIR/dist"
    rm -rf "$DIST_DIR"
    mkdir -p "$DIST_DIR"

    echo "[*] Building arm64 release binary..."
    swift build -c release --triple arm64-apple-macosx13.0 --product OpenAGPatcher
    ARM_BIN="$SCRIPT_DIR/.build/arm64-apple-macosx/release/OpenAGPatcher"

    echo "[*] Building x86_64 release binary..."
    swift build -c release --triple x86_64-apple-macosx13.0 --product OpenAGPatcher
    X64_BIN="$SCRIPT_DIR/.build/x86_64-apple-macosx/release/OpenAGPatcher"

    echo "[*] Creating universal binary via lipo..."
    UNI_BIN="$DIST_DIR/OpenAGPatcher-universal"
    lipo -create "$ARM_BIN" "$X64_BIN" -output "$UNI_BIN"
    lipo -info "$UNI_BIN"

    for arch in arm64 x86_64 universal; do
        case "$arch" in
            arm64) src="$ARM_BIN" ;;
            x86_64) src="$X64_BIN" ;;
            universal) src="$UNI_BIN" ;;
        esac
        stage="$DIST_DIR/stage-$arch"
        mkdir -p "$stage"
        app="$stage/Open AG Patcher.app"
        echo "[*] Packaging macOS $arch bundle..."
        package_app "$src" "$app"
        zip_name="Open-AG-Patcher-v${VERSION}-macos-${arch}.zip"
        (cd "$stage" && ditto -c -k --sequesterRsrc --keepParent "Open AG Patcher.app" "$DIST_DIR/$zip_name")
        rm -rf "$stage"
    done
    rm -f "$UNI_BIN"

    (cd "$DIST_DIR" && shasum -a 256 Open-AG-Patcher-v${VERSION}-macos-*.zip > SHA256SUMS.txt)
    echo "[+] Release archives ready in $DIST_DIR:"
    ls -lh "$DIST_DIR"
    cat "$DIST_DIR/SHA256SUMS.txt"
    exit 0
fi

echo "[*] Building release binary..."
swift build -c release --product OpenAGPatcher

BUILT_BIN="$SCRIPT_DIR/.build/release/OpenAGPatcher"
if [[ ! -f "$BUILT_BIN" ]]; then
    echo "[x] Built binary not found at $BUILT_BIN"
    exit 1
fi

# Preserve icon if not already saved locally
if [[ ! -f "$SCRIPT_DIR/icon.icns" && -f "$APP_PATH/Contents/Resources/icon.icns" ]]; then
    cp "$APP_PATH/Contents/Resources/icon.icns" "$SCRIPT_DIR/icon.icns"
fi

echo "[*] Packaging $APP_PATH..."
package_app "$BUILT_BIN" "$APP_PATH"

echo "[+] Done! Bundle size:"
du -sh "$APP_PATH"
