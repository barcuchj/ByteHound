#!/usr/bin/env swift
import AppKit

// Generates a crisp 1024x1024 macOS Squircle Treemap app icon for ByteHound
// in the classic warm ochre + steel blue SpaceSniffer palette.
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon1024.png"
let size: CGFloat = 1024

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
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

// macOS squircle inset
let outer = CGRect(x: 92, y: 92, width: size - 184, height: size - 184)
let bgPath = CGPath(roundedRect: outer, cornerWidth: 190, cornerHeight: 190, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: NSColor.black.withAlphaComponent(0.38).cgColor)
ctx.setFillColor(NSColor(srgbRed: 0.16, green: 0.14, blue: 0.13, alpha: 1).cgColor)
ctx.addPath(bgPath)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()

// Warm orange drive frame
let driveRect = outer.insetBy(dx: 28, dy: 28)
let drivePath = CGPath(roundedRect: driveRect, cornerWidth: 155, cornerHeight: 155, transform: nil)
ctx.setFillColor(NSColor(srgbRed: 0.90, green: 0.58, blue: 0.13, alpha: 1).cgColor)
ctx.addPath(drivePath)
ctx.fillPath()

let inner = driveRect.insetBy(dx: 38, dy: 38)
let tiles: [(CGRect, NSColor)] = [
    // Large warm tan folder (left)
    (CGRect(x: inner.minX, y: inner.minY + inner.height * 0.34, width: inner.width * 0.56, height: inner.height * 0.66 - 10),
     NSColor(srgbRed: 0.87, green: 0.72, blue: 0.53, alpha: 1)),
    // Deep brown nested folder inside left
    (CGRect(x: inner.minX + 24, y: inner.minY + inner.height * 0.40, width: inner.width * 0.30, height: inner.height * 0.46),
     NSColor(srgbRed: 0.65, green: 0.51, blue: 0.37, alpha: 1)),
    // Steel blue file inside left
    (CGRect(x: inner.minX + inner.width * 0.34 + 12, y: inner.minY + inner.height * 0.40, width: inner.width * 0.19, height: inner.height * 0.46),
     NSColor(srgbRed: 0.38, green: 0.62, blue: 0.86, alpha: 1)),
    // Bottom-left medium ochre folder
    (CGRect(x: inner.minX, y: inner.minY, width: inner.width * 0.56, height: inner.height * 0.32),
     NSColor(srgbRed: 0.78, green: 0.62, blue: 0.44, alpha: 1)),
    // Top-right large blue file
    (CGRect(x: inner.minX + inner.width * 0.58, y: inner.minY + inner.height * 0.48, width: inner.width * 0.42, height: inner.height * 0.52),
     NSColor(srgbRed: 0.47, green: 0.70, blue: 0.91, alpha: 1)),
    // Middle-right green free space tile
    (CGRect(x: inner.minX + inner.width * 0.58, y: inner.minY + inner.height * 0.22, width: inner.width * 0.42, height: inner.height * 0.24),
     NSColor(srgbRed: 0.31, green: 0.55, blue: 0.33, alpha: 1)),
    // Bottom-right amber + blue small tiles
    (CGRect(x: inner.minX + inner.width * 0.58, y: inner.minY, width: inner.width * 0.22, height: inner.height * 0.20),
     NSColor(srgbRed: 0.72, green: 0.56, blue: 0.40, alpha: 1)),
    (CGRect(x: inner.minX + inner.width * 0.82, y: inner.minY, width: inner.width * 0.18, height: inner.height * 0.20),
     NSColor(srgbRed: 0.32, green: 0.51, blue: 0.72, alpha: 1))
]

for (r, col) in tiles {
    let p = CGPath(roundedRect: r, cornerWidth: 26, cornerHeight: 26, transform: nil)
    ctx.setFillColor(col.cgColor)
    ctx.addPath(p)
    ctx.fillPath()
    ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.32).cgColor)
    ctx.setLineWidth(6)
    ctx.addPath(p)
    ctx.strokePath()
}

ctx.restoreGState()
NSGraphicsContext.restoreGraphicsState()

let pngData = rep.representation(using: .png, properties: [:])!
try pngData.write(to: URL(fileURLWithPath: outPath))
print("Generated icon PNG at \(outPath)")
