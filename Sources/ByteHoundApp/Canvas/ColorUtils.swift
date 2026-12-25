import AppKit
import ByteHoundCore

/// Fast sRGB color triple avoiding repeated `NSColor.usingColorSpace(.sRGB)` & hex parsing in hot draw loops.
struct RGBColor: Equatable {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    let a: CGFloat

    init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    @inline(__always)
    var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    @inline(__always)
    func shaded(depth: Int, levelContrast: Double) -> RGBColor {
        let effectiveDepth = max(0, depth - 1)
        let factor = CGFloat(max(0.32, 1.0 - Double(effectiveDepth) * levelContrast * 0.42))
        return RGBColor(
            r: max(0, min(1, r * factor)),
            g: max(0, min(1, g * factor)),
            b: max(0, min(1, b * factor)),
            a: a
        )
    }

    @inline(__always)
    func grayedOut() -> RGBColor {
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        let mixed = 0.65 * 0.72 + 0.35 * lum
        return RGBColor(r: mixed, g: mixed, b: mixed, a: 0.72)
    }

    @inline(__always)
    func borderColor(borderContrast: Double) -> CGColor {
        let darken = CGFloat(max(0.15, 1.0 - borderContrast * 0.68))
        return CGColor(srgbRed: r * darken, green: g * darken, blue: b * darken, alpha: a)
    }

    @inline(__always)
    func lifted(by amount: CGFloat) -> RGBColor {
        RGBColor(
            r: min(1.0, r + amount),
            g: min(1.0, g + amount),
            b: min(1.0, b + amount),
            a: a
        )
    }

    @inline(__always)
    var isLight: Bool {
        (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.50
    }
}

/// Precomputed color & extension palette rebuilt only when `AppConfig` or `useFileClasses` changes.
/// Eliminates all hex parsing, `NSColor` space conversions, and linear extension scans during rendering.
struct TreemapColorPalette {
    static let darkText = NSColor(srgbRed: 0.10, green: 0.09, blue: 0.08, alpha: 1.0)
    static let lightText = NSColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
    static let darkSubtext = darkText.withAlphaComponent(0.88)
    static let lightSubtext = lightText.withAlphaComponent(0.88)

    let levelContrast: Double
    let borderContrast: Double
    let useFileClasses: Bool

    let driveRGB: RGBColor
    let folderRGB: RGBColor
    let fileRGB: RGBColor
    let freeRGB: RGBColor
    let unknownRGB: RGBColor
    let snapshotRGB: RGBColor

    let driveCGColor: CGColor
    let extColorMap: [String: RGBColor]
    let tagCGColors: [CGColor]

    init(config: AppConfig, useFileClasses: Bool) {
        self.levelContrast = config.levelContrast
        self.borderContrast = config.borderContrast
        self.useFileClasses = useFileClasses

        self.driveRGB = ColorUtils.rgb(hex: config.driveColorHex, fallback: RGBColor(r: 0.91, g: 0.59, b: 0.12))
        self.folderRGB = ColorUtils.rgb(hex: config.folderColorHex, fallback: RGBColor(r: 0.87, g: 0.72, b: 0.54))
        self.fileRGB = ColorUtils.rgb(hex: config.fileColorHex, fallback: RGBColor(r: 0.49, g: 0.70, b: 0.90))
        self.freeRGB = ColorUtils.rgb(hex: config.freeSpaceColorHex, fallback: RGBColor(r: 0.31, g: 0.55, b: 0.32))
        self.unknownRGB = ColorUtils.rgb(hex: config.unknownSpaceColorHex, fallback: RGBColor(r: 0.56, g: 0.56, b: 0.56))
        self.snapshotRGB = RGBColor(r: 0.32, g: 0.38, b: 0.46)
        self.driveCGColor = driveRGB.cgColor

        var map: [String: RGBColor] = [:]
        if useFileClasses {
            for fc in config.fileClasses {
                let rgb = ColorUtils.rgb(hex: fc.hexColor, fallback: fileRGB)
                for ext in fc.extensions {
                    if map[ext] == nil {
                        map[ext] = rgb
                    }
                }
            }
        }
        self.extColorMap = map

        var tags: [CGColor] = []
        for raw in 0...4 {
            let t = TagColor(rawValue: UInt8(raw)) ?? .none
            tags.append(ColorUtils.rgb(hex: t.hexColor, fallback: RGBColor(r: 0, g: 0, b: 0)).cgColor)
        }
        self.tagCGColors = tags
    }

    @inline(__always)
    func baseFillRGB(for rect: TreemapRect) -> RGBColor {
        let base: RGBColor
        let applyDepthShade: Bool
        switch rect.kind {
        case .snapshotFrame:
            base = snapshotRGB
            applyDepthShade = false
        case .drive:
            base = driveRGB
            applyDepthShade = false
        case .folder:
            base = folderRGB
            applyDepthShade = true
        case .freeSpace:
            base = freeRGB
            applyDepthShade = false
        case .unknownSpace:
            base = unknownRGB
            applyDepthShade = false
        case .file:
            if useFileClasses, !rect.lowercaseExtension.isEmpty, let matched = extColorMap[rect.lowercaseExtension] {
                base = matched
            } else {
                base = fileRGB
            }
            applyDepthShade = true
        }

        let shaded = applyDepthShade ? base.shaded(depth: rect.depth, levelContrast: levelContrast) : base
        return rect.isGrayedOut ? shaded.grayedOut() : shaded
    }

    @inline(__always)
    func tagCGColor(for tag: TagColor) -> CGColor {
        let idx = Int(tag.rawValue)
        return idx < tagCGColors.count ? tagCGColors[idx] : tagCGColors[0]
    }
}

enum ColorUtils {
    static func rgb(hex: String, fallback: RGBColor = RGBColor(r: 0.5, g: 0.5, b: 0.5)) -> RGBColor {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return fallback }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return RGBColor(r: r, g: g, b: b, a: 1.0)
    }

    static func color(hex: String, fallback: NSColor = .gray) -> NSColor {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return fallback }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    static func hexString(from color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.sRGB) else { return "#808080" }
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    static func shaded(base: NSColor, depth: Int, levelContrast: Double) -> NSColor {
        guard let rgb = base.usingColorSpace(.sRGB) else { return base }
        let effectiveDepth = max(0, depth - 1)
        let factor = max(0.32, 1.0 - Double(effectiveDepth) * levelContrast * 0.42)
        return NSColor(
            srgbRed: max(0, min(1, rgb.redComponent * factor)),
            green: max(0, min(1, rgb.greenComponent * factor)),
            blue: max(0, min(1, rgb.blueComponent * factor)),
            alpha: 1.0
        )
    }

    static func borderColor(for fill: NSColor, borderContrast: Double) -> NSColor {
        guard let rgb = fill.usingColorSpace(.sRGB) else { return .darkGray }
        let darken = max(0.15, 1.0 - borderContrast * 0.68)
        return NSColor(
            srgbRed: rgb.redComponent * darken,
            green: rgb.greenComponent * darken,
            blue: rgb.blueComponent * darken,
            alpha: 1.0
        )
    }

    static func hoverLift(_ color: NSColor, amount: CGFloat) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color }
        return NSColor(
            srgbRed: min(1.0, rgb.redComponent + amount),
            green: min(1.0, rgb.greenComponent + amount),
            blue: min(1.0, rgb.blueComponent + amount),
            alpha: 1.0
        )
    }

    static func grayedOut(_ color: NSColor) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return .gray }
        let lum = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        let mixed = 0.65 * 0.72 + 0.35 * lum
        return NSColor(srgbRed: mixed, green: mixed, blue: mixed, alpha: 0.72)
    }

    static func contrastingTextColor(for fill: NSColor) -> NSColor {
        guard let rgb = fill.usingColorSpace(.sRGB) else { return .black }
        let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        return luminance > 0.50
            ? TreemapColorPalette.darkText
            : TreemapColorPalette.lightText
    }
}
