#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="CFSpeedPool"
BUNDLE_ID="com.cfspeedpool.app"
VERSION="1.2.3"
BUILD_NUMBER="6"
DIST_DIR="$SCRIPT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building ${APP_NAME} (release)..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
EXECUTABLE_PATH="$BIN_DIR/$APP_NAME"
RESOURCE_BUNDLE_NAME="${APP_NAME}_${APP_NAME}Core.bundle"
RESOURCE_BUNDLE_PATH="$BIN_DIR/$RESOURCE_BUNDLE_NAME"

if [[ ! -f "$EXECUTABLE_PATH" ]]; then
    echo "ERROR: Release binary not found at $EXECUTABLE_PATH" >&2
    exit 1
fi

if [[ ! -d "$RESOURCE_BUNDLE_PATH" ]]; then
    echo "ERROR: SwiftPM resource bundle not found at $RESOURCE_BUNDLE_PATH" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

cp -R "$RESOURCE_BUNDLE_PATH" "$RESOURCES_DIR/$RESOURCE_BUNDLE_NAME"

# Generate a clean native AppIcon.icns using CoreGraphics + iconutil
ICON_GENERATED=0
if command -v iconutil >/dev/null 2>&1; then
    ICON_TMP="$(mktemp -d)"
    ICONSET_DIR="$ICON_TMP/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"
    if swift - "$ICONSET_DIR" <<'SWIFT' 2>/dev/null
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

for (px, name) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let ctx = NSGraphicsContext.current!.cgContext

    // Rounded squircle-style background with Cloudflare-inspired ocean/orange-accent gradient
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = rect.width * 0.22
    let bgPath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let cs = CGColorSpaceCreateDeviceRGB()
    let colors = [
        CGColor(red: 0.07, green: 0.45, blue: 0.92, alpha: 1.0),
        CGColor(red: 0.04, green: 0.24, blue: 0.58, alpha: 1.0),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    }
    ctx.restoreGState()

    // Crisp speedometer / lightning bolt emblem
    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: s * 0.54, y: s * 0.78))
    bolt.addLine(to: CGPoint(x: s * 0.30, y: s * 0.48))
    bolt.addLine(to: CGPoint(x: s * 0.48, y: s * 0.48))
    bolt.addLine(to: CGPoint(x: s * 0.44, y: s * 0.22))
    bolt.addLine(to: CGPoint(x: s * 0.70, y: s * 0.53))
    bolt.addLine(to: CGPoint(x: s * 0.52, y: s * 0.53))
    bolt.closeSubpath()

    ctx.setFillColor(CGColor(red: 1.0, green: 0.62, blue: 0.14, alpha: 1.0))
    ctx.addPath(bolt)
    ctx.fillPath()

    // Subtle concentric ring accent
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.25))
    ctx.setLineWidth(max(1.0, s * 0.025))
    ctx.strokeEllipse(in: CGRect(x: s * 0.18, y: s * 0.18, width: s * 0.64, height: s * 0.64))

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
    }
}
SWIFT
    then
        if iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns" 2>/dev/null; then
            ICON_GENERATED=1
        fi
    fi
    rm -rf "$ICON_TMP"
fi

ICON_PLIST_ENTRY=""
if [[ "$ICON_GENERATED" -eq 1 ]]; then
    ICON_PLIST_ENTRY="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
fi

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
${ICON_PLIST_ENTRY}
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>CFSpeedPool 仅在您手动开启“局域网共享”功能时使用本地网络向局域网内其他设备提供只读优选 IP 列表。</string>
</dict>
</plist>
EOF

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

# Verify bundled default_ips.txt exists inside the copied SwiftPM resource bundle
if [[ ! -f "$RESOURCES_DIR/$RESOURCE_BUNDLE_NAME/Contents/Resources/default_ips.txt" && ! -f "$RESOURCES_DIR/$RESOURCE_BUNDLE_NAME/default_ips.txt" ]]; then
    echo "ERROR: default_ips.txt not found inside $RESOURCES_DIR/$RESOURCE_BUNDLE_NAME" >&2
    exit 1
fi

echo "==> Ad-hoc code signing (unsandboxed)..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo ""
echo "==> Build succeeded!"
echo "App bundle: $APP_BUNDLE"
file "$MACOS_DIR/$APP_NAME"
lipo -info "$MACOS_DIR/$APP_NAME"
