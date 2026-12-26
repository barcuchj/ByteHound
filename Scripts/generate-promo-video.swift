#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// ByteHound v1.1.0 — Full 6-Act HD Product Walkthrough Video Renderer (1280x760 @ 30 FPS)
// Streams raw BGRA frames directly to stdout so FFmpeg encodes crisp MP4 / WebM / GIF with zero temp PNGs!
//
// Storyboard (24.0s = 720 frames @ 30 FPS):
//   Act 1 (0.0–3.5s):  Start Dialog -> click Scan -> Live getattrlistbulk scan growing & flashing blocks
//   Act 2 (3.5–8.0s):  Smooth cubic-eased DynaZoom In (Users/alex -> Developer) -> Zoom Out to full disk
//   Act 3 (8.0–12.0s): File Classes palette (Cmd+T) -> Single-line filter `*.mp4;>1gb` + Gray-Out (Cmd+G)
//   Act 4 (12.0–18.0s): Duplicates Sidebar (Cmd+D) -> Streaming progress -> Header highlight (KEEP/SELECT)
//                       -> Smart Select -> APFS Clone (0-Loss) freeing 18.4 GB while keeping all files
//   Act 5 (18.0–22.8s): Smart Cleanup Sidebar (Shift+Cmd+D) -> 46.2 GB savings + grayed 0 B rules
//                       -> Official Terminal CLI (`xcrun simctl delete unavailable`) -> Live GB update
//   Act 6 (22.8–24.0s): Clean summary outro frame for seamless looping

let W: Int = 1280
let H: Int = 760
let fps: Double = 30.0
let totalDuration: Double = 24.0
let totalFrames: Int = Int(totalDuration * fps)

let isPreviewMode = CommandLine.arguments.contains("--keyframes")
let previewDir = CommandLine.arguments.count > 2 && isPreviewMode ? CommandLine.arguments[2] : "build/video_keyframes"

// MARK: - Math & Easing Helpers

@inline(__always)
func clamp01(_ x: Double) -> Double { max(0, min(1, x)) }

@inline(__always)
func progress(_ t: Double, _ a: Double, _ b: Double) -> Double {
    guard b > a else { return t >= b ? 1 : 0 }
    return clamp01((t - a) / (b - a))
}

@inline(__always)
func easeInOutCubic(_ x: Double) -> Double {
    let t = clamp01(x)
    return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
}

@inline(__always)
func easeOutCubic(_ x: Double) -> Double {
    let t = clamp01(x)
    return 1 - pow(1 - t, 3)
}

@inline(__always)
func lerp(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat {
    a + (b - a) * CGFloat(clamp01(t))
}

func lerpRect(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
    CGRect(
        x: lerp(a.origin.x, b.origin.x, t),
        y: lerp(a.origin.y, b.origin.y, t),
        width: lerp(a.width, b.width, t),
        height: lerp(a.height, b.height, t)
    )
}

func lerpColor(_ a: NSColor, _ b: NSColor, _ t: Double) -> NSColor {
    let k = CGFloat(clamp01(t))
    return NSColor(
        srgbRed: a.redComponent + (b.redComponent - a.redComponent) * k,
        green: a.greenComponent + (b.greenComponent - a.greenComponent) * k,
        blue: a.blueComponent + (b.blueComponent - a.blueComponent) * k,
        alpha: a.alphaComponent + (b.alphaComponent - a.alphaComponent) * k
    )
}

func col(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
        green: CGFloat((hex >> 8) & 0xFF) / 255.0,
        blue: CGFloat(hex & 0xFF) / 255.0,
        alpha: alpha
    )
}

func shade(_ c: NSColor, depth: Int) -> NSColor {
    let f = CGFloat(max(0.50, 1.0 - Double(max(0, depth - 1)) * 0.13))
    return NSColor(srgbRed: c.redComponent * f, green: c.greenComponent * f, blue: c.blueComponent * f, alpha: c.alphaComponent)
}

func grayed(_ c: NSColor) -> NSColor {
    let lum = 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
    let m = 0.34 * 0.6 + 0.66 * lum * 0.55
    return NSColor(srgbRed: m, green: m, blue: m, alpha: 0.78)
}

func classColor(ext: String) -> NSColor {
    switch ext {
    case "mp4", "mov": return col(0xE05A52)
    case "dng", "heic", "psd": return col(0x52B86A)
    case "dmg", "zip", "tar", "xip": return col(0x9E67D4)
    case "swift", "bin", "cache", "index": return col(0x38B2AC)
    case "gguf", "raw": return col(0xE88D3E)
    case "pdf", "flac": return col(0x5094DF)
    default: return col(0x7CB3E6)
    }
}

// MARK: - Demo Disk Tree & Squarified Layout Engine

enum NodeKind { case drive, folder, file, freeSpace, unknownSpace }

final class DemoNode {
    let id: Int
    let name: String
    let ext: String
    let kind: NodeKind
    var sizeGB: Double
    let isDupKeep: Bool
    let isDupRemove: Bool
    let isCleanupHighlight: Bool
    var children: [DemoNode]

    init(
        _ id: Int,
        _ name: String,
        kind: NodeKind,
        sizeGB: Double = 0,
        dupKeep: Bool = false,
        dupRemove: Bool = false,
        cleanupHL: Bool = false,
        children: [DemoNode] = []
    ) {
        self.id = id
        self.name = name
        if kind == .file, let dot = name.lastIndex(of: ".") {
            self.ext = String(name[name.index(after: dot)...]).lowercased()
        } else {
            self.ext = ""
        }
        self.kind = kind
        self.sizeGB = children.isEmpty ? sizeGB : children.reduce(0) { $0 + $1.sizeGB }
        self.isDupKeep = dupKeep
        self.isDupRemove = dupRemove
        self.isCleanupHighlight = cleanupHL
        self.children = children
    }

    func effectiveSize(freeBonusGB: Double = 0, apfsDone: Bool = false, simCleaned: Bool = false) -> Double {
        if kind == .freeSpace { return sizeGB + freeBonusGB }
        if id == 122 && (apfsDone || simCleaned) { return 0.4 }
        if id == 124 && simCleaned { return 0.6 }
        if id == 132 && apfsDone { return 0.4 }
        if id == 141 && apfsDone { return 25.4 }
        if children.isEmpty { return sizeGB }
        return children.reduce(0) { $0 + $1.effectiveSize(freeBonusGB: freeBonusGB, apfsDone: apfsDone, simCleaned: simCleaned) }
    }
}

struct DemoTreeSet {
    let root: DemoNode
    let users: DemoNode
    let developer: DemoNode
}

func makeDemoTree() -> DemoTreeSet {
    let coreSim = DemoNode(121, "CoreSimulator", kind: .folder, cleanupHL: true, children: [
        DemoNode(122, "iOS_18_Runtime_A.dmg", kind: .file, sizeGB: 9.8, dupRemove: true, cleanupHL: true),
        DemoNode(123, "iOS_18_Runtime_B.dmg", kind: .file, sizeGB: 9.8, dupKeep: true, cleanupHL: true),
        DemoNode(124, "WatchOS_Cache.bin", kind: .file, sizeGB: 6.6, cleanupHL: true)
    ])
    let derived = DemoNode(125, "DerivedData", kind: .folder, cleanupHL: true, children: [
        DemoNode(126, "ByteHound.index", kind: .file, sizeGB: 11.4, cleanupHL: true),
        DemoNode(127, "SwiftUI_Previews.cache", kind: .file, sizeGB: 7.2, cleanupHL: true)
    ])
    let developer = DemoNode(120, "Library / Developer", kind: .folder, children: [coreSim, derived])

    let aiTools = DemoNode(130, ".codex & AI Tooling", kind: .folder, children: [
        DemoNode(131, ".codex / tmp", kind: .folder, cleanupHL: true, children: [
            DemoNode(132, "worktree_snap_01.tar", kind: .file, sizeGB: 6.4, dupRemove: true, cleanupHL: true),
            DemoNode(133, "agent_build.bin", kind: .file, sizeGB: 5.0, cleanupHL: true)
        ]),
        DemoNode(134, ".ollama / models", kind: .folder, children: [
            DemoNode(135, "qwen2.5-coder.gguf", kind: .file, sizeGB: 18.2),
            DemoNode(136, "llama3.3-q4.gguf", kind: .file, sizeGB: 8.6)
        ])
    ])

    let media = DemoNode(110, "Movies & Photos", kind: .folder, children: [
        DemoNode(111, "Alps_4K_Master.mp4", kind: .file, sizeGB: 28.4, dupKeep: true),
        DemoNode(112, "Iceland_Drone.mp4", kind: .file, sizeGB: 19.6),
        DemoNode(113, "Studio_Edit.mov", kind: .file, sizeGB: 14.2),
        DemoNode(114, "RAW_Selects.dng", kind: .file, sizeGB: 16.5),
        DemoNode(115, "Client_Shoots.heic", kind: .file, sizeGB: 9.2)
    ])

    let downloads = DemoNode(140, "Downloads", kind: .folder, children: [
        DemoNode(141, "Alps_4K_Master.mp4", kind: .file, sizeGB: 28.4, dupRemove: true),
        DemoNode(142, "Xcode_16.xip", kind: .file, sizeGB: 11.8),
        DemoNode(143, "Deck_Final.pdf", kind: .file, sizeGB: 4.4)
    ])

    let users = DemoNode(10, "Users / alex", kind: .folder, children: [media, developer, aiTools, downloads])

    let apps = DemoNode(20, "Applications", kind: .folder, children: [
        DemoNode(21, "Xcode.app", kind: .file, sizeGB: 16.4),
        DemoNode(22, "Docker.raw", kind: .file, sizeGB: 12.2),
        DemoNode(23, "FinalCutPro.app", kind: .file, sizeGB: 9.4)
    ])

    let root = DemoNode(1, "Macintosh HD", kind: .drive, children: [
        users,
        DemoNode(900, "Free Space", kind: .freeSpace, sizeGB: 132.0),
        apps,
        DemoNode(901, "Unknown Space", kind: .unknownSpace, sizeGB: 18.4, cleanupHL: true)
    ])

    return DemoTreeSet(root: root, users: users, developer: developer)
}

struct LayoutRect {
    let node: DemoNode
    let frame: CGRect
    let depth: Int
    let expanded: Bool
}

func squarify(_ nodes: [(DemoNode, Double)], bounds: CGRect) -> [(DemoNode, CGRect)] {
    let sorted = nodes.filter { $0.1 > 0.01 }.sorted { $0.1 > $1.1 }
    let total = sorted.reduce(0.0) { $0 + $1.1 }
    guard total > 0, bounds.width > 1, bounds.height > 1 else { return [] }
    let areaTotal = Double(bounds.width * bounds.height)
    let areas = sorted.map { ($0.1 / total) * areaTotal }

    var out: [(DemoNode, CGRect)] = []
    var rem = bounds
    var idx = 0

    func worst(_ sum: Double, _ minA: Double, _ maxA: Double, _ side: Double) -> Double {
        guard minA > 0, sum > 0 else { return .greatestFiniteMagnitude }
        let s2 = side * side
        let sum2 = sum * sum
        return max((s2 * maxA) / (sum2 * 1.15), (sum2 * 1.15) / (s2 * minA))
    }

    while idx < sorted.count && rem.width > 0.5 && rem.height > 0.5 {
        let horiz = (rem.width / 1.15) < rem.height
        let side = Double(horiz ? rem.width : rem.height)
        var end = idx + 1
        var sum = areas[idx], minA = areas[idx], maxA = areas[idx]
        var curW = worst(sum, minA, maxA, side)

        while end < sorted.count {
            let na = areas[end]
            let cw = worst(sum + na, min(minA, na), max(maxA, na), side)
            if cw <= curW {
                sum += na; minA = min(minA, na); maxA = max(maxA, na); curW = cw; end += 1
            } else { break }
        }

        if horiz {
            let h = min(rem.height, CGFloat(sum / Double(rem.width)))
            var cx = rem.minX
            for i in idx..<end {
                let w = (i == end - 1) ? max(0, rem.maxX - cx) : (h > 0 ? CGFloat(areas[i]) / h : 0)
                out.append((sorted[i].0, CGRect(x: cx, y: rem.minY, width: w, height: h)))
                cx += w
            }
            rem = CGRect(x: rem.minX, y: rem.minY + h, width: rem.width, height: max(0, rem.height - h))
        } else {
            let w = min(rem.width, CGFloat(sum / Double(rem.height)))
            var cy = rem.minY
            for i in idx..<end {
                let h = (i == end - 1) ? max(0, rem.maxY - cy) : (w > 0 ? CGFloat(areas[i]) / w : 0)
                out.append((sorted[i].0, CGRect(x: rem.minX, y: cy, width: w, height: h)))
                cy += h
            }
            rem = CGRect(x: rem.minX + w, y: rem.minY, width: max(0, rem.width - w), height: rem.height)
        }
        idx = end
    }
    return out
}

func computeLayout(
    focus: DemoNode,
    bounds: CGRect,
    maxDepth: Int,
    freeBonusGB: Double = 0,
    apfsDone: Bool = false,
    simCleaned: Bool = false
) -> [LayoutRect] {
    var out: [LayoutRect] = []
    let rootH: CGFloat = 20
    let pad: CGFloat = 3
    out.append(LayoutRect(node: focus, frame: bounds, depth: 0, expanded: true))
    let inner = CGRect(x: bounds.minX + pad, y: bounds.minY + rootH, width: bounds.width - pad * 2, height: bounds.height - rootH - pad)

    func recurse(_ parent: DemoNode, in rect: CGRect, depth: Int) {
        let weighted = parent.children.map { ($0, $0.effectiveSize(freeBonusGB: freeBonusGB, apfsDone: apfsDone, simCleaned: simCleaned)) }
        let laid = squarify(weighted, bounds: rect)
        for (child, r) in laid {
            if r.width < 10 || r.height < 10 { continue }
            let expand = (child.kind == .folder && !child.children.isEmpty && depth <= maxDepth && r.width > 56 && r.height > 40)
            out.append(LayoutRect(node: child, frame: r, depth: depth, expanded: expand))
            if expand {
                let sub = CGRect(x: r.minX + pad, y: r.minY + 18, width: r.width - pad * 2, height: r.height - 18 - pad)
                if sub.width > 10 && sub.height > 10 {
                    recurse(child, in: sub, depth: depth + 1)
                }
            }
        }
    }
    recurse(focus, in: inner, depth: 1)
    return out
}

// MARK: - CoreGraphics Drawing Helpers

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
        str.draw(in: CGRect(x: point.x, y: point.y, width: maxWidth, height: font.pointSize * 1.55))
    } else {
        str.draw(at: point)
    }
}

func drawBadge(_ ctx: CGContext, text: String, at origin: CGPoint, tint: NSColor, alpha: CGFloat = 1.0) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    let size = (text as NSString).size(withAttributes: [.font: font])
    let w = ceil(size.width) + 10
    fillRounded(ctx, CGRect(x: origin.x, y: origin.y, width: w, height: 15), radius: 4, fill: tint.withAlphaComponent(0.18 * alpha), stroke: tint.withAlphaComponent(0.45 * alpha), lineWidth: 0.75)
    drawText(text, at: CGPoint(x: origin.x + 5, y: origin.y + 1.5), font: font, color: tint.withAlphaComponent(alpha))
    return w
}

func drawCursor(_ ctx: CGContext, at pt: CGPoint, clickPulse: Double = 0) {
    if clickPulse > 0.01 {
        let r = CGFloat(8 + clickPulse * 24)
        let a = CGFloat((1.0 - clickPulse) * 0.65)
        ctx.saveGState()
        ctx.setStrokeColor(col(0xFFBE55, alpha: a).cgColor)
        ctx.setLineWidth(2.2)
        ctx.strokeEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.translateBy(x: pt.x, y: pt.y)
    let p = CGMutablePath()
    p.move(to: .zero)
    p.addLine(to: CGPoint(x: 0, y: 18))
    p.addLine(to: CGPoint(x: 4.8, y: 13.8))
    p.addLine(to: CGPoint(x: 8.6, y: 21))
    p.addLine(to: CGPoint(x: 11.4, y: 19.6))
    p.addLine(to: CGPoint(x: 7.5, y: 12.6))
    p.addLine(to: CGPoint(x: 13.2, y: 12.6))
    p.closeSubpath()
    ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 4, color: NSColor.black.withAlphaComponent(0.55).cgColor)
    ctx.addPath(p)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.fillPath()
    ctx.addPath(p)
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setLineWidth(1.5)
    ctx.strokePath()
    ctx.restoreGState()
}

func drawChapterPill(_ ctx: CGContext, step: String, title: String, subtitle: String, alpha: Double) {
    guard alpha > 0.01 else { return }
    let a = CGFloat(clamp01(alpha))
    let pillW: CGFloat = 524
    let pillH: CGFloat = 46
    let rect = CGRect(x: (CGFloat(W) - pillW) / 2, y: CGFloat(H) - pillH - 22, width: pillW, height: pillH)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 16, color: NSColor.black.withAlphaComponent(0.55 * a).cgColor)
    fillRounded(ctx, rect, radius: 23, fill: col(0x161412, alpha: 0.92 * a), stroke: col(0xE8961E, alpha: 0.8 * a), lineWidth: 1.3)
    ctx.restoreGState()

    let badgeW: CGFloat = 58
    fillRounded(ctx, CGRect(x: rect.minX + 10, y: rect.minY + 11, width: badgeW, height: 24), radius: 12, fill: col(0xE8961E, alpha: a))
    drawText(step, at: CGPoint(x: rect.minX + 10, y: rect.minY + 16), font: .systemFont(ofSize: 11, weight: .bold), color: col(0x16120C, alpha: a), maxWidth: badgeW, alignment: .center)
    drawText(title, at: CGPoint(x: rect.minX + 78, y: rect.minY + 8), font: .systemFont(ofSize: 12.5, weight: .bold), color: col(0xF6F2EC, alpha: a), maxWidth: pillW - 92)
    drawText(subtitle, at: CGPoint(x: rect.minX + 78, y: rect.minY + 25), font: .systemFont(ofSize: 10.5, weight: .medium), color: col(0xBFB7AD, alpha: a), maxWidth: pillW - 92)
}

// MARK: - Treemap Renderer

func drawTreemap(
    _ ctx: CGContext,
    rects: [LayoutRect],
    classesBlend: Double,
    mp4FilterBlend: Double,
    scanReveal: Double,
    flashPhase: Double,
    hoverNodeId: Int?,
    showDupHighlights: Bool,
    showCleanupHighlights: Bool,
    freeBonusGB: Double,
    apfsDone: Bool,
    simCleaned: Bool
) {
    let totalRects = max(1, rects.count)
    for (idx, item) in rects.enumerated() {
        let revealAt = Double(idx) / Double(totalRects)
        if scanReveal < 1.0 && revealAt > scanReveal { continue }
        let localAppear = scanReveal >= 1.0 ? 1.0 : clamp01((scanReveal - revealAt) * 10.0)
        let r = item.frame
        let n = item.node

        var fill: NSColor
        var stroke: NSColor
        switch n.kind {
        case .drive:
            fill = col(0xE8961E)
            stroke = col(0x8C5609)
        case .folder:
            fill = shade(col(0xDFB889), depth: item.depth)
            stroke = col(0x6E4E29)
        case .file:
            let classic = shade(col(0x7CB3E6), depth: item.depth)
            let cls = shade(classColor(ext: n.ext), depth: item.depth)
            fill = lerpColor(classic, cls, classesBlend)
            stroke = col(0x284B6B)
        case .freeSpace:
            fill = col(0x4E8B52)
            stroke = col(0x2B532E)
        case .unknownSpace:
            fill = col(0x7A7A7A)
            stroke = col(0x4D4D4D)
        }

        // Gray-out non-matching files during *.mp4;>1gb filter
        if mp4FilterBlend > 0.01 && item.depth > 0 {
            let isVideo = (n.kind == .file && (n.ext == "mp4" || n.ext == "mov"))
                || (n.kind == .folder && (n.id == 10 || n.id == 110 || n.id == 140))
            if !isVideo {
                fill = lerpColor(fill, grayed(fill), mp4FilterBlend)
            }
        }

        // Live scan flash pulse on freshly discovered blocks
        if scanReveal < 0.99 && localAppear < 0.95 {
            fill = lerpColor(col(0xFFF6D6), fill, localAppear)
        }
        if flashPhase > 0.01 && n.kind == .freeSpace {
            fill = lerpColor(fill, col(0x76F28A), sin(flashPhase * .pi) * 0.65)
        }

        fillRounded(ctx, r, radius: item.depth == 0 ? 3 : 2.5, fill: fill, stroke: stroke, lineWidth: item.depth == 0 ? 1.5 : 1.0)

        // Hover halo
        if hoverNodeId == n.id {
            fillRounded(ctx, r.insetBy(dx: 1, dy: 1), radius: 2.5, fill: col(0xFFFFFF, alpha: 0.14), stroke: col(0xFFFFFF, alpha: 0.95), lineWidth: 2.2)
        }

        // Duplicate highlights (KEEP emerald / SELECT crimson)
        if showDupHighlights && (n.isDupKeep || n.isDupRemove) {
            let hl = n.isDupKeep ? col(0x2EAD64) : col(0xE04844)
            fillRounded(ctx, r.insetBy(dx: 1.5, dy: 1.5), radius: 2, fill: hl.withAlphaComponent(0.24), stroke: hl, lineWidth: 2.4)
            if r.width > 68 && r.height > 26 {
                let bw: CGFloat = 46
                fillRounded(ctx, CGRect(x: r.maxX - bw - 4, y: r.minY + 4, width: bw, height: 14), radius: 3, fill: hl)
                drawText(n.isDupKeep ? "KEEP" : "SELECT", at: CGPoint(x: r.maxX - bw - 4, y: r.minY + 5), font: .systemFont(ofSize: 8, weight: .bold), color: .white, maxWidth: bw, alignment: .center)
            }
        }

        // Cleanup highlights (amber/emerald glow on matched space hogs)
        if showCleanupHighlights && n.isCleanupHighlight && (n.kind == .folder || n.kind == .unknownSpace) {
            let hl = n.kind == .unknownSpace ? col(0xFF9F0A) : col(0x32D74B)
            fillRounded(ctx, r.insetBy(dx: 1.5, dy: 1.5), radius: 2.5, fill: hl.withAlphaComponent(0.18), stroke: hl, lineWidth: 2.4)
        }

        let sz = n.effectiveSize(freeBonusGB: freeBonusGB, apfsDone: apfsDone, simCleaned: simCleaned)
        let szText = String(format: "%.1f GB", sz)

        if item.expanded {
            if r.width > 64 {
                let textCol = n.kind == .drive ? col(0x1C1306) : col(0x1E1710)
                drawText("\(n.name)  (\(szText))", at: CGPoint(x: r.minX + 6, y: r.minY + 3), font: .systemFont(ofSize: item.depth == 0 ? 11.5 : 10.5, weight: .bold), color: textCol, maxWidth: r.width - 12)
            }
        } else if r.width > 54 && r.height > 26 {
            let isDark = (n.kind == .freeSpace || n.kind == .unknownSpace)
            let tCol = isDark ? NSColor.white : col(0x11171E)
            let sCol = isDark ? col(0xEAF5EB) : col(0x1D2C3A)
            drawText(n.name, at: CGPoint(x: r.minX + 4, y: r.midY - 11), font: .systemFont(ofSize: 10, weight: .semibold), color: tCol, maxWidth: r.width - 8, alignment: .center)
            drawText(szText, at: CGPoint(x: r.minX + 4, y: r.midY + 2), font: .systemFont(ofSize: 9, weight: .medium), color: sCol, maxWidth: r.width - 8, alignment: .center)
        }
    }
}

// MARK: - Sidebars (Duplicates & Smart Cleanup)

func drawDuplicatesSidebar(
    _ ctx: CGContext,
    rect: CGRect,
    scanProgress: Double,
    selectedCard: Bool,
    smartSelected: Bool,
    apfsDone: Bool
) {
    fillRounded(ctx, rect, radius: 0, fill: col(0x252423))
    var y = rect.minY + 9

    drawText("Duplicates", at: CGPoint(x: rect.minX + 12, y: y), font: .systemFont(ofSize: 13.5, weight: .bold), color: col(0xF5F2EE))
    fillRounded(ctx, CGRect(x: rect.maxX - 96, y: y - 2, width: 64, height: 21), radius: 5, fill: scanProgress < 1 ? col(0x3B3835) : col(0x0A84FF))
    drawText(scanProgress < 1 ? "Stop" : "Rescan", at: CGPoint(x: rect.maxX - 96, y: y + 1), font: .systemFont(ofSize: 11, weight: .semibold), color: .white, maxWidth: 64, alignment: .center)
    drawText("✕", at: CGPoint(x: rect.maxX - 22, y: y + 1), font: .systemFont(ofSize: 11.5, weight: .semibold), color: col(0x9C968F))
    y += 28
    ctx.setFillColor(col(0x383532).cgColor)
    ctx.fill(CGRect(x: rect.minX, y: y, width: rect.width, height: 1))
    y += 1

    // Summary Strip
    let savingsText = apfsDone ? "Reclaimable: 0 B" : (scanProgress < 0.5 ? "Reclaimable: 12.6 GB" : "Reclaimable: 18.4 GB")
    fillRounded(ctx, CGRect(x: rect.minX, y: y, width: rect.width, height: 52), radius: 0, fill: col(0x2C2A28))
    drawText(savingsText, at: CGPoint(x: rect.minX + 12, y: y + 7), font: .systemFont(ofSize: 13, weight: .bold), color: apfsDone ? col(0x32D74B) : col(0xF5A623))
    drawText("☑ Highlight (:dup)", at: CGPoint(x: rect.maxX - 132, y: y + 8), font: .systemFont(ofSize: 10.5, weight: .medium), color: col(0xDCD7D1))
    drawText(apfsDone ? "0 groups • deduplicated via APFS clones" : "142 groups • 0 cloud hydrated • 312 APFS clones skipped", at: CGPoint(x: rect.minX + 12, y: y + 26), font: .systemFont(ofSize: 10), color: col(0xA8A198), maxWidth: rect.width - 24)
    y += 52

    // Live Streaming Progress Strip
    if scanProgress < 1.0 {
        fillRounded(ctx, CGRect(x: rect.minX, y: y, width: rect.width, height: 24), radius: 0, fill: col(0x0A84FF, alpha: 0.14))
        fillRounded(ctx, CGRect(x: rect.minX + 12, y: y + 9, width: 76, height: 6), radius: 3, fill: col(0x3A3734))
        fillRounded(ctx, CGRect(x: rect.minX + 12, y: y + 9, width: 76 * CGFloat(scanProgress), height: 6), radius: 3, fill: col(0x0A84FF))
        let pText = scanProgress < 0.65 ? "Verifying SHA-256 (\(Int(scanProgress * 420)) / 420)…" : "Detecting duplicate folders (parallel)…"
        drawText(pText, at: CGPoint(x: rect.minX + 96, y: y + 5), font: .systemFont(ofSize: 10.5), color: col(0xD8D3CC), maxWidth: rect.width - 170)
        y += 24
    }

    // Success Banner after APFS Clone
    if apfsDone {
        fillRounded(ctx, CGRect(x: rect.minX, y: y, width: rect.width, height: 32), radius: 0, fill: col(0x32D74B, alpha: 0.16))
        drawText("✓ Deduplicated 142 files via APFS clones (18.4 GB reclaimed, all files kept).", at: CGPoint(x: rect.minX + 12, y: y + 9), font: .systemFont(ofSize: 10.5, weight: .semibold), color: col(0x9BF2A6), maxWidth: rect.width - 24)
        y += 32
    }

    // Tabs + Smart Select
    y += 6
    let tabW = rect.width - 140
    fillRounded(ctx, CGRect(x: rect.minX + 10, y: y, width: tabW, height: 22), radius: 5, fill: col(0x1C1B1A), stroke: col(0x3B3835), lineWidth: 0.8)
    fillRounded(ctx, CGRect(x: rect.minX + 12, y: y + 2, width: tabW / 2 - 2, height: 18), radius: 4, fill: col(0x464340))
    drawText(apfsDone ? "Files (0)" : "Files (142)", at: CGPoint(x: rect.minX + 12, y: y + 4), font: .systemFont(ofSize: 10.5, weight: .semibold), color: .white, maxWidth: tabW / 2 - 2, alignment: .center)
    drawText("Folders (28)", at: CGPoint(x: rect.minX + 12 + tabW / 2, y: y + 4), font: .systemFont(ofSize: 10.5), color: col(0xA6A098), maxWidth: tabW / 2 - 2, alignment: .center)
    fillRounded(ctx, CGRect(x: rect.maxX - 122, y: y, width: 112, height: 22), radius: 5, fill: smartSelected ? col(0xE8961E, alpha: 0.25) : col(0x32302D), stroke: smartSelected ? col(0xE8961E) : col(0x4A4641), lineWidth: 0.8)
    drawText("✦ Smart Select ▾", at: CGPoint(x: rect.maxX - 122, y: y + 4), font: .systemFont(ofSize: 10.5, weight: .semibold), color: smartSelected ? col(0xFFBE55) : col(0xE4DFD8), maxWidth: 112, alignment: .center)
    y += 30

    if !apfsDone {
        // Card 1: CoreSimulator Runtime
        let c1H: CGFloat = 152
        let c1 = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: c1H)
        fillRounded(ctx, c1, radius: 6, fill: col(0x2D2B29), stroke: selectedCard ? col(0x0A84FF) : col(0x45413C), lineWidth: selectedCard ? 1.6 : 0.9)
        drawText("▾  iOS_18_Runtime_Restore.dmg", at: CGPoint(x: c1.minX + 9, y: c1.minY + 7), font: .systemFont(ofSize: 12, weight: .semibold), color: col(0xF5F2EE))
        drawText("9.80 GB", at: CGPoint(x: c1.maxX - 78, y: c1.minY + 8), font: .monospacedSystemFont(ofSize: 11, weight: .semibold), color: col(0xECE8E2), maxWidth: 68, alignment: .right)
        drawText("2 copies • save 9.80 GB", at: CGPoint(x: c1.minX + 22, y: c1.minY + 24), font: .systemFont(ofSize: 10), color: col(0x9C958D))
        _ = drawBadge(ctx, text: "● Safe to clean", at: CGPoint(x: c1.minX + 150, y: c1.minY + 22), tint: col(0x32D74B))

        // Command strip
        let cmdBox = CGRect(x: c1.minX + 8, y: c1.minY + 44, width: c1.width - 16, height: 22)
        fillRounded(ctx, cmdBox, radius: 4, fill: col(0x1B1A19), stroke: col(0x3D3A37), lineWidth: 0.8)
        drawText("xcrun simctl delete unavailable", at: CGPoint(x: cmdBox.minX + 8, y: cmdBox.minY + 4), font: .monospacedSystemFont(ofSize: 10, weight: .medium), color: col(0xA8E6B0))
        drawText("⧉  >_", at: CGPoint(x: cmdBox.maxX - 38, y: cmdBox.minY + 4), font: .monospacedSystemFont(ofSize: 10, weight: .semibold), color: col(0xD8D3CC))

        let r1 = c1.minY + 76
        drawText(smartSelected ? "☑" : "☐", at: CGPoint(x: c1.minX + 10, y: r1), font: .systemFont(ofSize: 12.5), color: smartSelected ? col(0xFF453A) : col(0x9C958D))
        drawText("~/Library/Developer/CoreSimulator/Runtime_A", at: CGPoint(x: c1.minX + 28, y: r1 + 1), font: .systemFont(ofSize: 10.5), color: col(0xEAE5DF), maxWidth: c1.width - 44, truncateMiddle: true)
        drawText("19.08.2026", at: CGPoint(x: c1.minX + 28, y: r1 + 15), font: .systemFont(ofSize: 9.5), color: col(0x8D877F))

        let r2 = r1 + 36
        drawText("☐", at: CGPoint(x: c1.minX + 10, y: r2), font: .systemFont(ofSize: 12.5), color: col(0x30D158))
        drawText("~/Library/Developer/CoreSimulator/Runtime_B", at: CGPoint(x: c1.minX + 28, y: r2 + 1), font: .systemFont(ofSize: 10.5), color: col(0xEAE5DF), maxWidth: c1.width - 44, truncateMiddle: true)
        drawText("24.08.2026 • Keep original", at: CGPoint(x: c1.minX + 28, y: r2 + 15), font: .systemFont(ofSize: 9.5), color: col(0x30D158))
        y += c1H + 8

        // Card 2: Alps_4K_Master.mp4
        let c2 = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 46)
        fillRounded(ctx, c2, radius: 6, fill: col(0x2D2B29), stroke: col(0x45413C), lineWidth: 0.9)
        drawText("▸  Alps_4K_Master.mp4", at: CGPoint(x: c2.minX + 9, y: c2.minY + 7), font: .systemFont(ofSize: 12, weight: .semibold), color: col(0xF5F2EE))
        drawText("28.4 GB", at: CGPoint(x: c2.maxX - 78, y: c2.minY + 8), font: .monospacedSystemFont(ofSize: 11, weight: .semibold), color: col(0xECE8E2), maxWidth: 68, alignment: .right)
        drawText("2 copies • save 28.4 GB", at: CGPoint(x: c2.minX + 22, y: c2.minY + 25), font: .systemFont(ofSize: 10), color: col(0x9C958D))
        _ = drawBadge(ctx, text: "● Review first", at: CGPoint(x: c2.minX + 150, y: c2.minY + 23), tint: col(0xFF9F0A))
        y += 54

        // Card 3: Codex Worktree
        let c3 = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 46)
        fillRounded(ctx, c3, radius: 6, fill: col(0x2D2B29), stroke: col(0x45413C), lineWidth: 0.9)
        drawText("▸  worktree_snap_01.tar", at: CGPoint(x: c3.minX + 9, y: c3.minY + 7), font: .systemFont(ofSize: 12, weight: .semibold), color: col(0xF5F2EE))
        drawText("6.40 GB", at: CGPoint(x: c3.maxX - 78, y: c3.minY + 8), font: .monospacedSystemFont(ofSize: 11, weight: .semibold), color: col(0xECE8E2), maxWidth: 68, alignment: .right)
        drawText("2 copies • save 6.40 GB", at: CGPoint(x: c3.minX + 22, y: c3.minY + 25), font: .systemFont(ofSize: 10), color: col(0x9C958D))
        _ = drawBadge(ctx, text: "● Safe to clean", at: CGPoint(x: c3.minX + 150, y: c3.minY + 23), tint: col(0x32D74B))

        // Bottom Action Footer when Smart Selected
        if smartSelected {
            let fy = rect.maxY - 64
            ctx.setFillColor(col(0x3A3632).cgColor)
            ctx.fill(CGRect(x: rect.minX, y: fy, width: rect.width, height: 1))
            fillRounded(ctx, CGRect(x: rect.minX, y: fy + 1, width: rect.width, height: 63), radius: 0, fill: col(0x2C2A28))
            drawText("Selected: 142 (18.4 GB)", at: CGPoint(x: rect.minX + 12, y: fy + 8), font: .systemFont(ofSize: 11.5, weight: .semibold), color: col(0xF2EEE8))
            fillRounded(ctx, CGRect(x: rect.minX + 12, y: fy + 29, width: 114, height: 25), radius: 5, fill: col(0xD93832))
            drawText("🗑 Move to Trash", at: CGPoint(x: rect.minX + 12, y: fy + 34.5), font: .systemFont(ofSize: 11, weight: .semibold), color: .white, maxWidth: 114, alignment: .center)
            fillRounded(ctx, CGRect(x: rect.minX + 134, y: fy + 29, width: 148, height: 25), radius: 5, fill: col(0x2E5E3E), stroke: col(0x45B36B), lineWidth: 1.3)
            drawText("⧉ APFS Clone (0-Loss)", at: CGPoint(x: rect.minX + 134, y: fy + 34.5), font: .systemFont(ofSize: 11, weight: .semibold), color: col(0xD4F8DE), maxWidth: 148, alignment: .center)
            fillRounded(ctx, CGRect(x: rect.minX + 290, y: fy + 29, width: 84, height: 25), radius: 5, fill: col(0x3B3835))
            drawText("🏷 Tag Red", at: CGPoint(x: rect.minX + 290, y: fy + 34.5), font: .systemFont(ofSize: 11), color: col(0xECE7E1), maxWidth: 84, alignment: .center)
        }
    } else {
        drawText("✓ All duplicate files deduplicated safely via APFS clones!", at: CGPoint(x: rect.minX + 20, y: y + 54), font: .systemFont(ofSize: 12, weight: .medium), color: col(0xA6E8AF), maxWidth: rect.width - 40, alignment: .center)
    }
}

func drawCleanupSidebar(_ ctx: CGContext, rect: CGRect, simCleaned: Bool) {
    fillRounded(ctx, rect, radius: 0, fill: col(0x252423))
    var y = rect.minY + 9

    drawText("✨ Smart Cleanup", at: CGPoint(x: rect.minX + 12, y: y), font: .systemFont(ofSize: 13.5, weight: .bold), color: col(0xF5F2EE))
    drawText("↔   ↻   ✕", at: CGPoint(x: rect.maxX - 78, y: y + 1), font: .systemFont(ofSize: 12, weight: .semibold), color: col(0xB5AFA8))
    y += 28
    ctx.setFillColor(col(0x383532).cgColor)
    ctx.fill(CGRect(x: rect.minX, y: y, width: rect.width, height: 1))
    y += 1

    // Summary Strip
    let totalTxt = simCleaned ? "Estimated savings: 29.8 GB" : "Estimated savings: 46.2 GB"
    let safeTxt = simCleaned ? "● Safe: 11.4 GB" : "● Safe: 27.8 GB"
    fillRounded(ctx, CGRect(x: rect.minX, y: y, width: rect.width, height: 54), radius: 0, fill: col(0x2C2A28))
    drawText(totalTxt, at: CGPoint(x: rect.minX + 12, y: y + 7), font: .systemFont(ofSize: 13, weight: .bold), color: col(0xF5A623))
    drawText(simCleaned ? "3 found • 36 inactive" : "4 found • 35 inactive (0 B)", at: CGPoint(x: rect.maxX - 154, y: y + 9), font: .systemFont(ofSize: 10), color: col(0x9E9890), maxWidth: 142, alignment: .right)
    drawText(safeTxt, at: CGPoint(x: rect.minX + 12, y: y + 28), font: .systemFont(ofSize: 11, weight: .semibold), color: col(0x32D74B))
    drawText("● Review: 18.4 GB", at: CGPoint(x: rect.minX + 132, y: y + 28), font: .systemFont(ofSize: 11, weight: .semibold), color: col(0xFF9F0A))
    y += 54

    // Filter pills
    y += 6
    var px = rect.minX + 10
    for (idx, lbl) in ["All", "Safe", "Review", "AI Tools", "Dev / Xcode"].enumerated() {
        let f = NSFont.systemFont(ofSize: 10, weight: idx == 0 ? .semibold : .regular)
        let w = ceil((lbl as NSString).size(withAttributes: [.font: f]).width) + 14
        fillRounded(ctx, CGRect(x: px, y: y, width: w, height: 19), radius: 9, fill: idx == 0 ? col(0x0A84FF, alpha: 0.25) : col(0x2F2D2B), stroke: idx == 0 ? col(0x0A84FF) : col(0x45413C), lineWidth: 0.8)
        drawText(lbl, at: CGPoint(x: px, y: y + 3), font: f, color: idx == 0 ? col(0x69B4FF) : col(0xB5AFA8), maxWidth: w, alignment: .center)
        px += w + 5
    }
    y += 28

    // Active Card 1: Xcode CoreSimulator (or cleaned banner!)
    if !simCleaned {
        let c1 = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 92)
        fillRounded(ctx, c1, radius: 6, fill: col(0x2D2B29), stroke: col(0x32D74B), lineWidth: 1.4)
        drawText("▾  Xcode CoreSimulator Runtimes", at: CGPoint(x: c1.minX + 9, y: c1.minY + 7), font: .systemFont(ofSize: 11.5, weight: .semibold), color: col(0xF5F2EE))
        drawText("16.4 GB", at: CGPoint(x: c1.maxX - 72, y: c1.minY + 7), font: .monospacedSystemFont(ofSize: 11.5, weight: .bold), color: col(0x32D74B), maxWidth: 62, alignment: .right)
        _ = drawBadge(ctx, text: "● Safe to clean", at: CGPoint(x: c1.minX + 22, y: c1.minY + 24), tint: col(0x32D74B))
        let cmd1 = CGRect(x: c1.minX + 9, y: c1.minY + 46, width: c1.width - 18, height: 24)
        fillRounded(ctx, cmd1, radius: 4, fill: col(0x1B1A19), stroke: col(0x44403C), lineWidth: 0.8)
        drawText("xcrun simctl delete unavailable", at: CGPoint(x: cmd1.minX + 8, y: cmd1.minY + 5), font: .monospacedSystemFont(ofSize: 10, weight: .medium), color: col(0xA8E6B0))
        drawText("⧉  >_", at: CGPoint(x: cmd1.maxX - 38, y: cmd1.minY + 5), font: .monospacedSystemFont(ofSize: 10.5, weight: .semibold), color: col(0xFFBE55))
        drawText("~/Library/Developer/CoreSimulator/Devices", at: CGPoint(x: c1.minX + 10, y: c1.minY + 74), font: .systemFont(ofSize: 9.5), color: col(0x9C958D))
        y += 100
    } else {
        fillRounded(ctx, CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 28), radius: 6, fill: col(0x32D74B, alpha: 0.16), stroke: col(0x32D74B, alpha: 0.5), lineWidth: 1)
        drawText("✓ Xcode CoreSimulator cleaned — 16.4 GB freed!", at: CGPoint(x: rect.minX + 18, y: y + 7), font: .systemFont(ofSize: 11, weight: .semibold), color: col(0x9BF2A6))
        y += 36
    }

    // Active Card 2: OpenAI Codex Temp
    let c2 = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 78)
    fillRounded(ctx, c2, radius: 6, fill: col(0x2D2B29), stroke: col(0x45413C), lineWidth: 0.9)
    drawText("▾  OpenAI Codex Temp Files", at: CGPoint(x: c2.minX + 9, y: c2.minY + 7), font: .systemFont(ofSize: 11.5, weight: .semibold), color: col(0xF5F2EE))
    drawText("11.4 GB", at: CGPoint(x: c2.maxX - 72, y: c2.minY + 7), font: .monospacedSystemFont(ofSize: 11.5, weight: .bold), color: col(0x32D74B), maxWidth: 62, alignment: .right)
    _ = drawBadge(ctx, text: "● Safe to clean", at: CGPoint(x: c2.minX + 22, y: c2.minY + 24), tint: col(0x32D74B))
    let cmd2 = CGRect(x: c2.minX + 9, y: c2.minY + 46, width: c2.width - 18, height: 22)
    fillRounded(ctx, cmd2, radius: 4, fill: col(0x1B1A19), stroke: col(0x3D3A37), lineWidth: 0.8)
    drawText("rm -rf ~/.codex/tmp/*", at: CGPoint(x: cmd2.minX + 8, y: cmd2.minY + 4), font: .monospacedSystemFont(ofSize: 10, weight: .medium), color: col(0xA8E6B0))
    drawText("⧉  >_", at: CGPoint(x: cmd2.maxX - 38, y: cmd2.minY + 4), font: .monospacedSystemFont(ofSize: 10, weight: .semibold), color: col(0xD8D3CC))
    y += 86

    // Active Card 3: Time Machine Snapshots (Unknown Space)
    let c3 = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 46)
    fillRounded(ctx, c3, radius: 6, fill: col(0x2D2B29), stroke: col(0x45413C), lineWidth: 0.9)
    drawText("▸  Time Machine Snapshots (Unknown Space)", at: CGPoint(x: c3.minX + 9, y: c3.minY + 7), font: .systemFont(ofSize: 11.5, weight: .semibold), color: col(0xF5F2EE), maxWidth: c3.width - 84)
    drawText("18.4 GB", at: CGPoint(x: c3.maxX - 72, y: c3.minY + 7), font: .monospacedSystemFont(ofSize: 11.5, weight: .bold), color: col(0xFF9F0A), maxWidth: 62, alignment: .right)
    _ = drawBadge(ctx, text: "● Review first", at: CGPoint(x: c3.minX + 22, y: c3.minY + 25), tint: col(0xFF9F0A))
    y += 58

    // Grayed-out 0 B Inactive Rules Section
    drawText("Nothing to clean in current view (35)", at: CGPoint(x: rect.minX + 12, y: y), font: .systemFont(ofSize: 10, weight: .semibold), color: col(0x888179))
    y += 18

    let grayRules = [
        ("Homebrew Download Cache", "2 CLI"),
        ("Gradle Build Cache", "1 CLI"),
        ("npm Package Cache", "1 CLI"),
        ("Playwright Browser Binaries", "2 CLI")
    ]
    for (title, cli) in grayRules {
        if y + 36 > rect.maxY - 8 { break }
        let gr = CGRect(x: rect.minX + 10, y: y, width: rect.width - 20, height: 34)
        fillRounded(ctx, gr, radius: 6, fill: col(0x2D2B29, alpha: 0.45), stroke: col(0x45413C, alpha: 0.35), lineWidth: 0.8)
        drawText("▸  \(title)", at: CGPoint(x: gr.minX + 9, y: gr.minY + 9), font: .systemFont(ofSize: 11, weight: .medium), color: col(0x8E8880), maxWidth: gr.width - 108)
        drawText(cli, at: CGPoint(x: gr.maxX - 88, y: gr.minY + 10), font: .systemFont(ofSize: 9.5), color: col(0x706B65))
        drawText("0 B", at: CGPoint(x: gr.maxX - 46, y: gr.minY + 9), font: .monospacedSystemFont(ofSize: 10.5, weight: .regular), color: col(0x78736C), maxWidth: 36, alignment: .right)
        y += 40
    }
}

// MARK: - Main Frame Renderer

let tree = makeDemoTree()

let colorSpace = CGColorSpaceCreateDeviceRGB()
let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
var pixelBuf = [UInt8](repeating: 0, count: W * H * 4)

func renderFrame(_ frameIdx: Int) {
    let t = Double(frameIdx) / fps

    pixelBuf.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(
            data: raw.baseAddress,
            width: W,
            height: H,
            bitsPerComponent: 8,
            bytesPerRow: W * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return }

        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.translateBy(x: 0, y: CGFloat(H))
        ctx.scaleBy(x: 1, y: -1)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        // Desktop backdrop
        fillRounded(ctx, CGRect(x: 0, y: 0, width: W, height: H), radius: 0, fill: col(0x141210))

        // Main App Window
        let winRect = CGRect(x: 18, y: 14, width: CGFloat(W - 36), height: CGFloat(H - 28))
        fillRounded(ctx, winRect, radius: 12, fill: col(0x232120), stroke: col(0x46413C), lineWidth: 1)

        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: winRect, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.clip()

        // Title Bar
        let titleH: CGFloat = 32
        let toolH: CGFloat = 36
        let statusH: CGFloat = 24
        fillRounded(ctx, CGRect(x: winRect.minX, y: winRect.minY, width: winRect.width, height: titleH), radius: 0, fill: col(0x2E2B29))
        for (i, hx) in [0xFF5F56 as UInt32, 0xFFBD2E, 0x27C93F].enumerated() {
            ctx.setFillColor(col(hx).cgColor)
            ctx.fillEllipse(in: CGRect(x: winRect.minX + 14 + CGFloat(i) * 18, y: winRect.minY + 10, width: 11, height: 11))
        }

        // Dynamic State across the 6 Acts
        let startDialogAlpha = 1.0 - easeOutCubic(progress(t, 1.4, 1.85))
        let scanProgress = t < 1.6 ? 0.0 : easeOutCubic(progress(t, 1.6, 3.3))

        // Act 2: DynaZoom In -> Deeper -> Out
        let zoom1 = easeInOutCubic(progress(t, 4.1, 5.0))
        let zoom2 = easeInOutCubic(progress(t, 5.6, 6.4))
        let zoomOut = easeInOutCubic(progress(t, 7.0, 7.8))

        // Act 3: File Classes & Gray-Out Filter
        let classesBlend = easeInOutCubic(progress(t, 8.2, 8.9)) * (1.0 - easeInOutCubic(progress(t, 11.4, 11.9)))
        let mp4FilterBlend = easeInOutCubic(progress(t, 9.7, 10.3)) * (1.0 - easeInOutCubic(progress(t, 11.3, 11.8)))

        // Act 4: Duplicates Sidebar + APFS Clone
        let dupOpen = easeInOutCubic(progress(t, 12.1, 12.6)) * (1.0 - easeInOutCubic(progress(t, 17.8, 18.2)))
        let dupScanProg = progress(t, 12.4, 14.3)
        let dupCardSelected = t >= 14.5 && t < 18.0
        let dupSmartSelected = t >= 15.6 && t < 18.0
        let apfsDone = t >= 16.7

        // Act 5: Smart Cleanup Sidebar + Terminal Command
        let cleanOpen = easeInOutCubic(progress(t, 18.1, 18.6))
        let termAlpha = easeOutCubic(progress(t, 20.4, 20.7)) * (1.0 - easeOutCubic(progress(t, 21.8, 22.1)))
        let simCleaned = t >= 21.5

        let freeBonusGB: Double = (apfsDone ? 18.4 : 0.0) + (simCleaned ? 16.4 : 0.0)
        let freeFlash = (t >= 16.7 && t < 17.5) ? progress(t, 16.7, 17.5) : ((t >= 21.5 && t < 22.3) ? progress(t, 21.5, 22.3) : 0.0)

        let sidebarFrac = max(dupOpen, cleanOpen)
        let sidebarW: CGFloat = CGFloat(410.0 * sidebarFrac)

        // Window title
        let focusTitle: String
        if zoom2 > 0.5 && zoomOut < 0.5 {
            focusTitle = "ByteHound — /Users/alex/Library/Developer (44.8 GB)"
        } else if zoom1 > 0.5 && zoomOut < 0.5 {
            focusTitle = "ByteHound — /Users/alex (214.0 GB)"
        } else {
            focusTitle = "ByteHound 1.1.0 — Macintosh HD (500 GB)"
        }
        drawText(focusTitle, at: CGPoint(x: winRect.minX + 80, y: winRect.minY + 8), font: .systemFont(ofSize: 12.5, weight: .semibold), color: col(0xF3EFEA), maxWidth: winRect.width - 160, alignment: .center)

        // Toolbar
        let tbY = winRect.minY + titleH
        fillRounded(ctx, CGRect(x: winRect.minX, y: tbY, width: winRect.width, height: toolH), radius: 0, fill: col(0x272422))
        ctx.setFillColor(col(0x3C3733).cgColor)
        ctx.fill(CGRect(x: winRect.minX, y: tbY + toolH - 1, width: winRect.width, height: 1))

        let tbItems: [(String, Bool, Bool)] = [
            ("◀", false, false), ("▶", false, false), ("⌂", zoomOut > 0.1 && zoomOut < 0.9, false),
            ("Classes", classesBlend > 0.3, false),
            ("Free", true, false), ("Unknown", true, false),
            ("Gray-Out", mp4FilterBlend > 0.3, false),
            ("Duplicates", dupOpen > 0.3, true),
            ("✨ Cleanup", cleanOpen > 0.3, true)
        ]
        var bx = winRect.minX + 12
        var btnPositions: [String: CGPoint] = [:]
        for (lbl, active, accent) in tbItems {
            let f = NSFont.systemFont(ofSize: 11, weight: active ? .semibold : .medium)
            let bw = max(26, ceil((lbl as NSString).size(withAttributes: [.font: f]).width) + 14)
            let bRect = CGRect(x: bx, y: tbY + 6, width: bw, height: 23)
            let bg = active ? (accent ? col(0xE8961E, alpha: 0.28) : col(0x3F3B37)) : col(0x2F2C2A)
            let st = active ? (accent ? col(0xE8961E) : col(0x635C55)) : col(0x46413C)
            fillRounded(ctx, bRect, radius: 5, fill: bg, stroke: st, lineWidth: 1)
            drawText(lbl, at: CGPoint(x: bx, y: tbY + 10.5), font: f, color: (active && accent) ? col(0xFFBE55) : col(0xECE7E1), maxWidth: bw, alignment: .center)
            btnPositions[lbl] = CGPoint(x: bRect.midX, y: bRect.midY)
            bx += bw + 5
        }

        // Filter Box
        let filterX = bx + 6
        let filterW = winRect.maxX - filterX - 130
        fillRounded(ctx, CGRect(x: filterX, y: tbY + 6, width: filterW, height: 23), radius: 5, fill: col(0x1B1917), stroke: col(0x4A443E), lineWidth: 1)
        let filterTxt: String
        if mp4FilterBlend > 0.05 {
            let full = "*.mp4;>1gb"
            let chars = max(1, Int(Double(full.count) * clamp01(progress(t, 9.2, 9.8))))
            filterTxt = String(full.prefix(chars))
        } else if dupOpen > 0.5 && !apfsDone {
            filterTxt = ":dup"
        } else {
            filterTxt = ""
        }
        if !filterTxt.isEmpty {
            drawText(filterTxt, at: CGPoint(x: filterX + 8, y: tbY + 10.5), font: .monospacedSystemFont(ofSize: 11.5, weight: .semibold), color: col(0x7CB3E6))
        } else {
            drawText("Filter: *.mp4; >100mb; :dup; :attr:offline", at: CGPoint(x: filterX + 8, y: tbY + 11), font: .systemFont(ofSize: 10.5), color: col(0x736C65))
        }

        // Scan Progress Bar in Toolbar
        let pbRect = CGRect(x: winRect.maxX - 116, y: tbY + 11, width: 104, height: 8)
        fillRounded(ctx, pbRect, radius: 4, fill: col(0x383430))
        fillRounded(ctx, CGRect(x: pbRect.minX, y: pbRect.minY, width: pbRect.width * CGFloat(scanProgress), height: pbRect.height), radius: 4, fill: scanProgress >= 0.99 ? col(0x4E8B52) : col(0xE8961E))

        // Canvas + Right Sidebar Split
        let contentTop = tbY + toolH
        let contentH = winRect.height - titleH - toolH - statusH
        let canvasW = winRect.width - sidebarW
        let canvasRect = CGRect(x: winRect.minX, y: contentTop, width: canvasW, height: contentH)
        fillRounded(ctx, canvasRect, radius: 0, fill: col(0x1C1916))

        // Left Viewable Percent Bar
        let vbar = CGRect(x: canvasRect.minX + 6, y: canvasRect.minY + 6, width: 7, height: canvasRect.height - 12)
        fillRounded(ctx, vbar, radius: 3, fill: col(0x312C26))
        let viewPct: Double = (zoom2 > 0.5 && zoomOut < 0.5) ? 0.14 : ((zoom1 > 0.5 && zoomOut < 0.5) ? 0.54 : 1.0)
        fillRounded(ctx, CGRect(x: vbar.minX, y: vbar.maxY - vbar.height * CGFloat(viewPct), width: vbar.width, height: vbar.height * CGFloat(viewPct)), radius: 3, fill: col(0xE8961E))

        // Compute Treemap Layout with Smooth DynaZoom Interpolation
        let tmBounds = CGRect(x: canvasRect.minX + 18, y: canvasRect.minY + 6, width: max(120, canvasRect.width - 24), height: canvasRect.height - 12)

        let activeFocus: DemoNode
        let zoomMorph: Double
        var zoomFromRect: CGRect? = nil
        if zoomOut > 0.01 && zoomOut < 0.99 {
            activeFocus = tree.root
            zoomMorph = 1.0 - zoomOut
        } else if zoom2 > 0.01 && zoomOut < 0.01 {
            activeFocus = tree.developer
            zoomMorph = zoom2
        } else if zoom1 > 0.01 && zoomOut < 0.01 {
            activeFocus = tree.users
            zoomMorph = zoom1
        } else {
            activeFocus = tree.root
            zoomMorph = 1.0
        }

        let baseLayout = computeLayout(focus: activeFocus, bounds: tmBounds, maxDepth: 3, freeBonusGB: freeBonusGB, apfsDone: apfsDone, simCleaned: simCleaned)
        var drawRects = baseLayout

        // Smooth DynaZoom scale transition
        if zoom1 > 0.01 && zoom1 < 0.99 {
            let rootLayout = computeLayout(focus: tree.root, bounds: tmBounds, maxDepth: 3)
            zoomFromRect = rootLayout.first(where: { $0.node.id == tree.users.id })?.frame
            if let src = zoomFromRect {
                let targetBox = lerpRect(src, tmBounds, zoom1)
                let sx = targetBox.width / tmBounds.width
                let sy = targetBox.height / tmBounds.height
                drawRects = baseLayout.map { item in
                    LayoutRect(
                        node: item.node,
                        frame: CGRect(
                            x: targetBox.minX + (item.frame.minX - tmBounds.minX) * sx,
                            y: targetBox.minY + (item.frame.minY - tmBounds.minY) * sy,
                            width: item.frame.width * sx,
                            height: item.frame.height * sy
                        ),
                        depth: item.depth,
                        expanded: item.expanded
                    )
                }
            }
        } else if zoom2 > 0.01 && zoom2 < 0.99 {
            let usersLayout = computeLayout(focus: tree.users, bounds: tmBounds, maxDepth: 3)
            if let src = usersLayout.first(where: { $0.node.id == tree.developer.id })?.frame {
                let targetBox = lerpRect(src, tmBounds, zoom2)
                let sx = targetBox.width / tmBounds.width
                let sy = targetBox.height / tmBounds.height
                drawRects = baseLayout.map { item in
                    LayoutRect(
                        node: item.node,
                        frame: CGRect(
                            x: targetBox.minX + (item.frame.minX - tmBounds.minX) * sx,
                            y: targetBox.minY + (item.frame.minY - tmBounds.minY) * sy,
                            width: item.frame.width * sx,
                            height: item.frame.height * sy
                        ),
                        depth: item.depth,
                        expanded: item.expanded
                    )
                }
            }
        }
        _ = zoomMorph

        let hoverId: Int? = (t >= 3.6 && t < 4.2) ? tree.users.id : ((t >= 5.2 && t < 5.7) ? tree.developer.id : nil)

        drawTreemap(
            ctx,
            rects: drawRects,
            classesBlend: classesBlend,
            mp4FilterBlend: mp4FilterBlend,
            scanReveal: scanProgress,
            flashPhase: freeFlash,
            hoverNodeId: hoverId,
            showDupHighlights: dupCardSelected && !apfsDone,
            showCleanupHighlights: cleanOpen > 0.5 && !simCleaned,
            freeBonusGB: freeBonusGB,
            apfsDone: apfsDone,
            simCleaned: simCleaned
        )

        // Draw Right Sidebar (Duplicates or Smart Cleanup)
        if sidebarW > 2 {
            let sRect = CGRect(x: canvasRect.maxX, y: contentTop, width: sidebarW, height: contentH)
            ctx.setFillColor(col(0x3D3935).cgColor)
            ctx.fill(CGRect(x: sRect.minX - 1, y: contentTop, width: 1.5, height: contentH))
            if cleanOpen >= dupOpen {
                drawCleanupSidebar(ctx, rect: sRect, simCleaned: simCleaned)
            } else {
                drawDuplicatesSidebar(ctx, rect: sRect, scanProgress: dupScanProg, selectedCard: dupCardSelected, smartSelected: dupSmartSelected, apfsDone: apfsDone)
            }
        }

        // Bottom Status Bar
        let stY = winRect.maxY - statusH
        fillRounded(ctx, CGRect(x: winRect.minX, y: stY, width: winRect.width, height: statusH), radius: 0, fill: col(0x2B2826))
        ctx.setFillColor(col(0x3C3733).cgColor)
        ctx.fill(CGRect(x: winRect.minX, y: stY, width: winRect.width, height: 1))
        let fileCount = Int(418_240 * scanProgress)
        let leftStatus = scanProgress < 0.99
            ? "Scanning Macintosh HD via getattrlistbulk… \(fileCount) files (0 bytes written to SSD)"
            : String(format: "418 240 files • %.1f GB Free • 0.0%% idle CPU • 0 cloud files hydrated", 132.0 + freeBonusGB)
        drawText(leftStatus, at: CGPoint(x: winRect.minX + 12, y: stY + 5), font: .systemFont(ofSize: 10.5), color: col(0xADA69D))
        drawText("● Live FSEvents", at: CGPoint(x: winRect.maxX - 120, y: stY + 5), font: .systemFont(ofSize: 10.5, weight: .medium), color: col(0x98D89E), maxWidth: 108, alignment: .right)

        // Act 1 Overlay: Clean macOS Start Dialog
        if startDialogAlpha > 0.01 {
            let a = CGFloat(startDialogAlpha)
            fillRounded(ctx, winRect, radius: 0, fill: col(0x12100E, alpha: 0.58 * a))
            let dlg = CGRect(x: winRect.midX - 230, y: winRect.midY - 120, width: 460, height: 240)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 28, color: NSColor.black.withAlphaComponent(0.65 * a).cgColor)
            fillRounded(ctx, dlg, radius: 12, fill: col(0x2B2927, alpha: a), stroke: col(0x524C45, alpha: a), lineWidth: 1.2)
            ctx.restoreGState()

            // Mini App Icon
            fillRounded(ctx, CGRect(x: dlg.minX + 20, y: dlg.minY + 18, width: 40, height: 40), radius: 9, fill: col(0xE8961E, alpha: a))
            fillRounded(ctx, CGRect(x: dlg.minX + 25, y: dlg.minY + 23, width: 18, height: 18), radius: 2, fill: col(0xDFB889, alpha: a))
            fillRounded(ctx, CGRect(x: dlg.minX + 45, y: dlg.minY + 23, width: 10, height: 30), radius: 2, fill: col(0x7CB3E6, alpha: a))
            fillRounded(ctx, CGRect(x: dlg.minX + 25, y: dlg.minY + 43, width: 18, height: 10), radius: 2, fill: col(0x4E8B52, alpha: a))

            drawText("ByteHound 1.1.0", at: CGPoint(x: dlg.minX + 72, y: dlg.minY + 20), font: .systemFont(ofSize: 16, weight: .bold), color: col(0xF6F2EC, alpha: a))
            drawText("Select a volume or folder to scan (read-only, cloud-safe)", at: CGPoint(x: dlg.minX + 72, y: dlg.minY + 41), font: .systemFont(ofSize: 11.5), color: col(0xAEA79E, alpha: a))

            // Drive Tile
            let drv = CGRect(x: dlg.minX + 20, y: dlg.minY + 78, width: dlg.width - 40, height: 54)
            fillRounded(ctx, drv, radius: 8, fill: col(0x0A84FF, alpha: 0.22 * a), stroke: col(0x0A84FF, alpha: a), lineWidth: 1.5)
            drawText("💾  Macintosh HD (APFS)", at: CGPoint(x: drv.minX + 14, y: drv.minY + 10), font: .systemFont(ofSize: 13, weight: .semibold), color: col(0xFFFFFF, alpha: a))
            drawText("500 GB total • 132.0 GB free • Show Free & Unknown Space enabled", at: CGPoint(x: drv.minX + 14, y: drv.minY + 30), font: .systemFont(ofSize: 10.5), color: col(0xC8D8EC, alpha: a))

            // Start Scan Button
            let scanBtn = CGRect(x: dlg.maxX - 134, y: dlg.maxY - 46, width: 114, height: 30)
            fillRounded(ctx, scanBtn, radius: 6, fill: col(0x0A84FF, alpha: a))
            drawText("Start Scan", at: CGPoint(x: scanBtn.minX, y: scanBtn.minY + 7), font: .systemFont(ofSize: 12.5, weight: .semibold), color: NSColor.white.withAlphaComponent(a), maxWidth: scanBtn.width, alignment: .center)
        }

        // Act 5 Overlay: Safe Interactive Terminal Confirmation Window
        if termAlpha > 0.01 {
            let a = CGFloat(termAlpha)
            let tr = CGRect(x: winRect.minX + 90, y: winRect.midY - 95, width: 560, height: 190)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 28, color: NSColor.black.withAlphaComponent(0.75 * a).cgColor)
            fillRounded(ctx, tr, radius: 10, fill: col(0x161719, alpha: 0.96 * a), stroke: col(0x4E5258, alpha: a), lineWidth: 1.2)
            ctx.restoreGState()
            fillRounded(ctx, CGRect(x: tr.minX, y: tr.minY, width: tr.width, height: 26), radius: 10, fill: col(0x2A2C30, alpha: a))
            drawText("Terminal — ByteHound Official Cleanup Command", at: CGPoint(x: tr.minX + 12, y: tr.minY + 6), font: .systemFont(ofSize: 11, weight: .semibold), color: col(0xDCE0E5, alpha: a), maxWidth: tr.width - 24, alignment: .center)
            drawText("ByteHound Official Cleanup:", at: CGPoint(x: tr.minX + 16, y: tr.minY + 40), font: .monospacedSystemFont(ofSize: 11.5, weight: .bold), color: col(0xFFBE55, alpha: a))
            drawText("$ xcrun simctl delete unavailable", at: CGPoint(x: tr.minX + 16, y: tr.minY + 62), font: .monospacedSystemFont(ofSize: 12, weight: .semibold), color: col(0xA8E6B0, alpha: a))
            drawText("Press Enter to run, or Ctrl+C to cancel… [Enter]", at: CGPoint(x: tr.minX + 16, y: tr.minY + 90), font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: col(0xB8C0C8, alpha: a))
            if t >= 21.15 {
                drawText("Deleting unavailable simulator devices…", at: CGPoint(x: tr.minX + 16, y: tr.minY + 116), font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: col(0x8894A0, alpha: a))
                drawText("✓ Reclaimed 16.4 GB cleanly.", at: CGPoint(x: tr.minX + 16, y: tr.minY + 140), font: .monospacedSystemFont(ofSize: 12, weight: .bold), color: col(0x32D74B, alpha: a))
            }
        }

        // Animated Cursor Waypoints & Click Ripples
        let startBtnPt = CGPoint(x: winRect.midX + 150, y: winRect.midY + 89)
        let usersTilePt = CGPoint(x: tmBounds.minX + 220, y: tmBounds.minY + 190)
        let devTilePt = CGPoint(x: tmBounds.minX + 460, y: tmBounds.minY + 260)
        let homeBtnPt = btnPositions["⌂"] ?? CGPoint(x: 96, y: 64)
        let classesBtnPt = btnPositions["Classes"] ?? CGPoint(x: 165, y: 64)
        let dupBtnPt = btnPositions["Duplicates"] ?? CGPoint(x: 420, y: 64)
        let cleanBtnPt = btnPositions["✨ Cleanup"] ?? CGPoint(x: 500, y: 64)
        let dupHeaderPt = CGPoint(x: winRect.maxX - 240, y: contentTop + 180)
        let smartSelPt = CGPoint(x: winRect.maxX - 66, y: contentTop + 100)
        let apfsBtnPt = CGPoint(x: winRect.maxX - 202, y: winRect.maxY - statusH - 22)
        let runTermPt = CGPoint(x: winRect.maxX - 38, y: contentTop + 186)

        var cursorPt = startBtnPt
        var clickPulse: Double = 0

        if t < 1.5 {
            let p = easeInOutCubic(progress(t, 0.2, 1.15))
            cursorPt = CGPoint(x: lerp(winRect.midX - 40, startBtnPt.x, p), y: lerp(winRect.midY - 10, startBtnPt.y, p))
            if t >= 1.25 && t < 1.5 { clickPulse = progress(t, 1.25, 1.5) }
        } else if t < 4.2 {
            let p = easeInOutCubic(progress(t, 3.2, 3.9))
            cursorPt = CGPoint(x: lerp(startBtnPt.x, usersTilePt.x, p), y: lerp(startBtnPt.y, usersTilePt.y, p))
            if t >= 3.95 && t < 4.2 { clickPulse = progress(t, 3.95, 4.2) }
        } else if t < 5.7 {
            let p = easeInOutCubic(progress(t, 4.9, 5.45))
            cursorPt = CGPoint(x: lerp(usersTilePt.x, devTilePt.x, p), y: lerp(usersTilePt.y, devTilePt.y, p))
            if t >= 5.5 && t < 5.7 { clickPulse = progress(t, 5.5, 5.7) }
        } else if t < 7.1 {
            let p = easeInOutCubic(progress(t, 6.45, 6.9))
            cursorPt = CGPoint(x: lerp(devTilePt.x, homeBtnPt.x, p), y: lerp(devTilePt.y, homeBtnPt.y, p))
            if t >= 6.92 && t < 7.1 { clickPulse = progress(t, 6.92, 7.1) }
        } else if t < 8.4 {
            let p = easeInOutCubic(progress(t, 7.7, 8.15))
            cursorPt = CGPoint(x: lerp(homeBtnPt.x, classesBtnPt.x, p), y: lerp(homeBtnPt.y, classesBtnPt.y, p))
            if t >= 8.15 && t < 8.4 { clickPulse = progress(t, 8.15, 8.4) }
        } else if t < 12.2 {
            let p = easeInOutCubic(progress(t, 11.4, 12.0))
            cursorPt = CGPoint(x: lerp(classesBtnPt.x, dupBtnPt.x, p), y: lerp(classesBtnPt.y, dupBtnPt.y, p))
            if t >= 12.02 && t < 12.2 { clickPulse = progress(t, 12.02, 12.2) }
        } else if t < 14.7 {
            let p = easeInOutCubic(progress(t, 13.7, 14.4))
            cursorPt = CGPoint(x: lerp(dupBtnPt.x, dupHeaderPt.x, p), y: lerp(dupBtnPt.y, dupHeaderPt.y, p))
            if t >= 14.45 && t < 14.7 { clickPulse = progress(t, 14.45, 14.7) }
        } else if t < 15.8 {
            let p = easeInOutCubic(progress(t, 15.0, 15.5))
            cursorPt = CGPoint(x: lerp(dupHeaderPt.x, smartSelPt.x, p), y: lerp(dupHeaderPt.y, smartSelPt.y, p))
            if t >= 15.55 && t < 15.8 { clickPulse = progress(t, 15.55, 15.8) }
        } else if t < 16.9 {
            let p = easeInOutCubic(progress(t, 16.0, 16.6))
            cursorPt = CGPoint(x: lerp(smartSelPt.x, apfsBtnPt.x, p), y: lerp(smartSelPt.y, apfsBtnPt.y, p))
            if t >= 16.65 && t < 16.9 { clickPulse = progress(t, 16.65, 16.9) }
        } else if t < 18.3 {
            let p = easeInOutCubic(progress(t, 17.5, 18.05))
            cursorPt = CGPoint(x: lerp(apfsBtnPt.x, cleanBtnPt.x, p), y: lerp(apfsBtnPt.y, cleanBtnPt.y, p))
            if t >= 18.08 && t < 18.3 { clickPulse = progress(t, 18.08, 18.3) }
        } else {
            let p = easeInOutCubic(progress(t, 19.6, 20.25))
            cursorPt = CGPoint(x: lerp(cleanBtnPt.x, runTermPt.x, p), y: lerp(cleanBtnPt.y, runTermPt.y, p))
            if t >= 20.28 && t < 20.55 { clickPulse = progress(t, 20.28, 20.55) }
        }

        if t < 22.8 {
            drawCursor(ctx, at: cursorPt, clickPulse: clickPulse)
        }

        ctx.restoreGState()

        // Chapter Callout Pills
        if t < 3.45 {
            let a = easeOutCubic(progress(t, 0.15, 0.5)) * (1.0 - easeOutCubic(progress(t, 3.1, 3.45)))
            drawChapterPill(ctx, step: "1 / 5", title: "Instant Cloud-Safe Scan (getattrlistbulk)", subtitle: "Read-only APFS scan • 0 bytes written • 0 iCloud files hydrated", alpha: a)
        } else if t < 7.95 {
            let a = easeOutCubic(progress(t, 3.6, 3.95)) * (1.0 - easeOutCubic(progress(t, 7.6, 7.95)))
            drawChapterPill(ctx, step: "2 / 5", title: "Interactive Nested Treemap & DynaZoom", subtitle: "Double-click any folder to drill down • Free & Unknown Space built in", alpha: a)
        } else if t < 11.95 {
            let a = easeOutCubic(progress(t, 8.1, 8.45)) * (1.0 - easeOutCubic(progress(t, 11.6, 11.95)))
            drawChapterPill(ctx, step: "3 / 5", title: "File Classes (⌘T) & Single-Line Filtering", subtitle: "Color by file type • Slice gigabytes with *.mp4;>1gb + Gray-Out", alpha: a)
        } else if t < 17.95 {
            let a = easeOutCubic(progress(t, 12.1, 12.45)) * (1.0 - easeOutCubic(progress(t, 17.6, 17.95)))
            drawChapterPill(ctx, step: "4 / 5", title: "Duplicate Finder (⌘D) + Zero-Loss APFS Clones", subtitle: "Highlight copies on map • Free 18.4 GB without deleting a single file", alpha: a)
        } else if t < 22.75 {
            let a = easeOutCubic(progress(t, 18.1, 18.45)) * (1.0 - easeOutCubic(progress(t, 22.4, 22.75)))
            drawChapterPill(ctx, step: "5 / 5", title: "Smart Cleanup Advisor (⇧⌘D) & Official CLI", subtitle: "39 macOS, Xcode & AI tool rules • Grayed 0 B items • Safe Enter-confirmed CLI", alpha: a)
        } else {
            let a = easeOutCubic(progress(t, 22.8, 23.15)) * (1.0 - easeOutCubic(progress(t, 23.7, 24.0)))
            drawChapterPill(ctx, step: "v1.1.0", title: "ByteHound — Free & Open-Source (MIT)", subtitle: "Universal 2 (Apple Silicon & Intel) • 3.0 MB • barcuchj.github.io/ByteHound", alpha: a)
        }

        NSGraphicsContext.restoreGraphicsState()
    }
}

if isPreviewMode {
    try FileManager.default.createDirectory(atPath: previewDir, withIntermediateDirectories: true)
    let sampleSeconds: [Double] = [0.8, 2.6, 5.1, 10.4, 16.2, 19.6, 21.3, 23.3]
    for sec in sampleSeconds {
        let fIdx = min(totalFrames - 1, Int(sec * fps))
        renderFrame(fIdx)
        let provider = CGDataProvider(data: Data(pixelBuf) as CFData)!
        let cgImg = CGImage(
            width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
        let rep = NSBitmapImageRep(cgImage: cgImg)
        let png = rep.representation(using: .png, properties: [:])!
        let path = "\(previewDir)/frame_\(String(format: "%04.1f", sec))s.png"
        try png.write(to: URL(fileURLWithPath: path))
    }
    fputs("Wrote \(sampleSeconds.count) keyframe previews to \(previewDir)\n", stderr)
} else {
    let stdout = FileHandle.standardOutput
    for f in 0..<totalFrames {
        autoreleasepool {
            renderFrame(f)
            pixelBuf.withUnsafeBytes { raw in
                stdout.write(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: raw.baseAddress!), count: raw.count, deallocator: .none))
            }
        }
        if f % 90 == 0 {
            fputs("Rendered frame \(f)/\(totalFrames)\n", stderr)
        }
    }
    fputs("Done rendering \(totalFrames) frames.\n", stderr)
}
