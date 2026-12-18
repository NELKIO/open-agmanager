#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="/Applications/Open AGManager.app"
BIN_NAME="Open AGManager"
VERSION="2.2.0"
BUILD_NUM="220"

cd "$SCRIPT_DIR"

package_app() {
    local bin_src="$1"
    local out_app="$2"
    local pty_src="${3:-}"
    local pool_src="${4:-}"

    rm -rf "$out_app"
    mkdir -p "$out_app/Contents/MacOS" "$out_app/Contents/Resources" "$out_app/Contents/Helpers"

    cp "$bin_src" "$out_app/Contents/MacOS/$BIN_NAME"
    chmod +x "$out_app/Contents/MacOS/$BIN_NAME"
    strip -x "$out_app/Contents/MacOS/$BIN_NAME" || true

    if [[ -n "$pty_src" && -f "$pty_src" ]]; then
        cp "$pty_src" "$out_app/Contents/Helpers/agy-pty"
        chmod +x "$out_app/Contents/Helpers/agy-pty"
        strip -x "$out_app/Contents/Helpers/agy-pty" || true
    fi

    if [[ -n "$pool_src" && -f "$pool_src" ]]; then
        cp "$pool_src" "$out_app/Contents/Helpers/agy-pool"
        chmod +x "$out_app/Contents/Helpers/agy-pool"
        strip -x "$out_app/Contents/Helpers/agy-pool" || true
    fi

    if [[ -f "$SCRIPT_DIR/icon.icns" ]]; then
        cp "$SCRIPT_DIR/icon.icns" "$out_app/Contents/Resources/icon.icns"
    fi

    cat > "$out_app/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDisplayName</key>
	<string>Open AGManager</string>
	<key>CFBundleExecutable</key>
	<string>Open AGManager</string>
	<key>CFBundleIconFile</key>
	<string>icon.icns</string>
	<key>CFBundleIdentifier</key>
	<string>com.nelkio.openagmanager.gui</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Open AGManager</string>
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

    echo "[*] Building arm64 release binaries..."
    swift build -c release --triple arm64-apple-macosx13.0 --product OpenAGManager
    swift build -c release --triple arm64-apple-macosx13.0 --product agy-pty
    swift build -c release --triple arm64-apple-macosx13.0 --product agy-pool
    ARM_BIN="$SCRIPT_DIR/.build/arm64-apple-macosx/release/OpenAGManager"
    ARM_PTY="$SCRIPT_DIR/.build/arm64-apple-macosx/release/agy-pty"
    ARM_POOL="$SCRIPT_DIR/.build/arm64-apple-macosx/release/agy-pool"

    echo "[*] Building x86_64 release binaries..."
    swift build -c release --triple x86_64-apple-macosx13.0 --product OpenAGManager
    swift build -c release --triple x86_64-apple-macosx13.0 --product agy-pty
    swift build -c release --triple x86_64-apple-macosx13.0 --product agy-pool
    X64_BIN="$SCRIPT_DIR/.build/x86_64-apple-macosx/release/OpenAGManager"
    X64_PTY="$SCRIPT_DIR/.build/x86_64-apple-macosx/release/agy-pty"
    X64_POOL="$SCRIPT_DIR/.build/x86_64-apple-macosx/release/agy-pool"

    echo "[*] Creating universal binaries via lipo..."
    UNI_BIN="$DIST_DIR/OpenAGManager-universal"
    UNI_PTY="$DIST_DIR/agy-pty-universal"
    UNI_POOL="$DIST_DIR/agy-pool-universal"
    lipo -create "$ARM_BIN" "$X64_BIN" -output "$UNI_BIN"
    lipo -create "$ARM_PTY" "$X64_PTY" -output "$UNI_PTY"
    lipo -create "$ARM_POOL" "$X64_POOL" -output "$UNI_POOL"
    lipo -info "$UNI_BIN"
    lipo -info "$UNI_PTY"
    lipo -info "$UNI_POOL"

    for arch in arm64 x86_64 universal; do
        case "$arch" in
            arm64) src="$ARM_BIN"; pty="$ARM_PTY"; pool="$ARM_POOL" ;;
            x86_64) src="$X64_BIN"; pty="$X64_PTY"; pool="$X64_POOL" ;;
            universal) src="$UNI_BIN"; pty="$UNI_PTY"; pool="$UNI_POOL" ;;
        esac
        stage="$DIST_DIR/stage-$arch"
        mkdir -p "$stage"
        app="$stage/Open AGManager.app"
        echo "[*] Packaging macOS $arch bundle..."
        package_app "$src" "$app" "$pty" "$pool"
        zip_name="Open-AGManager-v${VERSION}-macos-${arch}.zip"
        (cd "$stage" && ditto -c -k --sequesterRsrc --keepParent "Open AGManager.app" "$DIST_DIR/$zip_name")
        rm -rf "$stage"
    done
    rm -f "$UNI_BIN" "$UNI_PTY" "$UNI_POOL"

    (cd "$DIST_DIR" && shasum -a 256 Open-AGManager-v${VERSION}-macos-*.zip > SHA256SUMS.txt)
    echo "[+] Release archives ready in $DIST_DIR:"
    ls -lh "$DIST_DIR"
    cat "$DIST_DIR/SHA256SUMS.txt"
    exit 0
fi

echo "[*] Building release binaries..."
swift build -c release --product OpenAGManager
swift build -c release --product agy-pty
swift build -c release --product agy-pool

BUILT_BIN="$SCRIPT_DIR/.build/release/OpenAGManager"
BUILT_PTY="$SCRIPT_DIR/.build/release/agy-pty"
BUILT_POOL="$SCRIPT_DIR/.build/release/agy-pool"
if [[ ! -f "$BUILT_BIN" ]]; then
    echo "[x] Built binary not found at $BUILT_BIN"
    exit 1
fi
if [[ ! -f "$BUILT_PTY" ]]; then
    echo "[x] Built helper binary not found at $BUILT_PTY"
    exit 1
fi
if [[ ! -f "$BUILT_POOL" ]]; then
    echo "[x] Built pool helper binary not found at $BUILT_POOL"
    exit 1
fi

# Preserve icon if not already saved locally
if [[ ! -f "$SCRIPT_DIR/icon.icns" && -f "$APP_PATH/Contents/Resources/icon.icns" ]]; then
    cp "$APP_PATH/Contents/Resources/icon.icns" "$SCRIPT_DIR/icon.icns"
fi

echo "[*] Packaging $APP_PATH..."
package_app "$BUILT_BIN" "$APP_PATH" "$BUILT_PTY" "$BUILT_POOL"

mkdir -p "$HOME/.local/bin"
ln -sf "$APP_PATH/Contents/Helpers/agy-pool" "$HOME/.local/bin/agy-pool"

echo "[+] Done! Bundle size:"
du -sh "$APP_PATH"
