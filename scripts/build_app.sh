#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.native_build"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/EverythingMac.app"

# Locate clang & swiftc (prefers CommandLineTools or Xcode toolchain directly, avoiding xcrun PlatformPath issues)
if [[ -x "/Library/Developer/CommandLineTools/usr/bin/clang" ]]; then
    CLANG="/Library/Developer/CommandLineTools/usr/bin/clang"
    SWIFTC="/Library/Developer/CommandLineTools/usr/bin/swiftc"
    SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
else
    CLANG="$(xcrun --find clang)"
    SWIFTC="$(xcrun --find swiftc)"
    SDK_PATH="$(xcrun --show-sdk-path)"
fi

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx13.0"
OPT_FLAGS="-O"
SEMVER="${${APP_VERSION:-1.0.1}#v}"

if [[ "${1:-}" == "--debug" ]]; then
    OPT_FLAGS="-Onone -g"
fi

echo "==> [1/5] Preparing build directories (target: $TARGET)..."
mkdir -p "$BUILD_DIR/obj" "$BUILD_DIR/modules" "$BUILD_DIR/lib" "$BUILD_DIR/bin" "$DIST_DIR"

echo "==> [2/5] Compiling C ultra-fast scanner (CFastScanner)..."
"$CLANG" -O3 -c "$ROOT_DIR/Sources/CFastScanner/CFastScanner.c" \
    -I "$ROOT_DIR/Sources/CFastScanner/include" \
    -target "$TARGET" \
    -isysroot "$SDK_PATH" \
    -o "$BUILD_DIR/obj/CFastScanner.o"

ar rcs "$BUILD_DIR/lib/libCFastScanner.a" "$BUILD_DIR/obj/CFastScanner.o"

echo "==> [3/5] Compiling EverythingCore module..."
"$SWIFTC" ${=OPT_FLAGS} \
    "$ROOT_DIR/Sources/EverythingCore/Models.swift" \
    "$ROOT_DIR/Sources/EverythingCore/Formatters.swift" \
    "$ROOT_DIR/Sources/EverythingCore/IndexConfiguration.swift" \
    "$ROOT_DIR/Sources/EverythingCore/FileIndexer.swift" \
    "$ROOT_DIR/Sources/EverythingCore/IndexPersistence.swift" \
    "$ROOT_DIR/Sources/EverythingCore/FSEventsMonitor.swift" \
    "$ROOT_DIR/Sources/EverythingCore/QueryEngine.swift" \
    "$ROOT_DIR/Sources/EverythingCore/IndexManager.swift" \
    -I "$ROOT_DIR/Sources/CFastScanner/include" \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -module-name EverythingCore \
    -emit-module \
    -emit-module-path "$BUILD_DIR/modules/EverythingCore.swiftmodule" \
    -emit-library -static \
    -o "$BUILD_DIR/lib/libEverythingCore.a"

echo "==> [4/5] Compiling EverythingMac GUI, 'es' CLI, and EverythingTests..."
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

"$SWIFTC" ${=OPT_FLAGS} \
    "$ROOT_DIR/Sources/EverythingApp/IconHelper.swift" \
    "$ROOT_DIR/Sources/EverythingApp/GlobalHotKeyCenter.swift" \
    "$ROOT_DIR/Sources/EverythingApp/PreferencesWindowController.swift" \
    "$ROOT_DIR/Sources/EverythingApp/MainWindowController.swift" \
    "$ROOT_DIR/Sources/EverythingApp/EverythingAppMain.swift" \
    -I "$ROOT_DIR/Sources/CFastScanner/include" \
    -I "$BUILD_DIR/modules" \
    -L "$BUILD_DIR/lib" \
    -lEverythingCore -lCFastScanner \
    -framework AppKit -framework Quartz -framework Carbon -framework CoreServices -framework UniformTypeIdentifiers \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -o "$APP_BUNDLE/Contents/MacOS/EverythingMac"

"$SWIFTC" ${=OPT_FLAGS} \
    "$ROOT_DIR/Sources/es/main.swift" \
    -I "$ROOT_DIR/Sources/CFastScanner/include" \
    -I "$BUILD_DIR/modules" \
    -L "$BUILD_DIR/lib" \
    -lEverythingCore -lCFastScanner \
    -framework CoreServices -framework Foundation \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -o "$DIST_DIR/es"

cp "$DIST_DIR/es" "$APP_BUNDLE/Contents/MacOS/es"

"$SWIFTC" -Onone -g -parse-as-library \
    "$ROOT_DIR/Tests/EverythingCoreTests/EverythingCoreTests.swift" \
    -I "$ROOT_DIR/Sources/CFastScanner/include" \
    -I "$BUILD_DIR/modules" \
    -L "$BUILD_DIR/lib" \
    -lEverythingCore -lCFastScanner \
    -framework CoreServices -framework Foundation \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -o "$BUILD_DIR/bin/EverythingTests"

echo "==> [5/5] Generating Retina AppIcon.icns & packaging EverythingMac.app..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

cat > "$BUILD_DIR/gen_icon.swift" << 'EOF'
import AppKit

func drawIcon(px: Int, to path: String) {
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
    let ctx = NSGraphicsContext.current!.cgContext
    let size = CGFloat(px)

    let pad = size * 0.08
    let rect = CGRect(x: pad, y: pad, width: size - pad * 2, height: size - pad * 2)
    let corner = rect.width * 0.225
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)

    ctx.saveGState()
    bgPath.addClip()
    let colors = [
        NSColor(calibratedRed: 1.00, green: 0.62, blue: 0.12, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.94, green: 0.33, blue: 0.08, alpha: 1.0).cgColor
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    ctx.restoreGState()

    let cx = size * 0.45
    let cy = size * 0.55
    let radius = size * 0.19
    let ring = NSBezierPath(ovalIn: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2))
    NSColor.white.setStroke()
    ring.lineWidth = size * 0.065
    ring.stroke()

    let handle = NSBezierPath()
    let angle = -CGFloat.pi / 4.0
    handle.move(to: NSPoint(x: cx + cos(angle) * (radius + size * 0.02), y: cy + sin(angle) * (radius + size * 0.02)))
    handle.line(to: NSPoint(x: cx + cos(angle) * (radius + size * 0.20), y: cy + sin(angle) * (radius + size * 0.20)))
    handle.lineCapStyle = .round
    handle.lineWidth = size * 0.072
    handle.stroke()

    let bolt = NSBezierPath()
    bolt.move(to: NSPoint(x: cx + size * 0.02, y: cy + size * 0.095))
    bolt.line(to: NSPoint(x: cx - size * 0.065, y: cy - size * 0.01))
    bolt.line(to: NSPoint(x: cx + size * 0.005, y: cy - size * 0.01))
    bolt.line(to: NSPoint(x: cx - size * 0.02, y: cy - size * 0.095))
    bolt.line(to: NSPoint(x: cx + size * 0.065, y: cy + size * 0.01))
    bolt.line(to: NSPoint(x: cx - size * 0.005, y: cy + size * 0.01))
    bolt.close()
    NSColor.white.setFill()
    bolt.fill()

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
    }
}

let outDir = CommandLine.arguments[1]
let specs: [(Int, String)] = [
    (16,   "icon_16x16.png"),
    (32,   "icon_16x16@2x.png"),
    (32,   "icon_32x32.png"),
    (64,   "icon_32x32@2x.png"),
    (128,  "icon_128x128.png"),
    (256,  "icon_128x128@2x.png"),
    (256,  "icon_256x256.png"),
    (512,  "icon_256x256@2x.png"),
    (512,  "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]
for (px, name) in specs {
    drawIcon(px: px, to: "\(outDir)/\(name)")
}
EOF

"$SWIFTC" "$BUILD_DIR/gen_icon.swift" -framework AppKit -target "$TARGET" -sdk "$SDK_PATH" -o "$BUILD_DIR/bin/gen_icon"
"$BUILD_DIR/bin/gen_icon" "$ICONSET_DIR"
/usr/bin/iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>EverythingMac</string>
    <key>CFBundleExecutable</key>
    <string>EverythingMac</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.everythingmac.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>EverythingMac</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${SEMVER}</string>
    <key>CFBundleVersion</key>
    <string>${SEMVER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

/usr/bin/codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo ""
echo "Build succeeded!"
echo "  App Bundle: $APP_BUNDLE"
echo "  CLI Binary: $DIST_DIR/es"
echo "  Test Suite: $BUILD_DIR/bin/EverythingTests"
