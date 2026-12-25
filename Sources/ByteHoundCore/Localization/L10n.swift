import Foundation

public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case system = "system"
    case english = "en"
    case czech = "cs"

    public var displayName: String {
        switch self {
        case .system: return L10n.tr("lang.system")
        case .english: return "English"
        case .czech: return "Čeština"
        }
    }
}

/// Centralized localization helper supporting dynamic language switching and .lproj bundles.
public final class L10n: @unchecked Sendable {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var _currentLanguage: AppLanguage = .system

    public static var currentLanguage: AppLanguage {
        get { lock.withLock { _currentLanguage } }
        set { lock.withLock { _currentLanguage = newValue } }
    }

    private static func activeBundle() -> Bundle {
        let lang = currentLanguage
        let preferredCode: String
        switch lang {
        case .english:
            preferredCode = "en"
        case .czech:
            preferredCode = "cs"
        case .system:
            let sys = Locale.preferredLanguages.first?.lowercased() ?? "en"
            if sys.hasPrefix("cs") || sys.hasPrefix("sk") {
                preferredCode = "cs"
            } else {
                preferredCode = "en"
            }
        }

        if let path = Bundle.module.path(forResource: preferredCode, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        if let path = Bundle.module.path(forResource: "en", ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return Bundle.module
    }

    public static func tr(_ key: String) -> String {
        let bundle = activeBundle()
        let value = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
        if value != key {
            return value
        }
        // Fallback to English if key missing in active locale
        if let enPath = Bundle.module.path(forResource: "en", ofType: "lproj"),
           let enBundle = Bundle(path: enPath) {
            return enBundle.localizedString(forKey: key, value: key, table: "Localizable")
        }
        return key
    }

    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, locale: activeLocale(), arguments: args)
    }

    public static func activeLocale() -> Locale {
        switch currentLanguage {
        case .english: return Locale(identifier: "en_US")
        case .czech: return Locale(identifier: "cs_CZ")
        case .system: return Locale.current
        }
    }

    /// SpaceSniffer-style compact byte size formatter (e.g. "4.2 GB", "128.5 MB", "812 KB").
    public static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = Double(bytes)
        var unitIndex = 0
        while value >= 1024.0 && unitIndex < units.count - 1 {
            value /= 1024.0
            unitIndex += 1
        }
        if value >= 100 {
            return String(format: "%.0f %@", value, units[unitIndex])
        } else if value >= 10 {
            return String(format: "%.1f %@", value, units[unitIndex])
        } else {
            return String(format: "%.2f %@", value, units[unitIndex])
        }
    }

    /// Human-readable relative age string (e.g. "2 years 3 months", "5 days").
    public static func formatAge(from timestamp: TimeInterval, now: TimeInterval = Date().timeIntervalSince1970) -> String {
        let delta = max(0, now - timestamp)
        let minutes = Int(delta / 60)
        let hours = Int(delta / 3600)
        let days = Int(delta / 86400)
        let years = days / 365
        let months = (days % 365) / 30

        if years > 0 {
            if months > 0 {
                return tr("age.years_months", years, months)
            }
            return tr("age.years", years)
        }
        if months > 0 {
            let remDays = days % 30
            if remDays > 0 {
                return tr("age.months_days", months, remDays)
            }
            return tr("age.months", months)
        }
        if days > 0 {
            return tr("age.days", days)
        }
        if hours > 0 {
            return tr("age.hours", hours)
        }
        if minutes > 0 {
            return tr("age.minutes", minutes)
        }
        return tr("age.seconds", Int(delta))
    }

    public static func formatDate(_ timestamp: TimeInterval) -> String {
        guard timestamp > 0 else { return "-" }
        let df = DateFormatter()
        df.locale = activeLocale()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df.string(from: Date(timeIntervalSince1970: timestamp))
    }

    public static func formatDateOnly(_ timestamp: TimeInterval) -> String {
        guard timestamp > 0 else { return "-" }
        let df = DateFormatter()
        df.locale = activeLocale()
        df.dateStyle = .short
        df.timeStyle = .none
        return df.string(from: Date(timeIntervalSince1970: timestamp))
    }

    public static func formatTimeOnly(_ timestamp: TimeInterval) -> String {
        guard timestamp > 0 else { return "-" }
        let df = DateFormatter()
        df.locale = activeLocale()
        df.dateStyle = .none
        df.timeStyle = .medium
        return df.string(from: Date(timeIntervalSince1970: timestamp))
    }
}
