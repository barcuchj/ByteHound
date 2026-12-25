#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders a silky-smooth promotional GIF frame sequence + two Retina static screenshots
// of ByteHound showcasing:
//   1. Classic SpaceSniffer nested treemap palette
//   2. File Classes color mode (Cmd+T)
//   3. Smooth cubic-eased DynaZoom In (Macintosh HD -> Users -> Media & Projects)
//   4. Hover Halo + Built-in macOS Path Safety Advisor tooltip (Chrome code_sign_clone)
//   5. Single-line filter (`*.mp4;>100mb`) + Gray-Out mode (Cmd+G)
//   6. Smooth DynaZoom Out back to Macintosh HD for seamless looping

let args = CommandLine.arguments
let outDir = args.count > 1 ? args[1] : "build/promo_frames"
let shotDir = args.count > 2 ? args[2] : "docs/screenshots"

try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(atPath: shotDir, withIntermediateDirectories: true)

// MARK: - Minimal Authentic Tree & Squarified Layout (mirrors ByteHoundCore)

enum NodeKind { case drive, folder, file, freeSpace, unknownSpace }

final class DemoNode {
    let id: Int
    let name: String
    let ext: String
    let kind: NodeKind
    let sizeGB: Double
    let advisorNote: String?
    let tagHex: String?
    var children: [DemoNode]

    init(
        _ id: Int,
        _ name: String,
        kind: NodeKind,
        sizeGB: Double = 0,
        advisorNote: String? = nil,
        tagHex: String? = nil,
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
        self.advisorNote = advisorNote
        self.tagHex = tagHex
        self.children = children
    }
}

func makeDemoDisk() -> (root: DemoNode, users: DemoNode, media: DemoNode, chromeClone: DemoNode) {
    let chromeClone = DemoNode(
        201, "com.google.Chrome.code_sign_clone", kind: .folder,
        advisorNote: "🟢 Chrome temp APFS code-signing clones — safe to delete after quitting Chrome",
        tagHex: "#E53935",
        children: [
            DemoNode(202, "code_sign_7ImYdi.app", kind: .file, sizeGB: 10.4),
            DemoNode(203, "code_sign_JzlG8.app", kind: .file, sizeGB: 9.8),
            DemoNode(204, "code_sign_4Abb.app", kind: .file, sizeGB: 6.2),
            DemoNode(205, "code_sign_PDmwK.app", kind: .file, sizeGB: 4.4)
        ]
    )

    let media = DemoNode(
        101, "Media & Projects", kind: .folder,
        children: [
            DemoNode(102, "4K_Drone_Edit", kind: .folder, children: [
                DemoNode(103, "Alps_Master_4K.mp4", kind: .file, sizeGB: 32.4),
                DemoNode(104, "Iceland_RAW.mov", kind: .file, sizeGB: 24.8),
                DemoNode(105, "Studio_Interview.mp4", kind: .file, sizeGB: 14.6),
                DemoNode(106, "Soundtrack_Master.flac", kind: .file, sizeGB: 5.2),
                DemoNode(107, "Color_LUTs.zip", kind: .file, sizeGB: 3.1)
            ]),
            DemoNode(108, "Photo_Archive", kind: .folder, children: [
                DemoNode(109, "RAW_2026_Selects.dng", kind: .file, sizeGB: 18.2),
                DemoNode(110, "Travel_Exports.heic", kind: .file, sizeGB: 9.4),
                DemoNode(111, "Client_Layouts.psd", kind: .file, sizeGB: 6.8),
                DemoNode(112, "Catalog_Backup.7z", kind: .file, sizeGB: 4.1)
            ]),
            DemoNode(113, "Dev_Workspace", kind: .folder, children: [
                DemoNode(114, "DockerDesktop.raw", kind: .file, sizeGB: 14.5),
                DemoNode(115, "ML_Weights.tar.gz", kind: .file, sizeGB: 8.6),
                DemoNode(116, "ByteHound_Core.swift", kind: .file, sizeGB: 4.9),
                DemoNode(117, "Dataset_Export.csv", kind: .file, sizeGB: 3.8),
                DemoNode(118, "Podcast_Mix.mp3", kind: .file, sizeGB: 2.9),
                DemoNode(119, "Architecture.pdf", kind: .file, sizeGB: 2.1)
            ])
        ]
    )

    let library = DemoNode(
        120, "Library", kind: .folder,
        children: [
            DemoNode(121, "Developer", kind: .folder, children: [
                DemoNode(122, "DerivedData.xcarchive", kind: .file, sizeGB: 22.4),
                DemoNode(123, "iOS_18_Sim.dmg", kind: .file, sizeGB: 16.8),
                DemoNode(124, "SwiftPM_Cache.zip", kind: .file, sizeGB: 6.5)
            ]),
            DemoNode(125, "Application Support", kind: .folder, children: [
                DemoNode(126, "Postgres_Data.sql", kind: .file, sizeGB: 12.1),
                DemoNode(127, "VoiceModels.bin", kind: .file, sizeGB: 9.4),
                DemoNode(128, "Browser_Cache.dat", kind: .file, sizeGB: 6.2)
            ])
        ]
    )

    let users = DemoNode(
        10, "Users / alex", kind: .folder,
        children: [
            media,
            library,
            DemoNode(130, "Downloads", kind: .folder, children: [
                DemoNode(131, "Xcode_16.xip", kind: .file, sizeGB: 11.8),
                DemoNode(132, "Conference_Talk.mp4", kind: .file, sizeGB: 7.4),
                DemoNode(133, "Ubuntu_ARM64.iso", kind: .file, sizeGB: 4.8),
                DemoNode(134, "Invoices_2026.pdf", kind: .file, sizeGB: 2.2)
            ])
        ]
    )

    let privateVar = DemoNode(
        20, "private / var / folders", kind: .folder,
        children: [
            chromeClone,
            DemoNode(210, "T_Caches", kind: .folder, children: [
                DemoNode(211, "dyld_shared.bin", kind: .file, sizeGB: 6.4),
                DemoNode(212, "updater_pkg.dmg", kind: .file, sizeGB: 4.1)
            ])
        ]
    )

    let apps = DemoNode(
        30, "Applications", kind: .folder,
        children: [
            DemoNode(31, "Xcode.app", kind: .file, sizeGB: 18.4),
            DemoNode(32, "FinalCutPro.app", kind: .file, sizeGB: 9.8),
            DemoNode(33, "Docker.app", kind: .file, sizeGB: 6.2),
            DemoNode(34, "Blender.app", kind: .file, sizeGB: 4.6),
            DemoNode(35, "AudioPlugins.wav", kind: .file, sizeGB: 3.4)
        ]
    )

    let root = DemoNode(
        1, "Macintosh HD", kind: .drive,
        children: [
            users,
            DemoNode(900, "Free Space", kind: .freeSpace, sizeGB: 118.0),
            apps,
            privateVar,
            DemoNode(901, "Unknown / System Space", kind: .unknownSpace, sizeGB: 24.5)
        ]
    )
    return (root, users, media, chromeClone)
}

struct LayoutRect {
    let node: DemoNode
    let frame: CGRect
    let headerH: CGFloat
    let depth: Int
    let expanded: Bool
    let grayedOut: Bool
}

func squarify(_ nodes: [DemoNode], bounds: CGRect) -> [(DemoNode, CGRect)] {
    let sorted = nodes.sorted { $0.sizeGB > $1.sizeGB }
    let total = sorted.reduce(0.0) { $0 + $1.sizeGB }
    guard total > 0, bounds.width > 1, bounds.height > 1 else { return [] }
    let areaTotal = Double(bounds.width * bounds.height)
    let areas = sorted.map { ($0.sizeGB / total) * areaTotal }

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
                out.append((sorted[i], CGRect(x: cx, y: rem.minY, width: w, height: h)))
                cx += w
            }
            rem = CGRect(x: rem.minX, y: rem.minY + h, width: rem.width, height: max(0, rem.height - h))
        } else {
            let w = min(rem.width, CGFloat(sum / Double(rem.height)))
            var cy = rem.minY
            for i in idx..<end {
                let h = (i == end - 1) ? max(0, rem.maxY - cy) : (w > 0 ? CGFloat(areas[i]) / w : 0)
                out.append((sorted[i], CGRect(x: rem.minX, y: cy, width: w, height: h)))
                cy += h
            }
            rem = CGRect(x: rem.minX + w, y: rem.minY, width: max(0, rem.width - w), height: rem.height)
        }
        idx = end
    }
    return out
}

func computeLayout(focus: DemoNode, bounds: CGRect, maxDepth: Int, mp4FilterGrayOut: Bool) -> [LayoutRect] {
    var out: [LayoutRect] = []
    let rootH: CGFloat = 20
    let pad: CGFloat = 3

    func matchesMP4(_ n: DemoNode) -> Bool {
        if !mp4FilterGrayOut { return true }
        if n.kind == .file { return n.ext == "mp4" || n.ext == "mov" }
        return n.children.contains { matchesMP4($0) }
    }

    out.append(LayoutRect(node: focus, frame: bounds, headerH: rootH, depth: 0, expanded: true, grayedOut: false))
    let inner = CGRect(x: bounds.minX + pad, y: bounds.minY + rootH, width: bounds.width - pad * 2, height: bounds.height - rootH - pad)

    func recurse(_ parent: DemoNode, in rect: CGRect, depth: Int) {
        let laid = squarify(parent.children, bounds: rect)
        for (child, r) in laid {
            if r.width < 12 || r.height < 12 { continue }
            let expand = (child.kind == .folder && !child.children.isEmpty && depth <= maxDepth && r.width > 64 && r.height > 44)
            let gray = mp4FilterGrayOut && !matchesMP4(child)
            out.append(LayoutRect(node: child, frame: r, headerH: expand ? 18 : 0, depth: depth, expanded: expand, grayedOut: gray))
            if expand {
                let sub = CGRect(x: r.minX + pad, y: r.minY + 18, width: r.width - pad * 2, height: r.height - 18 - pad)
                if sub.width > 12 && sub.height > 12 {
                    recurse(child, in: sub, depth: depth + 1)
                }
            }
        }
    }

    recurse(focus, in: inner, depth: 1)
    return out
}

// MARK: - Colors (Exact ByteHound Classic + File Classes Palette)

func hex(_ s: String) -> NSColor {
    let v = UInt64(s.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x808080
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

func classColor(ext: String) -> NSColor {
    switch ext {
    case "mp4", "mov", "mkv": return hex("#D9534F")        // Video
    case "mp3", "flac", "wav": return hex("#E6A23C")       // Audio
    case "dng", "heic", "psd", "png": return hex("#5CB85C")// Images
    case "zip", "7z", "gz", "dmg", "xip", "iso": return hex("#9B59B6") // Archives
    case "pdf", "csv": return hex("#4A90D9")               // Documents
    case "swift", "sql": return hex("#1ABC9C")             // Code
    case "app", "bin", "xcarchive": return hex("#E67E22")  // Apps / Build
    case "raw", "dat": return hex("#7F8C8D")               // VMs / Disk images
    default: return hex("#7CB3E6")
    }
}

func shade(_ c: NSColor, depth: Int) -> NSColor {
    let f = max(0.45, 1.0 - Double(max(0, depth - 1)) * 0.14)
    return NSColor(srgbRed: c.redComponent * f, green: c.greenComponent * f, blue: c.blueComponent * f, alpha: 1)
}

func grayOut(_ c: NSColor) -> NSColor {
    let lum = 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
    let m = 0.62 * 0.55 + 0.38 * lum
    return NSColor(srgbRed: m, green: m, blue: m, alpha: 0.72)
}

func lift(_ c: NSColor, _ a: CGFloat) -> NSColor {
    NSColor(srgbRed: min(1, c.redComponent + a), green: min(1, c.greenComponent + a), blue: min(1, c.blueComponent + a), alpha: 1)
}

func textColor(for fill: NSColor) -> NSColor {
    let lum = 0.2126 * fill.redComponent + 0.7152 * fill.greenComponent + 0.0722 * fill.blueComponent
    return lum > 0.50 ? NSColor(srgbRed: 0.10, green: 0.09, blue: 0.08, alpha: 1) : .white
}

func formatGB(_ gb: Double) -> String {
    gb >= 100 ? String(format: "%.0f GB", gb) : String(format: "%.1f GB", gb)
}

// MARK: - Window Frame Renderer

struct FrameState {
    var focus: DemoNode
    var fileClasses: Bool
    var mp4Filter: Bool
    var filterText: String
    var hoveredId: Int?
    var selectedId: Int?
    var tooltipNode: DemoNode?
    var cursorPos: CGPoint
    var showCursor: Bool = true
    var clickRipple: CGFloat // 0..1
    var zoomFromRect: CGRect?
    var zoomProgress: CGFloat // 0..1
    var zoomIn: Bool
    var viewablePct: CGFloat
    var captionBanner: String
}

let W: CGFloat = 960
let H: CGFloat = 600
let titleBarH: CGFloat = 28
let toolBarH: CGFloat = 38
let statusBarH: CGFloat = 24
let canvasRect = CGRect(x: 12, y: titleBarH + toolBarH + 2, width: W - 14, height: H - titleBarH - toolBarH - statusBarH - 4)

func drawText(_ s: String, in rect: CGRect, font: NSFont, color: NSColor, align: NSTextAlignment = .left) {
    guard rect.width > 6, rect.height > 6 else { return }
    let p = NSMutableParagraphStyle()
    p.alignment = align
    p.lineBreakMode = .byTruncatingMiddle
    (s as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
}

func renderFrame(_ st: FrameState, scale: CGFloat = 1.0, saveTo path: String) throws {
    let pw = Int(W * scale)
    let ph = Int(H * scale)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: W, height: H)

    NSGraphicsContext.saveGraphicsState()
    let baseCtx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    baseCtx.translateBy(x: 0, y: H)
    baseCtx.scaleBy(x: 1, y: -1)
    let flippedNS = NSGraphicsContext(cgContext: baseCtx, flipped: true)
    NSGraphicsContext.current = flippedNS
    let ctx = baseCtx

    // Window background
    ctx.setFillColor(NSColor(srgbRed: 0.14, green: 0.13, blue: 0.12, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    // 1. macOS Title Bar
    ctx.setFillColor(NSColor(srgbRed: 0.19, green: 0.18, blue: 0.17, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: titleBarH))
    let lights: [(CGFloat, NSColor)] = [(16, hex("#FF5F56")), (36, hex("#FFBD2E")), (56, hex("#27C93F"))]
    for (lx, lc) in lights {
        ctx.setFillColor(lc.cgColor)
        ctx.fillEllipse(in: CGRect(x: lx - 6, y: 8, width: 12, height: 12))
    }
    let pathTitle = st.focus.id == 1 ? "/ (Macintosh HD)" : (st.focus.id == 10 ? "/Users/alex" : "/Users/alex/Media & Projects")
    drawText(
        "ByteHound — \(pathTitle) — 118 GB free",
        in: CGRect(x: 90, y: 6, width: W - 180, height: 18),
        font: .systemFont(ofSize: 12, weight: .semibold),
        color: NSColor(srgbRed: 0.88, green: 0.86, blue: 0.83, alpha: 1),
        align: .center
    )

    // 2. Classic SpaceSniffer Toolbar
    ctx.setFillColor(NSColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: titleBarH, width: W, height: toolBarH))
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
    ctx.fill(CGRect(x: 0, y: titleBarH + toolBarH - 1, width: W, height: 1))

    let tbY = titleBarH + 6
    let buttons: [(String, Bool)] = [
        ("+", false), ("←", false), ("↑", false), ("⌂", false),
        ("−", false), ("+", false),
        ("Classes", st.fileClasses), ("Free", true), ("Gray-Out", st.mp4Filter)
    ]
    var bx: CGFloat = 10
    for (label, active) in buttons {
        let bw: CGFloat = label.count > 2 ? 64 : 26
        let r = CGRect(x: bx, y: tbY, width: bw, height: 25)
        let p = CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor((active ? hex("#E8961E") : NSColor(srgbRed: 0.24, green: 0.23, blue: 0.22, alpha: 1)).cgColor)
        ctx.addPath(p); ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.15).cgColor)
        ctx.setLineWidth(1); ctx.addPath(p); ctx.strokePath()
        drawText(
            label,
            in: CGRect(x: r.minX, y: r.minY + 5, width: r.width, height: 16),
            font: .systemFont(ofSize: 11, weight: active ? .bold : .medium),
            color: active ? NSColor(srgbRed: 0.10, green: 0.08, blue: 0.04, alpha: 1) : .white,
            align: .center
        )
        bx += bw + 5
    }

    // Filter Box
    let filterRect = CGRect(x: bx + 6, y: tbY, width: W - bx - 140, height: 25)
    let fp = CGPath(roundedRect: filterRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
    ctx.setFillColor(NSColor(srgbRed: 0.11, green: 0.10, blue: 0.09, alpha: 1).cgColor)
    ctx.addPath(fp); ctx.fillPath()
    ctx.setStrokeColor((st.mp4Filter ? hex("#E8961E") : NSColor.white.withAlphaComponent(0.18)).cgColor)
    ctx.setLineWidth(st.mp4Filter ? 1.5 : 1); ctx.addPath(fp); ctx.strokePath()
    drawText(
        st.filterText.isEmpty ? "Filter (e.g. *.mp4; >100mb; |\\node_modules; :attr:offline)" : st.filterText,
        in: CGRect(x: filterRect.minX + 8, y: filterRect.minY + 5, width: filterRect.width - 16, height: 16),
        font: .monospacedSystemFont(ofSize: 11, weight: .regular),
        color: st.filterText.isEmpty ? NSColor.white.withAlphaComponent(0.35) : hex("#F5EFE7"),
        align: .left
    )

    // Progress Bar
    let progRect = CGRect(x: W - 122, y: tbY + 4, width: 110, height: 16)
    ctx.setFillColor(NSColor(srgbRed: 0.22, green: 0.21, blue: 0.20, alpha: 1).cgColor)
    ctx.addPath(CGPath(roundedRect: progRect, cornerWidth: 4, cornerHeight: 4, transform: nil)); ctx.fillPath()
    ctx.setFillColor(hex("#4E8B52").cgColor)
    ctx.addPath(CGPath(roundedRect: progRect, cornerWidth: 4, cornerHeight: 4, transform: nil)); ctx.fillPath()
    drawText(
        formatGB(st.focus.sizeGB),
        in: CGRect(x: progRect.minX, y: progRect.minY + 1, width: progRect.width, height: 14),
        font: .systemFont(ofSize: 10, weight: .bold),
        color: .white,
        align: .center
    )

    // 3. Left Viewable Percent Bar
    let barTrack = CGRect(x: 2, y: canvasRect.minY, width: 7, height: canvasRect.height)
    ctx.setFillColor(NSColor(srgbRed: 0.24, green: 0.23, blue: 0.21, alpha: 1).cgColor)
    ctx.fill(barTrack)
    let fh = barTrack.height * st.viewablePct
    ctx.setFillColor(hex("#E8961E").cgColor)
    ctx.fill(CGRect(x: barTrack.minX + 1, y: barTrack.maxY - fh, width: barTrack.width - 2, height: fh))

    // 4. Treemap Canvas (with optional cubic DynaZoom!)
    let rects = computeLayout(focus: st.focus, bounds: canvasRect, maxDepth: 2, mp4FilterGrayOut: st.mp4Filter)

    ctx.saveGState()
    ctx.clip(to: canvasRect)

    if let src = st.zoomFromRect {
        let t = 1.0 - pow(1.0 - Double(st.zoomProgress), 3.0)
        let sR = st.zoomIn ? src : canvasRect
        let eR = st.zoomIn ? canvasRect : src
        let cx = sR.minX + (eR.minX - sR.minX) * t
        let cy = sR.minY + (eR.minY - sR.minY) * t
        let cw = sR.width + (eR.width - sR.width) * t
        let ch = sR.height + (eR.height - sR.height) * t
        let sx = cw / canvasRect.width
        let sy = ch / canvasRect.height
        ctx.translateBy(x: cx - canvasRect.minX * sx, y: cy - canvasRect.minY * sy)
        ctx.scaleBy(x: sx, y: sy)
    }

    var elevated: LayoutRect? = nil

    for lr in rects {
        let isHovered = (st.hoveredId == lr.node.id)
        let isSelected = (st.selectedId == lr.node.id)
        if isSelected { elevated = lr }

        var base: NSColor
        switch lr.node.kind {
        case .drive: base = hex("#E8961E")
        case .folder: base = shade(hex("#DFB889"), depth: lr.depth)
        case .freeSpace: base = hex("#4E8B52")
        case .unknownSpace: base = hex("#8E8E8E")
        case .file:
            base = shade(st.fileClasses ? classColor(ext: lr.node.ext) : hex("#7CB3E6"), depth: lr.depth)
        }
        if lr.grayedOut { base = grayOut(base) }
        if isHovered { base = lift(base, 0.14) }

        let f = lr.frame.insetBy(dx: 0.6, dy: 0.6)
        ctx.setFillColor(base.cgColor)
        ctx.fill(f)

        // Subtle SpaceSniffer bevel
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.75)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: f.minX + 0.5, y: f.maxY - 0.5))
        ctx.addLine(to: CGPoint(x: f.minX + 0.5, y: f.minY + 0.5))
        ctx.addLine(to: CGPoint(x: f.maxX - 0.5, y: f.minY + 0.5))
        ctx.strokePath()

        let bCol = isHovered ? NSColor.white.withAlphaComponent(0.9) : NSColor.black.withAlphaComponent(0.38)
        ctx.setStrokeColor(bCol.cgColor)
        ctx.setLineWidth(isHovered ? 1.6 : 0.9)
        ctx.stroke(f)

        // Tag corner marker
        if let th = lr.node.tagHex, f.width > 16, f.height > 16 {
            let tri: CGFloat = 12
            ctx.setFillColor(hex(th).cgColor)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: f.maxX - tri, y: f.minY))
            ctx.addLine(to: CGPoint(x: f.maxX, y: f.minY))
            ctx.addLine(to: CGPoint(x: f.maxX, y: f.minY + tri))
            ctx.closePath(); ctx.fillPath()
        }

        let fg = textColor(for: base)
        let szStr = formatGB(lr.node.sizeGB)
        if lr.expanded {
            drawText(
                "\(lr.node.name) - \(szStr)",
                in: CGRect(x: f.minX + 5, y: f.minY + 2, width: f.width - 14, height: lr.headerH - 2),
                font: .systemFont(ofSize: 11, weight: lr.depth == 0 ? .bold : .semibold),
                color: fg,
                align: .left
            )
        } else if f.width > 34 && f.height > 20 {
            if f.height > 32 {
                drawText(lr.node.name, in: CGRect(x: f.minX + 3, y: f.midY - 13, width: f.width - 6, height: 14), font: .systemFont(ofSize: 11, weight: .medium), color: fg, align: .center)
                drawText(szStr, in: CGRect(x: f.minX + 3, y: f.midY + 1, width: f.width - 6, height: 13), font: .systemFont(ofSize: 10, weight: .regular), color: fg.withAlphaComponent(0.88), align: .center)
            } else {
                drawText(lr.node.name, in: CGRect(x: f.minX + 3, y: f.midY - 7, width: f.width - 6, height: 14), font: .systemFont(ofSize: 10.5, weight: .medium), color: fg, align: .center)
            }
        }
    }

    // Selected yellow drop-shadow outline
    if let sel = elevated {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.75).cgColor)
        ctx.setStrokeColor(NSColor(srgbRed: 1.0, green: 0.92, blue: 0.42, alpha: 0.96).cgColor)
        ctx.setLineWidth(2.2)
        ctx.stroke(sel.frame.insetBy(dx: 0.8, dy: 0.8))
        ctx.restoreGState()
    }

    ctx.restoreGState()

    // 5. Tooltip (if active)
    if let tn = st.tooltipNode {
        var lines = [
            tn.name,
            "On disk: \(formatGB(tn.sizeGB))  •  Direct items: \(max(1, tn.children.count))"
        ]
        if let adv = tn.advisorNote {
            lines.append(adv)
        }
        let body = lines.joined(separator: "\n")
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white]
        let bnd = (body as NSString).boundingRect(with: CGSize(width: 410, height: 140), options: [.usesLineFragmentOrigin], attributes: attrs)
        let bw = ceil(bnd.width) + 20
        let bh = ceil(bnd.height) + 14
        var tx = st.cursorPos.x + 14
        var ty = st.cursorPos.y + 14
        if tx + bw > W - 12 { tx = max(16, st.cursorPos.x - bw - 14) }
        if ty + bh > H - statusBarH - 12 { ty = max(titleBarH + toolBarH + 8, st.cursorPos.y - bh - 12) }
        let box = CGRect(x: tx, y: ty, width: bw, height: bh)
        let bp = CGPath(roundedRect: box, cornerWidth: 7, cornerHeight: 7, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 3), blur: 10, color: NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 0.95).cgColor)
        ctx.addPath(bp); ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
        ctx.setLineWidth(1); ctx.addPath(bp); ctx.strokePath()
        (body as NSString).draw(with: CGRect(x: box.minX + 10, y: box.minY + 7, width: bw - 20, height: bh - 14), options: [.usesLineFragmentOrigin], attributes: attrs)
    }

    // 6. Status Bar
    ctx.setFillColor(NSColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: H - statusBarH, width: W, height: statusBarH))
    let statusLeft = st.mp4Filter
        ? "Filter active: *.mp4;>100mb (Gray-Out mode)"
        : "Scan complete — 42,810 files, 3,190 folders (\(formatGB(st.focus.sizeGB)))"
    drawText(statusLeft, in: CGRect(x: 12, y: H - statusBarH + 5, width: 560, height: 15), font: .systemFont(ofSize: 11), color: NSColor.white.withAlphaComponent(0.68), align: .left)
    drawText("\(Int(round(st.viewablePct * 100)))% of root  |  ● Live FSEvents  |  0 B SSD writes", in: CGRect(x: W - 360, y: H - statusBarH + 5, width: 348, height: 15), font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: hex("#8FD19E"), align: .right)

    // 7. Subtle floating feature caption pill (bottom-center)
    if !st.captionBanner.isEmpty {
        let capAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
        let cb = (st.captionBanner as NSString).boundingRect(with: CGSize(width: 600, height: 30), options: [], attributes: capAttrs)
        let cw = ceil(cb.width) + 28
        let ch: CGFloat = 28
        let cr = CGRect(x: (W - cw) / 2, y: H - statusBarH - ch - 12, width: cw, height: ch)
        let cp = CGPath(roundedRect: cr, cornerWidth: 14, cornerHeight: 14, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.88).cgColor)
        ctx.addPath(cp); ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(hex("#E8961E").withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.2); ctx.addPath(cp); ctx.strokePath()
        drawText(st.captionBanner, in: CGRect(x: cr.minX, y: cr.minY + 6, width: cr.width, height: 16), font: .systemFont(ofSize: 12, weight: .semibold), color: .white, align: .center)
    }

    // 8. Click ripple + crisp macOS pointer arrow
    if st.clickRipple > 0 {
        let rad = 6 + st.clickRipple * 20
        ctx.setStrokeColor(hex("#E8961E").withAlphaComponent(1.0 - st.clickRipple).cgColor)
        ctx.setLineWidth(2.2)
        ctx.strokeEllipse(in: CGRect(x: st.cursorPos.x - rad, y: st.cursorPos.y - rad, width: rad * 2, height: rad * 2))
    }
    if st.showCursor && st.cursorPos.x > 0 {
        let p = st.cursorPos
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 3, color: NSColor.black.withAlphaComponent(0.55).cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.6)
        ctx.beginPath()
        ctx.move(to: p)
        ctx.addLine(to: CGPoint(x: p.x, y: p.y + 18))
        ctx.addLine(to: CGPoint(x: p.x + 5, y: p.y + 14))
        ctx.addLine(to: CGPoint(x: p.x + 9, y: p.y + 21))
        ctx.addLine(to: CGPoint(x: p.x + 12, y: p.y + 19.5))
        ctx.addLine(to: CGPoint(x: p.x + 8, y: p.y + 12.5))
        ctx.addLine(to: CGPoint(x: p.x + 14, y: p.y + 12.5))
        ctx.closePath()
        ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()
    }

    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: path))
}

// MARK: - Helper to find rects & interpolate cursor

let (root, users, media, chromeClone) = makeDemoDisk()

let rootRects = computeLayout(focus: root, bounds: canvasRect, maxDepth: 2, mp4FilterGrayOut: false)
let usersRectInRoot = rootRects.first { $0.node.id == users.id }!.frame
let chromeRectInRoot = rootRects.first { $0.node.id == chromeClone.id }?.frame ?? CGRect(x: 680, y: 420, width: 120, height: 90)

let usersRects = computeLayout(focus: users, bounds: canvasRect, maxDepth: 2, mp4FilterGrayOut: false)
let mediaRectInUsers = usersRects.first { $0.node.id == media.id }!.frame

func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
    let e = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
    return CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e)
}

// 1. Export two crisp 2x Retina static screenshots for README.md!
try renderFrame(
    FrameState(
        focus: root, fileClasses: false, mp4Filter: false, filterText: "",
        hoveredId: chromeClone.id, selectedId: chromeClone.id, tooltipNode: chromeClone,
        cursorPos: CGPoint(x: chromeRectInRoot.midX, y: chromeRectInRoot.midY), showCursor: false,
        clickRipple: 0, zoomFromRect: nil, zoomProgress: 1, zoomIn: true,
        viewablePct: 1.0, captionBanner: ""
    ),
    scale: 2.0,
    saveTo: "\(shotDir)/treemap-classic.png"
)

try renderFrame(
    FrameState(
        focus: media, fileClasses: true, mp4Filter: false, filterText: "",
        hoveredId: 103, selectedId: 103, tooltipNode: nil,
        cursorPos: CGPoint(x: -50, y: -50), showCursor: false,
        clickRipple: 0, zoomFromRect: nil, zoomProgress: 1, zoomIn: true,
        viewablePct: CGFloat(media.sizeGB / root.sizeGB), captionBanner: ""
    ),
    scale: 2.0,
    saveTo: "\(shotDir)/treemap-classes.png"
)

// 2. Render 165 frames @ 15 fps = 11.0s seamless promo GIF!
let classesBtnPos = CGPoint(x: 226, y: titleBarH + 18)
let usersCenter = CGPoint(x: usersRectInRoot.midX, y: usersRectInRoot.midY)
let mediaCenter = CGPoint(x: mediaRectInUsers.midX, y: mediaRectInUsers.midY)
let chromeCenter = CGPoint(x: chromeRectInRoot.midX, y: chromeRectInRoot.midY)
let filterCenter = CGPoint(x: 520, y: titleBarH + 18)
let homeBtnPos = CGPoint(x: 114, y: titleBarH + 18)

let totalFrames = 165
for f in 0..<totalFrames {
    var st = FrameState(
        focus: root, fileClasses: false, mp4Filter: false, filterText: "",
        hoveredId: nil, selectedId: nil, tooltipNode: nil,
        cursorPos: CGPoint(x: 480, y: 310), clickRipple: 0,
        zoomFromRect: nil, zoomProgress: 1, zoomIn: true,
        viewablePct: 1.0, captionBanner: ""
    )

    if f < 22 {
        // Phase 1: Classic SpaceSniffer palette overview, cursor moves to File Classes button
        let t = CGFloat(f) / 21.0
        st.cursorPos = lerp(CGPoint(x: 480, y: 310), classesBtnPos, t)
        st.captionBanner = "Classic SpaceSniffer nested treemap — native on macOS"
    } else if f < 44 {
        // Phase 2: Click File Classes ON -> colorful file-type visualization!
        let local = f - 22
        st.fileClasses = true
        st.clickRipple = local < 7 ? CGFloat(local) / 6.0 : 0
        st.cursorPos = lerp(classesBtnPos, usersCenter, min(1, CGFloat(max(0, local - 5)) / 16.0))
        if local > 14 { st.hoveredId = users.id }
        st.captionBanner = "File Classes (⌘T) — Video, Audio, Photos, Archives, Code at a glance"
    } else if f < 66 {
        // Phase 3: Double-click Users -> smooth DynaZoom IN!
        let local = f - 44
        st.fileClasses = true
        st.focus = users
        st.viewablePct = CGFloat(users.sizeGB / root.sizeGB)
        if local < 10 {
            st.zoomFromRect = usersRectInRoot
            st.zoomProgress = CGFloat(local + 1) / 10.0
            st.zoomIn = true
            st.clickRipple = local < 5 ? CGFloat(local) / 4.0 : 0
            st.cursorPos = usersCenter
        } else {
            st.cursorPos = lerp(usersCenter, mediaCenter, CGFloat(local - 10) / 11.0)
            if local > 15 { st.hoveredId = media.id }
        }
        st.captionBanner = "Double-click any folder for smooth DynaZoom"
    } else if f < 98 {
        // Phase 4: DynaZoom IN deeper into Media & Projects (full colorful file breakdown!)
        let local = f - 66
        st.fileClasses = true
        st.focus = media
        st.viewablePct = CGFloat(media.sizeGB / root.sizeGB)
        if local < 10 {
            st.zoomFromRect = mediaRectInUsers
            st.zoomProgress = CGFloat(local + 1) / 10.0
            st.zoomIn = true
            st.clickRipple = local < 5 ? CGFloat(local) / 4.0 : 0
            st.cursorPos = mediaCenter
        } else {
            st.cursorPos = lerp(mediaCenter, filterCenter, min(1, CGFloat(local - 10) / 18.0))
            st.selectedId = 103
        }
        st.captionBanner = "Zoom deep into folders — every file sized & color-coded by type"
    } else if f < 126 {
        // Phase 5: Single-line filter `*.mp4;>100mb` with Gray-Out mode!
        let local = f - 98
        st.fileClasses = true
        st.focus = media
        st.viewablePct = CGFloat(media.sizeGB / root.sizeGB)
        st.mp4Filter = true
        st.filterText = "*.mp4; *.mov; >100mb"
        st.clickRipple = local < 6 ? CGFloat(local) / 5.0 : 0
        st.cursorPos = lerp(filterCenter, homeBtnPos, min(1, CGFloat(max(0, local - 14)) / 12.0))
        st.captionBanner = "Instant single-line filter + Gray-Out mode (⌘G)"
    } else if f < 150 {
        // Phase 6: Zoom OUT back to Macintosh HD + hover Chrome code_sign_clone showing Safety Advisor!
        let local = f - 126
        st.fileClasses = true
        st.focus = root
        st.viewablePct = 1.0
        if local < 9 {
            st.zoomFromRect = usersRectInRoot
            st.zoomProgress = CGFloat(local + 1) / 9.0
            st.zoomIn = false
            st.cursorPos = homeBtnPos
        } else {
            st.cursorPos = lerp(homeBtnPos, chromeCenter, min(1, CGFloat(local - 9) / 8.0))
            if local >= 14 {
                st.hoveredId = chromeClone.id
                st.selectedId = chromeClone.id
                st.tooltipNode = chromeClone
            }
        }
        st.captionBanner = "Built-in macOS Path Safety Advisor spots hidden System Data bloat"
    } else {
        // Phase 7: Clean hold on Macintosh HD (seamless transition back to frame 0)
        let local = f - 150
        st.fileClasses = local < 8
        st.focus = root
        st.viewablePct = 1.0
        st.cursorPos = lerp(chromeCenter, CGPoint(x: 480, y: 310), CGFloat(local) / 14.0)
        st.captionBanner = "ByteHound — Free MIT • 1.8 MB Universal macOS 12+"
    }

    let framePath = String(format: "%@/frame_%04d.png", outDir, f)
    try renderFrame(st, scale: 1.0, saveTo: framePath)
}

print("Rendered \(totalFrames) promo frames and 2 Retina screenshots!")
