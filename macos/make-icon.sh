#!/usr/bin/env bash
# Draws the icons again after a change of an SVG, with what macOS and Swift bring along:
#   App/RustyRAR.icns         from App/AppIcon.svg
#   FinderSync/MenuIcon.png   from FinderSync/MenuIcon.svg
set -euo pipefail

MACOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rustyrar-icon.XXXXXX")"
trap '[[ -n "$WORK" && -d "$WORK" ]] && rm -rf "$WORK"' EXIT
SET="$WORK/RustyRAR.iconset"
mkdir "$SET"

cat > "$WORK/render.swift" <<'SWIFT'
import AppKit
// Arguments: source, output and pixels, again and again.
let arguments = Array(CommandLine.arguments.dropFirst())
for index in stride(from: 0, to: arguments.count, by: 3) {
    let pixels = Int(arguments[index + 2])!
    guard let image = NSImage(contentsOfFile: arguments[index]), image.isValid,
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { fatalError("can't read \(arguments[index])") }
    let srgb = bitmap.retagging(with: .sRGB)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: srgb)
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.current!.flushGraphics()
    try! srgb.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: arguments[index + 1]))
}
SWIFT

# Not 16 and 32 pixels: macOS 27 puts a grey plate behind images that small, whatever their shape. Without them it
# makes them from the larger ones, and then there is none.
ICON="$MACOS_DIR/App/AppIcon.svg"
swift "$WORK/render.swift" \
  "$ICON" "$SET/icon_32x32@2x.png" 64 \
  "$ICON" "$SET/icon_128x128.png" 128   "$ICON" "$SET/icon_128x128@2x.png" 256 \
  "$ICON" "$SET/icon_256x256.png" 256   "$ICON" "$SET/icon_256x256@2x.png" 512 \
  "$ICON" "$SET/icon_512x512.png" 512   "$ICON" "$SET/icon_512x512@2x.png" 1024 \
  "$MACOS_DIR/FinderSync/MenuIcon.svg" "$WORK/MenuIcon.png" 32
iconutil -c icns "$SET" -o "$WORK/RustyRAR.icns"
mv "$WORK/RustyRAR.icns" "$MACOS_DIR/App/RustyRAR.icns"
mv "$WORK/MenuIcon.png" "$MACOS_DIR/FinderSync/MenuIcon.png"
echo "==> $MACOS_DIR/App/RustyRAR.icns"
