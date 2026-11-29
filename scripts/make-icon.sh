#!/bin/bash
# Renders assets/logo.svg into assets/AppIcon.icns.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# qlmanage renders the SVG on an opaque white background; NSImage keeps the transparent corners.
swift - assets/logo.svg "$tmp/logo.svg.png" <<'SWIFT'
import AppKit
let img = NSImage(contentsOfFile: CommandLine.arguments[1])!
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
img.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
SWIFT
mkdir "$tmp/AppIcon.iconset"
for s in 16 32 64 128 256 512 1024; do
  sips -z $s $s "$tmp/logo.svg.png" --out "$tmp/p$s.png" >/dev/null
done
set_icon() { cp "$tmp/p$1.png" "$tmp/AppIcon.iconset/$2.png"; }
set_icon 16 icon_16x16;     set_icon 32 icon_16x16@2x
set_icon 32 icon_32x32;     set_icon 64 icon_32x32@2x
set_icon 128 icon_128x128;  set_icon 256 icon_128x128@2x
set_icon 256 icon_256x256;  set_icon 512 icon_256x256@2x
set_icon 512 icon_512x512;  set_icon 1024 icon_512x512@2x
iconutil -c icns "$tmp/AppIcon.iconset" -o assets/AppIcon.icns
echo "wrote assets/AppIcon.icns"
