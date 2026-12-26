#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/ByteHound.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "==> Building ByteHound Universal 2 (arm64 + x86_64, release)..."
cd "$ROOT_DIR"
rm -rf "$APP_BUNDLE" "$BUILD_DIR/slices"
mkdir -p "$MACOS_DIR" "$RES_DIR" "$BUILD_DIR/slices"

swift build -c release --arch arm64
ARM_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
cp "$ARM_DIR/ByteHound" "$BUILD_DIR/slices/ByteHound-arm64"
if [ -d "$ARM_DIR/ByteHound_ByteHoundCore.bundle" ]; then
    cp -R "$ARM_DIR/ByteHound_ByteHoundCore.bundle" "$RES_DIR/"
fi

swift build -c release --arch x86_64
X86_DIR="$(swift build -c release --arch x86_64 --show-bin-path)"
cp "$X86_DIR/ByteHound" "$BUILD_DIR/slices/ByteHound-x86_64"

echo "==> Assembling $APP_BUNDLE..."
lipo -create "$BUILD_DIR/slices/ByteHound-arm64" "$BUILD_DIR/slices/ByteHound-x86_64" -output "$MACOS_DIR/ByteHound"
chmod +x "$MACOS_DIR/ByteHound"
rm -rf "$BUILD_DIR/slices"

echo "==> Verifying Universal 2 architectures:"
lipo -info "$MACOS_DIR/ByteHound"

# Generate macOS .icns icon
ICON_WORK="$BUILD_DIR/icon_work"
rm -rf "$ICON_WORK"
mkdir -p "$ICON_WORK/AppIcon.iconset"
swift "$ROOT_DIR/Scripts/generate-icon.swift" "$ICON_WORK/icon_1024.png"

for sz in 16 32 128 256 512; do
    sips -z $sz $sz "$ICON_WORK/icon_1024.png" --out "$ICON_WORK/AppIcon.iconset/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z $sz2 $sz2 "$ICON_WORK/icon_1024.png" --out "$ICON_WORK/AppIcon.iconset/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICON_WORK/AppIcon.iconset" -o "$RES_DIR/AppIcon.icns"
rm -rf "$ICON_WORK"

# Info.plist with Finder Services ("Scan with ByteHound") & .bhs snapshot document type
cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>ByteHound</string>
    <key>CFBundleExecutable</key>
    <string>ByteHound</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.bytehound.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ByteHound</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>bhs</string>
            </array>
            <key>CFBundleTypeName</key>
            <string>ByteHound Snapshot</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeOSTypes</key>
            <array>
                <string>fold</string>
            </array>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
        </dict>
    </array>
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key>
            <dict>
                <key>default</key>
                <string>Scan with ByteHound</string>
            </dict>
            <key>NSMessage</key>
            <string>scanWithByteHoundService</string>
            <key>NSPortName</key>
            <string>ByteHound</string>
            <key>NSSendFileTypes</key>
            <array>
                <string>public.folder</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

# Ad-hoc sign so macOS Gatekeeper / Full Disk Access recognizes bundle identity locally
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "==> Done! App bundle ready at: $APP_BUNDLE"

