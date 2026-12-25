import AppKit
import ByteHoundCore

enum ColorUtils {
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

    /// Classic SpaceSniffer depth darkening: shallow blocks are bright warm tan/blue,
    /// deeper nested blocks smoothly darken according to `levelContrast`.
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

    /// Automatic high-contrast text color (dark charcoal on bright tiles, crisp white on darker deep tiles).
    static func contrastingTextColor(for fill: NSColor) -> NSColor {
        guard let rgb = fill.usingColorSpace(.sRGB) else { return .black }
        let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        return luminance > 0.50
            ? NSColor(srgbRed: 0.10, green: 0.09, blue: 0.08, alpha: 1.0)
            : NSColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
    }

    static func fillColor(
        for rect: TreemapRect,
        config: AppConfig,
        useFileClasses: Bool
    ) -> NSColor {
        let base: NSColor
        switch rect.kind {
        case .snapshotFrame:
            base = NSColor(srgbRed: 0.32, green: 0.38, blue: 0.46, alpha: 1.0)
        case .drive:
            base = color(hex: config.driveColorHex, fallback: .systemOrange)
        case .folder:
            base = color(hex: config.folderColorHex, fallback: .systemBrown)
        case .freeSpace:
            base = color(hex: config.freeSpaceColorHex, fallback: .systemGreen)
        case .unknownSpace:
            base = color(hex: config.unknownSpaceColorHex, fallback: .systemGray)
        case .file:
            if useFileClasses, let hex = config.fileClassColorHex(forLowercaseExtension: rect.lowercaseExtension) {
                base = color(hex: hex, fallback: color(hex: config.fileColorHex))
            } else {
                base = color(hex: config.fileColorHex, fallback: .systemBlue)
            }
        }

        let shadedColor = (rect.kind == .drive || rect.kind == .freeSpace || rect.kind == .unknownSpace || rect.kind == .snapshotFrame)
            ? base
            : shaded(base: base, depth: rect.depth, levelContrast: config.levelContrast)

        return rect.isGrayedOut ? grayedOut(shadedColor) : shadedColor
    }
}
