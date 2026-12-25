import Foundation

/// Four temporary in-memory tags matching SpaceSniffer's tagging system.
public enum TagColor: UInt8, Codable, CaseIterable, Sendable {
    case none = 0
    case red = 1
    case yellow = 2
    case green = 3
    case blue = 4

    public var localizedName: String {
        switch self {
        case .none: return ""
        case .red: return L10n.tr("tag.red")
        case .yellow: return L10n.tr("tag.yellow")
        case .green: return L10n.tr("tag.green")
        case .blue: return L10n.tr("tag.blue")
        }
    }

    public var hexColor: String {
        switch self {
        case .none: return "#000000"
        case .red: return "#E53935"
        case .yellow: return "#FBC02D"
        case .green: return "#43A047"
        case .blue: return "#1E88E5"
        }
    }
}

public struct FileAttributes: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let hidden      = FileAttributes(rawValue: 1 << 0)
    public static let readonly    = FileAttributes(rawValue: 1 << 1)
    public static let locked      = FileAttributes(rawValue: 1 << 2)
    public static let compressed  = FileAttributes(rawValue: 1 << 3)
    public static let sparse      = FileAttributes(rawValue: 1 << 4)
    public static let symlink     = FileAttributes(rawValue: 1 << 5)
    public static let offline     = FileAttributes(rawValue: 1 << 6) // iCloud dataless / cloud-only
    public static let hasXattr    = FileAttributes(rawValue: 1 << 7) // Extended attributes / resource fork
    public static let temporary   = FileAttributes(rawValue: 1 << 8)
    public static let system      = FileAttributes(rawValue: 1 << 9)
    public static let archive     = FileAttributes(rawValue: 1 << 10)
    public static let encrypted   = FileAttributes(rawValue: 1 << 11)
    public static let notIndexed  = FileAttributes(rawValue: 1 << 12)
}
