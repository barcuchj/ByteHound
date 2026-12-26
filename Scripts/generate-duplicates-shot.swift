#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders a crisp Retina (2560x1520 -> 1280x760 @2x) promotional screenshot of ByteHound v1.1.0
// showcasing the nested treemap with live emerald/crimson duplicate highlights alongside the
// resizable Duplicates sidebar, Safe-to-Clean badges, Official Terminal Cleanup strips, and
// zero-loss APFS Clone deduplication footer — 100% anonymized (/Users/alex).

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "docs/screenshots/duplicates-advisor.png"
let scale: CGFloat = 2.0
let W: CGFloat = 1280
let H: CGFloat = 760

func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func fillRounded(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, fill: NSColor, stroke: NSColor? = nil, lineWidth: CGFloat = 1) {
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setFillColor(fill.cgColor)
    ctx.fillPath()
    if let stroke {
        ctx.addPath(path)
        ctx.setStrokeColor(stroke.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
    }
    ctx.restoreGState()
}

func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor, maxWidth: CGFloat? = nil, alignment: NSTextAlignment = .left, truncateMiddle: Bool = false) {
    let style = NSMutableParagraphStyle()
    style.alignment = alignment
    style.lineBreakMode = truncateMiddle ? .byTruncatingMiddle : .byTruncatingTail
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .paragraphStyle: style
    ]
    let str = NSAttributedString(string: text, attributes: attrs)
    if let maxWidth {
        let rect = CGRect(x: point.x, y: point.y, width: maxWidth, height: font.pointSize * 1.6)
        str.draw(in: rect)
    } else {
        str.draw(at: point)
    }
}

func drawBadge(_ ctx: CGContext, text: String, at origin: CGPoint, tint: NSColor) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    let size = (text as NSString).size(withAttributes: [.font: font])
    let w = ceil(size.width) + 12
    let h: CGFloat = 17
    fillRounded(ctx, CGRect(x: origin.x, y: origin.y, width: w, height: h), radius: 4, fill: tint.withAlphaComponent(0.18), stroke: tint.withAlphaComponent(0.45), lineWidth: 0.75)
    drawText(text, at: CGPoint(x: origin.x + 6, y: origin.y + 2), font: font, color: tint)
    return w
}

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(W * scale),
    pixelsHigh: Int(H * scale),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = NSSize(width: W, height: H)

let baseCtx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
baseCtx.setShouldAntialias(true)
baseCtx.setAllowsFontSmoothing(true)

// Flip to top-left coordinate space AND inform AppKit text rendering via `flipped: true`
baseCtx.translateBy(x: 0, y: H)
baseCtx.scaleBy(x: 1, y: -1)

let flippedNsCtx = NSGraphicsContext(cgContext: baseCtx, flipped: true)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = flippedNsCtx
let ctx = baseCtx

// Outer subtle desktop backdrop
fillRounded(ctx, CGRect(x: 0, y: 0, width: W, height: H), radius: 0, fill: color(0x161412))

// Main macOS Window Frame
let winRect = CGRect(x: 18, y: 16, width: W - 36, height: H - 32)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.55).cgColor)
fillRounded(ctx, winRect, radius: 12, fill: color(0x232120), stroke: color(0x46413C), lineWidth: 1)
ctx.restoreGState()

// Clip interior to window rounded corners
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: winRect, cornerWidth: 12, cornerHeight: 12, transform: nil))
ctx.clip()

// MARK: - Title Bar + Toolbar
let titleH: CGFloat = 34
let toolH: CGFloat = 38
let topY = winRect.minY
fillRounded(ctx, CGRect(x: winRect.minX, y: topY, width: winRect.width, height: titleH), radius: 0, fill: color(0x2E2B29))
// Traffic lights
for (i, hex) in [0xFF5F56 as UInt32, 0xFFBD2E, 0x27C93F].enumerated() {
    let cx = winRect.minX + 18 + CGFloat(i) * 20
    ctx.setFillColor(color(hex).cgColor)
    ctx.fillEllipse(in: CGRect(x: cx - 6, y: topY + 11, width: 12, height: 12))
}
drawText("ByteHound 1.1.0 — /Users/alex (218.4 GB)", at: CGPoint(x: winRect.minX + 90, y: topY + 8), font: .systemFont(ofSize: 13, weight: .semibold), color: color(0xF3EFEA), maxWidth: winRect.width - 180, alignment: .center)

// Toolbar
let tbY = topY + titleH
fillRounded(ctx, CGRect(x: winRect.minX, y: tbY, width: winRect.width, height: toolH), radius: 0, fill: color(0x272422))
ctx.setStrokeColor(color(0x3C3733).cgColor)
ctx.setLineWidth(1)
ctx.move(to: CGPoint(x: winRect.minX, y: tbY + toolH))
ctx.addLine(to: CGPoint(x: winRect.maxX, y: tbY + toolH))
ctx.strokePath()

let tbButtons = ["◀", "▶", "▲", "⌂", "−", "+", "Free", "Unknown", "Classes", "Duplicates ✓"]
var bx = winRect.minX + 12
for (idx, label) in tbButtons.enumerated() {
    let isActive = idx >= 6 && idx != 8
    let f = NSFont.systemFont(ofSize: 11.5, weight: isActive ? .semibold : .medium)
    let w = max(28, ceil((label as NSString).size(withAttributes: [.font: f]).width) + 16)
    let fillCol = idx == 9 ? color(0xE8961E, alpha: 0.28) : (isActive ? color(0x3B3733) : color(0x2F2C2A))
    let strokeCol = idx == 9 ? color(0xE8961E) : color(0x47423D)
    fillRounded(ctx, CGRect(x: bx, y: tbY + 7, width: w, height: 24), radius: 5, fill: fillCol, stroke: strokeCol, lineWidth: 1)
    drawText(label, at: CGPoint(x: bx, y: tbY + 11.5), font: f, color: idx == 9 ? color(0xFFBE55) : color(0xECE7E1), maxWidth: w, alignment: .center)
    bx += w + 6
}

// Filter bar in toolbar
let filterX = bx + 8
let filterW = winRect.maxX - filterX - 110
fillRounded(ctx, CGRect(x: filterX, y: tbY + 7, width: filterW, height: 24), radius: 5, fill: color(0x1B1917), stroke: color(0x4A443E), lineWidth: 1)
drawText(":dup", at: CGPoint(x: filterX + 10, y: tbY + 11.5), font: .monospacedSystemFont(ofSize: 12, weight: .semibold), color: color(0x7CB3E6))
drawText("Highlight duplicates active", at: CGPoint(x: filterX + 54, y: tbY + 12), font: .systemFont(ofSize: 11), color: color(0x8D857C))

fillRounded(ctx, CGRect(x: winRect.maxX - 96, y: tbY + 7, width: 84, height: 24), radius: 5, fill: color(0x3A3531), stroke: color(0x524B44), lineWidth: 1)
drawText("Filter", at: CGPoint(x: winRect.maxX - 96, y: tbY + 11.5), font: .systemFont(ofSize: 11.5, weight: .medium), color: color(0xF0EBE5), maxWidth: 84, alignment: .center)

// MARK: - Split View Geometry (Left Treemap Canvas + Right Resizable Duplicates Sidebar)
let contentTop = tbY + toolH
let statusH: CGFloat = 24
let contentH = winRect.height - titleH - toolH - statusH
let sidebarW: CGFloat = 468
let dividerX = winRect.maxX - sidebarW
let canvasRect = CGRect(x: winRect.minX, y: contentTop, width: dividerX - winRect.minX, height: contentH)
let sideRect = CGRect(x: dividerX + 1, y: contentTop, width: sidebarW - 1, height: contentH)

// Left Canvas Background
fillRounded(ctx, canvasRect, radius: 0, fill: color(0x1C1916))

// Left Viewable Percent Bar
let barRect = CGRect(x: canvasRect.minX + 6, y: canvasRect.minY + 6, width: 8, height: canvasRect.height - 12)
fillRounded(ctx, barRect, radius: 3, fill: color(0x312C26))
fillRounded(ctx, CGRect(x: barRect.minX, y: barRect.minY + 56, width: barRect.width, height: barRect.height - 56), radius: 3, fill: color(0xE8961E))

// Nested Treemap Tiles
let tm = CGRect(x: canvasRect.minX + 20, y: canvasRect.minY + 6, width: canvasRect.width - 26, height: canvasRect.height - 12)

func drawFolder(_ rect: CGRect, title: String, size: String, fill: NSColor = color(0xD9B382), border: NSColor = color(0x6C4D27), highlight: NSColor? = nil) {
    fillRounded(ctx, rect, radius: 3, fill: fill, stroke: border, lineWidth: 1.2)
    drawText("\(title)  (\(size))", at: CGPoint(x: rect.minX + 7, y: rect.minY + 4), font: .systemFont(ofSize: 11, weight: .bold), color: color(0x1E1710), maxWidth: rect.width - 14)
    if let highlight {
        fillRounded(ctx, rect.insetBy(dx: 1.5, dy: 1.5), radius: 2.5, fill: highlight.withAlphaComponent(0.14), stroke: highlight, lineWidth: 2.5)
    }
}

func drawFile(_ rect: CGRect, name: String, size: String, fill: NSColor = color(0x7CB3E6), highlight: NSColor? = nil, badge: String? = nil) {
    fillRounded(ctx, rect, radius: 2.5, fill: fill, stroke: color(0x2D4F6F), lineWidth: 1)
    if let highlight {
        fillRounded(ctx, rect.insetBy(dx: 1.5, dy: 1.5), radius: 2, fill: highlight.withAlphaComponent(0.24), stroke: highlight, lineWidth: 2.5)
    }
    if rect.width > 70 && rect.height > 34 {
        drawText(name, at: CGPoint(x: rect.minX + 6, y: rect.midY - 13), font: .systemFont(ofSize: 10.5, weight: .semibold), color: color(0x101820), maxWidth: rect.width - 12, alignment: .center)
        drawText(size, at: CGPoint(x: rect.minX + 6, y: rect.midY + 2), font: .systemFont(ofSize: 9.5, weight: .medium), color: color(0x1B2B3B), maxWidth: rect.width - 12, alignment: .center)
    }
    if let badge, rect.width > 80 && rect.height > 26 {
        let bw: CGFloat = 56
        fillRounded(ctx, CGRect(x: rect.maxX - bw - 5, y: rect.minY + 5, width: bw, height: 15), radius: 3, fill: highlight ?? color(0x222222))
        drawText(badge, at: CGPoint(x: rect.maxX - bw - 5, y: rect.minY + 6.5), font: .systemFont(ofSize: 8.5, weight: .bold), color: .white, maxWidth: bw, alignment: .center)
    }
}

// Column 1: Library / Developer & AI Tools (Left half)
let col1W = tm.width * 0.54
let devRect = CGRect(x: tm.minX, y: tm.minY, width: col1W - 4, height: tm.height * 0.56 - 4)
drawFolder(devRect, title: "Library / Developer", size: "58.6 GB")

let simRect = CGRect(x: devRect.minX + 6, y: devRect.minY + 22, width: devRect.width * 0.56 - 8, height: devRect.height - 28)
drawFolder(simRect, title: "CoreSimulator", size: "34.2 GB", fill: color(0xCAA170))
drawFile(CGRect(x: simRect.minX + 6, y: simRect.minY + 22, width: simRect.width - 12, height: simRect.height * 0.52 - 14),
         name: "iOS_18_Runtime_A.dmg", size: "6.4 GB", highlight: color(0xE04844), badge: "SELECT")
drawFile(CGRect(x: simRect.minX + 6, y: simRect.minY + 22 + simRect.height * 0.52 - 8, width: simRect.width - 12, height: simRect.height * 0.48 - 20),
         name: "iOS_18_Runtime_B.dmg", size: "6.4 GB", highlight: color(0x2EAD64), badge: "KEEP")

let ddRect = CGRect(x: simRect.maxX + 6, y: devRect.minY + 22, width: devRect.maxX - simRect.maxX - 12, height: devRect.height - 28)
drawFolder(ddRect, title: "DerivedData", size: "24.4 GB", fill: color(0xCAA170))
drawFile(CGRect(x: ddRect.minX + 6, y: ddRect.minY + 22, width: ddRect.width - 12, height: ddRect.height * 0.56 - 16),
         name: "ByteHound-build.index", size: "13.2 GB")
drawFile(CGRect(x: ddRect.minX + 6, y: ddRect.minY + 22 + ddRect.height * 0.56 - 10, width: ddRect.width - 12, height: ddRect.height * 0.44 - 18),
         name: "Xcode_Previews.cache", size: "11.2 GB")

// Bottom-left: AI Coding Agents & Docker
let aiRect = CGRect(x: tm.minX, y: devRect.maxY + 6, width: col1W - 4, height: tm.maxY - devRect.maxY - 6)
drawFolder(aiRect, title: ".codex & AI Tooling", size: "41.8 GB")
let codexRect = CGRect(x: aiRect.minX + 6, y: aiRect.minY + 22, width: aiRect.width * 0.54 - 8, height: aiRect.height - 28)
drawFolder(codexRect, title: ".codex / worktrees", size: "22.4 GB", fill: color(0xCAA170))
drawFile(CGRect(x: codexRect.minX + 6, y: codexRect.minY + 22, width: codexRect.width - 12, height: codexRect.height * 0.5 - 14),
         name: "snapshot_worktree_01.tar", size: "4.8 GB", highlight: color(0xE04844), badge: "SELECT")
drawFile(CGRect(x: codexRect.minX + 6, y: codexRect.minY + 22 + codexRect.height * 0.5 - 8, width: codexRect.width - 12, height: codexRect.height * 0.5 - 20),
         name: "tmp_build_cache.bin", size: "17.6 GB")

let ollamaRect = CGRect(x: codexRect.maxX + 6, y: aiRect.minY + 22, width: aiRect.maxX - codexRect.maxX - 12, height: aiRect.height - 28)
drawFolder(ollamaRect, title: ".ollama / models", size: "19.4 GB", fill: color(0xCAA170))
drawFile(CGRect(x: ollamaRect.minX + 6, y: ollamaRect.minY + 22, width: ollamaRect.width - 12, height: ollamaRect.height - 28),
         name: "qwen2.5-coder-32b.gguf", size: "19.4 GB")

// Column 2: Media, Downloads, Free Space & Unknown Space
let col2X = tm.minX + col1W + 2
let col2W = tm.maxX - col2X
let mediaRect = CGRect(x: col2X, y: tm.minY, width: col2W, height: tm.height * 0.48 - 4)
drawFolder(mediaRect, title: "Movies & Downloads", size: "56.2 GB")
drawFile(CGRect(x: mediaRect.minX + 6, y: mediaRect.minY + 22, width: mediaRect.width - 12, height: mediaRect.height * 0.48 - 14),
         name: "4K_Demo_Master.mov", size: "4.2 GB", highlight: color(0x2EAD64), badge: "KEEP")
drawFile(CGRect(x: mediaRect.minX + 6, y: mediaRect.minY + 22 + mediaRect.height * 0.48 - 8, width: mediaRect.width - 12, height: mediaRect.height * 0.52 - 20),
         name: "Downloads / 4K_Demo_Master.mov", size: "4.2 GB", highlight: color(0xE04844), badge: "SELECT")

// Free Space + Unknown Space
let synthTop = mediaRect.maxY + 6
let synthH = tm.maxY - synthTop
let freeRect = CGRect(x: col2X, y: synthTop, width: col2W * 0.62 - 3, height: synthH)
fillRounded(ctx, freeRect, radius: 3, fill: color(0x4E8B52), stroke: color(0x2E5831), lineWidth: 1.2)
drawText("Free Space", at: CGPoint(x: freeRect.minX + 6, y: freeRect.midY - 14), font: .systemFont(ofSize: 12.5, weight: .bold), color: .white, maxWidth: freeRect.width - 12, alignment: .center)
drawText("164.2 GB", at: CGPoint(x: freeRect.minX + 6, y: freeRect.midY + 4), font: .systemFont(ofSize: 11, weight: .medium), color: color(0xE4F5E5), maxWidth: freeRect.width - 12, alignment: .center)

let unkRect = CGRect(x: freeRect.maxX + 6, y: synthTop, width: col2X + col2W - (freeRect.maxX + 6), height: synthH)
fillRounded(ctx, unkRect, radius: 3, fill: color(0x7B7B7B), stroke: color(0x4F4F4F), lineWidth: 1.2)
drawText("Unknown", at: CGPoint(x: unkRect.minX + 4, y: unkRect.midY - 22), font: .systemFont(ofSize: 11.5, weight: .bold), color: .white, maxWidth: unkRect.width - 8, alignment: .center)
drawText("Space", at: CGPoint(x: unkRect.minX + 4, y: unkRect.midY - 7), font: .systemFont(ofSize: 11.5, weight: .bold), color: .white, maxWidth: unkRect.width - 8, alignment: .center)
drawText("18.4 GB", at: CGPoint(x: unkRect.minX + 4, y: unkRect.midY + 10), font: .systemFont(ofSize: 10.5, weight: .medium), color: color(0xEAEAEA), maxWidth: unkRect.width - 8, alignment: .center)

// Split Divider with subtle grip handle
ctx.setFillColor(color(0x3D3935).cgColor)
ctx.fill(CGRect(x: dividerX, y: contentTop, width: 1.5, height: contentH))

// MARK: - Right Resizable Duplicates Sidebar
fillRounded(ctx, sideRect, radius: 0, fill: color(0x252423))

// Sidebar Header
var sy = sideRect.minY + 10
drawText("Duplicates", at: CGPoint(x: sideRect.minX + 14, y: sy), font: .systemFont(ofSize: 14, weight: .bold), color: color(0xF5F2EE))
// Auto-stretch, Options, Rescan, Close buttons
fillRounded(ctx, CGRect(x: sideRect.maxX - 156, y: sy - 2, width: 26, height: 22), radius: 4, fill: color(0x343230), stroke: color(0x4C4844), lineWidth: 0.8)
drawText("↔", at: CGPoint(x: sideRect.maxX - 156, y: sy), font: .systemFont(ofSize: 12, weight: .semibold), color: color(0xDCD7D1), maxWidth: 26, alignment: .center)
fillRounded(ctx, CGRect(x: sideRect.maxX - 124, y: sy - 2, width: 26, height: 22), radius: 4, fill: color(0x343230), stroke: color(0x4C4844), lineWidth: 0.8)
drawText("⚙", at: CGPoint(x: sideRect.maxX - 124, y: sy), font: .systemFont(ofSize: 12), color: color(0xDCD7D1), maxWidth: 26, alignment: .center)
fillRounded(ctx, CGRect(x: sideRect.maxX - 92, y: sy - 2, width: 62, height: 22), radius: 5, fill: color(0x0A84FF))
drawText("Rescan", at: CGPoint(x: sideRect.maxX - 92, y: sy + 1), font: .systemFont(ofSize: 11.5, weight: .semibold), color: .white, maxWidth: 62, alignment: .center)
drawText("✕", at: CGPoint(x: sideRect.maxX - 22, y: sy + 1), font: .systemFont(ofSize: 12, weight: .semibold), color: color(0x9E9891))

sy += 30
ctx.setFillColor(color(0x373431).cgColor)
ctx.fill(CGRect(x: sideRect.minX, y: sy, width: sideRect.width, height: 1))
sy += 1

// Summary Strip
fillRounded(ctx, CGRect(x: sideRect.minX, y: sy, width: sideRect.width, height: 56), radius: 0, fill: color(0x2C2A28))
drawText("Reclaimable: 18.4 GB", at: CGPoint(x: sideRect.minX + 14, y: sy + 8), font: .systemFont(ofSize: 14, weight: .bold), color: color(0xF5A623))
drawText("☑ Highlight on map (:dup)", at: CGPoint(x: sideRect.maxX - 178, y: sy + 9), font: .systemFont(ofSize: 11.5, weight: .medium), color: color(0xDCD7D1))
drawText("142 groups • scanned in 14.2s", at: CGPoint(x: sideRect.minX + 14, y: sy + 27), font: .systemFont(ofSize: 11), color: color(0xABA49B))
drawText("Skipped: 14 280 cloud, 48 hardlinks, 312 APFS clones", at: CGPoint(x: sideRect.minX + 14, y: sy + 41), font: .systemFont(ofSize: 10), color: color(0x8A837A))
sy += 56
ctx.setFillColor(color(0x373431).cgColor)
ctx.fill(CGRect(x: sideRect.minX, y: sy, width: sideRect.width, height: 1))
sy += 8

// Segmented Tabs + Smart Select
let tabW: CGFloat = 292
fillRounded(ctx, CGRect(x: sideRect.minX + 12, y: sy, width: tabW, height: 24), radius: 6, fill: color(0x1C1B1A), stroke: color(0x3B3835), lineWidth: 0.8)
fillRounded(ctx, CGRect(x: sideRect.minX + 14, y: sy + 2, width: tabW / 2 - 2, height: 20), radius: 4.5, fill: color(0x464340))
drawText("Files (142)", at: CGPoint(x: sideRect.minX + 14, y: sy + 5), font: .systemFont(ofSize: 11.5, weight: .semibold), color: .white, maxWidth: tabW / 2 - 2, alignment: .center)
drawText("Folders (28)", at: CGPoint(x: sideRect.minX + 14 + tabW / 2, y: sy + 5), font: .systemFont(ofSize: 11.5, weight: .medium), color: color(0xB5AFA8), maxWidth: tabW / 2 - 2, alignment: .center)
drawText("✦ Smart Select ▾", at: CGPoint(x: sideRect.maxX - 134, y: sy + 5), font: .systemFont(ofSize: 11.5, weight: .medium), color: color(0xE0DBD4))
sy += 32

// Card 1: Xcode CoreSimulator Runtime (Expanded with Official Terminal Command Strip!)
let c1H: CGFloat = 194
let c1Rect = CGRect(x: sideRect.minX + 10, y: sy, width: sideRect.width - 20, height: c1H)
fillRounded(ctx, c1Rect, radius: 7, fill: color(0x2D2B29), stroke: color(0x0A84FF), lineWidth: 1.5)

drawText("▾  iOS_18_Runtime_Restore.dmg", at: CGPoint(x: c1Rect.minX + 10, y: c1Rect.minY + 8), font: .systemFont(ofSize: 12.5, weight: .semibold), color: color(0xF5F2EE))
drawText("6.40 GB", at: CGPoint(x: c1Rect.maxX - 96, y: c1Rect.minY + 9), font: .monospacedSystemFont(ofSize: 11.5, weight: .semibold), color: color(0xECE8E2), maxWidth: 66, alignment: .right)
drawText("🔍", at: CGPoint(x: c1Rect.maxX - 24, y: c1Rect.minY + 8), font: .systemFont(ofSize: 11), color: color(0xA6A098))
drawText("2 copies • save 6.40 GB", at: CGPoint(x: c1Rect.minX + 24, y: c1Rect.minY + 26), font: .systemFont(ofSize: 10.5), color: color(0x9C958D))
_ = drawBadge(ctx, text: "● Safe to clean", at: CGPoint(x: c1Rect.minX + 162, y: c1Rect.minY + 24), tint: color(0x32D74B))

// Advice & Official Command Strip inside Card 1
let adv1Rect = CGRect(x: c1Rect.minX + 1, y: c1Rect.minY + 46, width: c1Rect.width - 2, height: 58)
fillRounded(ctx, adv1Rect, radius: 0, fill: color(0x32D74B, alpha: 0.10))
drawText("🟢 Xcode Simulator runtimes & caches — prune safely with official CLI:", at: CGPoint(x: adv1Rect.minX + 10, y: adv1Rect.minY + 6), font: .systemFont(ofSize: 10.5), color: color(0xC9C2B9), maxWidth: adv1Rect.width - 20)
let cmd1Rect = CGRect(x: adv1Rect.minX + 10, y: adv1Rect.minY + 26, width: adv1Rect.width - 20, height: 24)
fillRounded(ctx, cmd1Rect, radius: 5, fill: color(0x1B1A19), stroke: color(0x3E3B38), lineWidth: 0.8)
drawText("xcrun simctl delete unavailable", at: CGPoint(x: cmd1Rect.minX + 8, y: cmd1Rect.minY + 5), font: .monospacedSystemFont(ofSize: 10.5, weight: .medium), color: color(0xA8E6B0))
drawText("⧉  >_", at: CGPoint(x: cmd1Rect.maxX - 42, y: cmd1Rect.minY + 5), font: .monospacedSystemFont(ofSize: 11, weight: .semibold), color: color(0xD8D3CC))

// Card 1 File Rows
let r1Y = adv1Rect.maxY + 8
drawText("☑", at: CGPoint(x: c1Rect.minX + 10, y: r1Y), font: .systemFont(ofSize: 13), color: color(0xFF453A))
drawText("~/Library/Developer/CoreSimulator/Caches/Runtime_A", at: CGPoint(x: c1Rect.minX + 30, y: r1Y + 1), font: .systemFont(ofSize: 11), color: color(0xEAE5DF), maxWidth: 295)
drawText("19.08.2026", at: CGPoint(x: c1Rect.minX + 30, y: r1Y + 16), font: .systemFont(ofSize: 10), color: color(0x8F8981))
drawText("👁  🔍  📁  ⌖", at: CGPoint(x: c1Rect.maxX - 90, y: r1Y + 4), font: .systemFont(ofSize: 11), color: color(0xA8A29A))

let r2Y = r1Y + 38
drawText("☐", at: CGPoint(x: c1Rect.minX + 10, y: r2Y), font: .systemFont(ofSize: 13), color: color(0x30D158))
drawText("~/Library/Developer/CoreSimulator/Images/Runtime_B", at: CGPoint(x: c1Rect.minX + 30, y: r2Y + 1), font: .systemFont(ofSize: 11), color: color(0xEAE5DF), maxWidth: 295)
drawText("24.08.2026  •  Keep original", at: CGPoint(x: c1Rect.minX + 30, y: r2Y + 16), font: .systemFont(ofSize: 10), color: color(0x30D158))
drawText("👁  🔍  📁  ⌖", at: CGPoint(x: c1Rect.maxX - 90, y: r2Y + 4), font: .systemFont(ofSize: 11), color: color(0xA8A29A))

sy += c1H + 8

// Card 2: OpenAI Codex Worktree Cache (Expanded with AI Coding Cleanup Strip!)
let c2H: CGFloat = 152
let c2Rect = CGRect(x: sideRect.minX + 10, y: sy, width: sideRect.width - 20, height: c2H)
fillRounded(ctx, c2Rect, radius: 7, fill: color(0x2D2B29), stroke: color(0x46423D), lineWidth: 1)

drawText("▾  snapshot_worktree_01.tar", at: CGPoint(x: c2Rect.minX + 10, y: c2Rect.minY + 8), font: .systemFont(ofSize: 12.5, weight: .semibold), color: color(0xF5F2EE))
drawText("4.80 GB", at: CGPoint(x: c2Rect.maxX - 96, y: c2Rect.minY + 9), font: .monospacedSystemFont(ofSize: 11.5, weight: .semibold), color: color(0xECE8E2), maxWidth: 66, alignment: .right)
drawText("🔍", at: CGPoint(x: c2Rect.maxX - 24, y: c2Rect.minY + 8), font: .systemFont(ofSize: 11), color: color(0xA6A098))
drawText("2 copies • save 4.80 GB", at: CGPoint(x: c2Rect.minX + 24, y: c2Rect.minY + 26), font: .systemFont(ofSize: 10.5), color: color(0x9C958D))
_ = drawBadge(ctx, text: "● Safe to clean", at: CGPoint(x: c2Rect.minX + 162, y: c2Rect.minY + 24), tint: color(0x32D74B))

let adv2Rect = CGRect(x: c2Rect.minX + 1, y: c2Rect.minY + 46, width: c2Rect.width - 2, height: 54)
fillRounded(ctx, adv2Rect, radius: 0, fill: color(0x32D74B, alpha: 0.10))
drawText("🟢 OpenAI Codex temp worktrees & caches — safe to clean when idle:", at: CGPoint(x: adv2Rect.minX + 10, y: adv2Rect.minY + 5), font: .systemFont(ofSize: 10.5), color: color(0xC9C2B9), maxWidth: adv2Rect.width - 20)
let cmd2Rect = CGRect(x: adv2Rect.minX + 10, y: adv2Rect.minY + 24, width: adv2Rect.width - 20, height: 23)
fillRounded(ctx, cmd2Rect, radius: 5, fill: color(0x1B1A19), stroke: color(0x3E3B38), lineWidth: 0.8)
drawText("rm -rf ~/.codex/tmp/* ~/.codex/worktrees/*", at: CGPoint(x: cmd2Rect.minX + 8, y: cmd2Rect.minY + 4.5), font: .monospacedSystemFont(ofSize: 10.5, weight: .medium), color: color(0xA8E6B0))
drawText("⧉  >_", at: CGPoint(x: cmd2Rect.maxX - 42, y: cmd2Rect.minY + 4.5), font: .monospacedSystemFont(ofSize: 11, weight: .semibold), color: color(0xD8D3CC))

let r3Y = adv2Rect.maxY + 8
drawText("☑", at: CGPoint(x: c2Rect.minX + 10, y: r3Y), font: .systemFont(ofSize: 13), color: color(0xFF453A))
drawText("~/.codex/worktrees/8f4a2/artifacts", at: CGPoint(x: c2Rect.minX + 30, y: r3Y + 1), font: .systemFont(ofSize: 11), color: color(0xEAE5DF), maxWidth: 295)
drawText("22.08.2026", at: CGPoint(x: c2Rect.minX + 30, y: r3Y + 16), font: .systemFont(ofSize: 10), color: color(0x8F8981))
drawText("👁  🔍  📁  ⌖", at: CGPoint(x: c2Rect.maxX - 90, y: r3Y + 4), font: .systemFont(ofSize: 11), color: color(0xA8A29A))

sy += c2H + 8

// Card 3: 4K_Demo_Master.mov (Collapsed)
let c3H: CGFloat = 46
let c3Rect = CGRect(x: sideRect.minX + 10, y: sy, width: sideRect.width - 20, height: c3H)
fillRounded(ctx, c3Rect, radius: 7, fill: color(0x2D2B29), stroke: color(0x46423D), lineWidth: 1)
drawText("▸  4K_Demo_Master.mov", at: CGPoint(x: c3Rect.minX + 10, y: c3Rect.minY + 8), font: .systemFont(ofSize: 12.5, weight: .semibold), color: color(0xF5F2EE))
drawText("4.20 GB", at: CGPoint(x: c3Rect.maxX - 96, y: c3Rect.minY + 9), font: .monospacedSystemFont(ofSize: 11.5, weight: .semibold), color: color(0xECE8E2), maxWidth: 66, alignment: .right)
drawText("🔍", at: CGPoint(x: c3Rect.maxX - 24, y: c3Rect.minY + 8), font: .systemFont(ofSize: 11), color: color(0xA6A098))
drawText("2 copies • save 4.20 GB", at: CGPoint(x: c3Rect.minX + 24, y: c3Rect.minY + 26), font: .systemFont(ofSize: 10.5), color: color(0x9C958D))
_ = drawBadge(ctx, text: "● Review first", at: CGPoint(x: c3Rect.minX + 162, y: c3Rect.minY + 24), tint: color(0xFF9F0A))

// Sidebar Bottom Action Footer
let footH: CGFloat = 68
let footY = sideRect.maxY - footH
ctx.setFillColor(color(0x3A3632).cgColor)
ctx.fill(CGRect(x: sideRect.minX, y: footY, width: sideRect.width, height: 1))
fillRounded(ctx, CGRect(x: sideRect.minX, y: footY + 1, width: sideRect.width, height: footH - 1), radius: 0, fill: color(0x2C2A28))
drawText("Selected: 142 (18.4 GB)", at: CGPoint(x: sideRect.minX + 14, y: footY + 10), font: .systemFont(ofSize: 12, weight: .semibold), color: color(0xF2EEE8))

let bY = footY + 32
fillRounded(ctx, CGRect(x: sideRect.minX + 14, y: bY, width: 124, height: 26), radius: 6, fill: color(0xD93832))
drawText("🗑  Move to Trash", at: CGPoint(x: sideRect.minX + 14, y: bY + 6), font: .systemFont(ofSize: 11.5, weight: .semibold), color: .white, maxWidth: 124, alignment: .center)

fillRounded(ctx, CGRect(x: sideRect.minX + 146, y: bY, width: 158, height: 26), radius: 6, fill: color(0x2E5E3E), stroke: color(0x45B36B), lineWidth: 1.2)
drawText("⧉  APFS Clone (0-Loss)", at: CGPoint(x: sideRect.minX + 146, y: bY + 6), font: .systemFont(ofSize: 11.5, weight: .semibold), color: color(0xD4F8DE), maxWidth: 158, alignment: .center)

fillRounded(ctx, CGRect(x: sideRect.minX + 312, y: bY, width: 92, height: 26), radius: 6, fill: color(0x3B3835), stroke: color(0x544F4A), lineWidth: 0.9)
drawText("🏷  Tag Red", at: CGPoint(x: sideRect.minX + 312, y: bY + 6), font: .systemFont(ofSize: 11.5, weight: .medium), color: color(0xECE7E1), maxWidth: 92, alignment: .center)

// MARK: - Bottom Status Bar
let stY = winRect.maxY - statusH
fillRounded(ctx, CGRect(x: winRect.minX, y: stY, width: winRect.width, height: statusH), radius: 0, fill: color(0x2B2826))
ctx.setFillColor(color(0x3C3733).cgColor)
ctx.fill(CGRect(x: winRect.minX, y: stY, width: winRect.width, height: 1))
drawText("218.4 GB scanned • 0.0% idle CPU • 18.4 GB reclaimable duplicates • 0 cloud files hydrated", at: CGPoint(x: winRect.minX + 14, y: stY + 5), font: .systemFont(ofSize: 11), color: color(0xADA69D))
drawText("100% of root • ● Live FSEvents", at: CGPoint(x: winRect.maxX - 210, y: stY + 5), font: .systemFont(ofSize: 11), color: color(0x98D89E), maxWidth: 196, alignment: .right)

ctx.restoreGState()
NSGraphicsContext.restoreGraphicsState()

let pngData = rep.representation(using: .png, properties: [:])!
let outURL = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: outURL)
print("Generated \(outPath) (\(pngData.count / 1024) KB)")
