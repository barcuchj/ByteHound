#!/usr/bin/env swift
import AppKit

// Generates a crisp 1200x630 OpenGraph social share card (`docs/og-image.png`)
// for GitHub Pages, Reddit, Hacker News, X/Twitter, and AlternativeTo links.
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "docs/og-image.png"
let w: CGFloat = 1200
let h: CGFloat = 630

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(w),
    pixelsHigh: Int(h),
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

// Deep warm dark background
ctx.setFillColor(NSColor(srgbRed: 0.09, green: 0.08, blue: 0.07, alpha: 1).cgColor)
ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

// Subtle amber ambient glow top-left
if let grad = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [
        NSColor(srgbRed: 0.91, green: 0.59, blue: 0.12, alpha: 0.24).cgColor,
        NSColor(srgbRed: 0.91, green: 0.59, blue: 0.12, alpha: 0.0).cgColor
    ] as CFArray,
    locations: [0, 1]
) {
    ctx.drawRadialGradient(
        grad,
        startCenter: CGPoint(x: 180, y: 520),
        startRadius: 0,
        endCenter: CGPoint(x: 180, y: 520),
        endRadius: 540,
        options: []
    )
}

// Right side: stylized ByteHound nested treemap preview card
let card = CGRect(x: 650, y: 85, width: 490, height: 460)
let cardPath = CGPath(roundedRect: card, cornerWidth: 20, cornerHeight: 20, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 32, color: NSColor.black.withAlphaComponent(0.6).cgColor)
ctx.setFillColor(NSColor(srgbRed: 0.91, green: 0.59, blue: 0.12, alpha: 1).cgColor)
ctx.addPath(cardPath)
ctx.fillPath()
ctx.restoreGState()

let inner = CGRect(x: card.minX + 12, y: card.minY + 12, width: card.width - 24, height: card.height - 46)
let tiles: [(CGRect, NSColor, String, String)] = [
    (CGRect(x: inner.minX, y: inner.minY + 150, width: 265, height: 252),
     NSColor(srgbRed: 0.87, green: 0.72, blue: 0.54, alpha: 1), "Users", "142 GB"),
    (CGRect(x: inner.minX + 10, y: inner.minY + 160, width: 145, height: 206),
     NSColor(srgbRed: 0.68, green: 0.54, blue: 0.39, alpha: 1), "Movies", "84.2 GB"),
    (CGRect(x: inner.minX + 162, y: inner.minY + 160, width: 93, height: 206),
     NSColor(srgbRed: 0.45, green: 0.69, blue: 0.90, alpha: 1), "raw.mov", "41.8 GB"),
    (CGRect(x: inner.minX, y: inner.minY, width: 265, height: 144),
     NSColor(srgbRed: 0.76, green: 0.60, blue: 0.43, alpha: 1), "Library / Caches", "38.6 GB"),
    (CGRect(x: inner.minX + 271, y: inner.minY + 210, width: 195, height: 192),
     NSColor(srgbRed: 0.49, green: 0.70, blue: 0.90, alpha: 1), "Docker.raw", "48.0 GB"),
    (CGRect(x: inner.minX + 271, y: inner.minY + 95, width: 195, height: 109),
     NSColor(srgbRed: 0.31, green: 0.55, blue: 0.33, alpha: 1), "Free Space", "118 GB"),
    (CGRect(x: inner.minX + 271, y: inner.minY, width: 195, height: 89),
     NSColor(srgbRed: 0.55, green: 0.55, blue: 0.55, alpha: 1), "Unknown", "14.2 GB")
]

// Header bar text on drive frame
let driveTitleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 15, weight: .bold),
    .foregroundColor: NSColor(srgbRed: 0.11, green: 0.08, blue: 0.04, alpha: 1)
]
("Macintosh HD — 512 GB" as NSString).draw(at: CGPoint(x: card.minX + 16, y: card.maxY - 27), withAttributes: driveTitleAttrs)

for (r, col, title, sz) in tiles {
    let p = CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil)
    ctx.setFillColor(col.cgColor)
    ctx.addPath(p)
    ctx.fillPath()
    ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.setLineWidth(1.5)
    ctx.addPath(p)
    ctx.strokePath()

    let isDark = (col.redComponent * 0.3 + col.greenComponent * 0.59 + col.blueComponent * 0.11) < 0.52
    let fg = isDark ? NSColor.white : NSColor(srgbRed: 0.11, green: 0.09, blue: 0.08, alpha: 1)
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let tAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: fg, .paragraphStyle: style]
    let sAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .regular), .foregroundColor: fg.withAlphaComponent(0.85), .paragraphStyle: style]
    if title == "Users" {
        let leftStyle = NSMutableParagraphStyle()
        leftStyle.alignment = .left
        ("Users - 142 GB" as NSString).draw(in: CGRect(x: r.minX + 8, y: r.maxY - 22, width: r.width - 16, height: 18), withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .bold), .foregroundColor: fg, .paragraphStyle: leftStyle])
    } else {
        (title as NSString).draw(in: CGRect(x: r.minX + 4, y: r.midY + 2, width: r.width - 8, height: 18), withAttributes: tAttrs)
        (sz as NSString).draw(in: CGRect(x: r.minX + 4, y: r.midY - 16, width: r.width - 8, height: 16), withAttributes: sAttrs)
    }
}

// Left side: Typography
let badgeRect = CGRect(x: 64, y: 472, width: 282, height: 34)
ctx.setFillColor(NSColor(srgbRed: 0.91, green: 0.59, blue: 0.12, alpha: 0.18).cgColor)
ctx.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 17, cornerHeight: 17, transform: nil))
ctx.fillPath()
ctx.setStrokeColor(NSColor(srgbRed: 0.91, green: 0.59, blue: 0.12, alpha: 0.6).cgColor)
ctx.setLineWidth(1.2)
ctx.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 17, cornerHeight: 17, transform: nil))
ctx.strokePath()
("FREE & OPEN SOURCE FOR MACOS" as NSString).draw(
    at: CGPoint(x: 82, y: 481),
    withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: NSColor(srgbRed: 0.96, green: 0.69, blue: 0.27, alpha: 1)]
)

("ByteHound" as NSString).draw(
    at: CGPoint(x: 64, y: 374),
    withAttributes: [.font: NSFont.systemFont(ofSize: 74, weight: .heavy), .foregroundColor: NSColor(srgbRed: 0.97, green: 0.95, blue: 0.92, alpha: 1)]
)

let subStyle = NSMutableParagraphStyle()
subStyle.lineSpacing = 6
("SpaceSniffer-style nested treemap\ndisk analyzer for Apple Silicon & Intel." as NSString).draw(
    in: CGRect(x: 64, y: 274, width: 550, height: 84),
    withAttributes: [
        .font: NSFont.systemFont(ofSize: 27, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.78, green: 0.73, blue: 0.67, alpha: 1),
        .paragraphStyle: subStyle
    ]
)

let bullets = [
    "• Fast cloud-safe getattrlistbulk scanner (iCloud / OneDrive safe)",
    "• Real-time FSEvents updates + single-line power filters",
    "• Built-in macOS safety advisor + Google path lookup",
    "• 1.8 MB Universal 2 Swift app • macOS 12+ • EN & CS"
].joined(separator: "\n")
let bStyle = NSMutableParagraphStyle()
bStyle.lineSpacing = 8
(bullets as NSString).draw(
    in: CGRect(x: 64, y: 120, width: 555, height: 132),
    withAttributes: [
        .font: NSFont.systemFont(ofSize: 17, weight: .regular),
        .foregroundColor: NSColor(srgbRed: 0.87, green: 0.83, blue: 0.78, alpha: 1),
        .paragraphStyle: bStyle
    ]
)

("by ForgeCrawl Labs  •  apify.com/forgecrawl" as NSString).draw(
    at: CGPoint(x: 64, y: 62),
    withAttributes: [.font: NSFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: NSColor(srgbRed: 0.49, green: 0.70, blue: 0.90, alpha: 1)]
)

NSGraphicsContext.restoreGraphicsState()
let pngData = rep.representation(using: .png, properties: [:])!
try pngData.write(to: URL(fileURLWithPath: outPath))
print("Generated OG image at \(outPath)")
