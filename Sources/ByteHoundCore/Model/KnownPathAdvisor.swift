import Foundation

public enum PathSafetyLevel: Sendable {
    case safeToClean   // 🟢 Temp/cache/build artifacts
    case reviewFirst   // 🟡 User/app data or backups — review before removing
    case systemProtected // 🔴 macOS system area — do not delete manually
}

public struct PathAdvice: Sendable {
    public let safety: PathSafetyLevel
    public let summary: String
}

/// Built-in macOS storage advisor + privacy-preserving Google Search URL builder.
/// Helps non-technical users immediately understand mysterious folders (like Chrome's
/// `code_sign_clone`, Xcode `DerivedData`, `/private/var/folders`, etc.) and search safely
/// without leaking their personal macOS username or random system hashes.
public enum KnownPathAdvisor {
    /// Returns a built-in localized 1-line explanation for well-known macOS paths, if matched.
    public static func advice(forPath rawPath: String) -> PathAdvice? {
        let lower = rawPath.lowercased()

        // Specific notorious macOS space hogs first
        if lower.contains("com.google.chrome.code_sign_clone") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.chrome_codesign"))
        }
        if lower.contains("/xcode/deriveddata") || lower.hasSuffix("/deriveddata") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.xcode_deriveddata"))
        }
        if lower.contains("/coresimulator/devices") || lower.contains("/coresimulator/caches") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.coresimulator"))
        }
        if lower.contains("/xcode/ios devicesupport") || lower.contains("/xcode/watchos devicesupport") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.xcode_devicesupport"))
        }
        if lower.contains("/node_modules") || lower.hasSuffix("/node_modules") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.node_modules"))
        }
        if lower.contains("/library/caches") || lower.hasSuffix("/caches") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.caches"))
        }
        if lower.contains("/private/var/folders") || lower.contains("/var/folders") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.var_folders"))
        }
        if lower.contains("docker.raw") || lower.contains("com.docker.docker") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.docker"))
        }
        if lower.contains("/mobilesync/backup") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.ios_backup"))
        }
        if lower.contains("/library/cloudstorage") || lower.contains("/library/mobile documents") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.cloud_storage"))
        }
        if lower.contains("/.trash") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.trash"))
        }
        if lower.hasPrefix("/system") || lower.hasPrefix("/usr") || lower.hasPrefix("/bin") || lower.hasPrefix("/sbin") {
            return PathAdvice(safety: .systemProtected, summary: L10n.tr("advisor.system"))
        }
        if lower.contains("/library/application support") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.app_support"))
        }
        return nil
    }

    /// Strips personal macOS username (`/Users/Joe/...` -> `~/...`) and random `/var/folders/xx/hash/` tokens
    /// so Google returns accurate answers without exposing private local identifiers.
    public static func sanitizedQuery(forPath rawPath: String, name: String) -> String {
        var cleaned = rawPath

        // 1. Replace `/Users/<username>` with `~`
        if let regex = try? NSRegularExpression(pattern: "^/Users/[^/]+", options: []) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "~")
        }

        // 2. Collapse `/private/var/folders/<2chars>/<randomhash>/<T|C|X>/` -> `/var/folders/`
        if let regex = try? NSRegularExpression(pattern: "^(?:/private)?/var/folders/[^/]+/[^/]+/[A-Za-z0-9]+/", options: []) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "/var/folders/ ")
        }

        // Prefer focused query around the folder/file name + parent context when deep
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty && (trimmedName.contains(".") || cleaned.count > 75) {
            return "macOS \"\(trimmedName)\" safe to delete"
        }
        return "macOS \"\(cleaned)\" safe to delete"
    }

    /// Builds a ready-to-open Google Search URL for explaining an item.
    public static func googleSearchURL(forPath rawPath: String, name: String) -> URL? {
        let query = sanitizedQuery(forPath: rawPath, name: name)
        var comps = URLComponents(string: "https://www.google.com/search")
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        return comps?.url
    }
}
