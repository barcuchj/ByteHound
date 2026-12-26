import Foundation

public enum PathSafetyLevel: Sendable {
    case safeToClean     // 🟢 Temp/cache/build artifacts
    case reviewFirst     // 🟡 User/app data, sessions, or backups — review before removing
    case systemProtected // 🔴 macOS system area — do not delete manually
}

/// Curated, official CLI command associated with a recognized macOS path or storage category.
public struct PathCleanupCommand: Identifiable, Hashable, Sendable {
    public var id: String { command }
    public let title: String
    public let command: String
    public let requiresSudo: Bool
    public let isReadOnly: Bool

    public init(
        title: String,
        command: String,
        requiresSudo: Bool = false,
        isReadOnly: Bool = false
    ) {
        self.title = title
        self.command = command
        self.requiresSudo = requiresSudo
        self.isReadOnly = isReadOnly
    }
}

public struct PathAdvice: Sendable {
    public let safety: PathSafetyLevel
    public let summary: String
    public let cleanupCommands: [PathCleanupCommand]
    public let systemSettingsURL: String?

    public init(
        safety: PathSafetyLevel,
        summary: String,
        cleanupCommands: [PathCleanupCommand] = [],
        systemSettingsURL: String? = nil
    ) {
        self.safety = safety
        self.summary = summary
        self.cleanupCommands = cleanupCommands
        self.systemSettingsURL = systemSettingsURL
    }
}

/// Built-in macOS storage advisor + official cleanup command catalog + privacy-preserving Google Search builder.
/// Covers 4 major real-world categories:
/// 1. macOS System & APFS (Time Machine snapshots, CoreSimulator, DerivedData, mediaanalysisd, Messages, Podcasts)
/// 2. AI Coding Agents & Local LLMs (Codex, Antigravity, Claude Code, Cursor, Windsurf, VS Code, Ollama, Hugging Face)
/// 3. Developer Toolchains (Docker, Homebrew, npm/pnpm/yarn/bun, pip/uv/conda/poetry, Go, Gradle, Playwright, CocoaPods, RubyGems)
/// 4. Everyday Mac Apps (Adobe Media Cache, Telegram, Spotify, Steam, iOS Backups, Cloud Drive)
public enum KnownPathAdvisor {
    public static let storageSettingsURL = "x-apple.systempreferences:com.apple.settings.Storage"

    /// Curated advice & official `tmutil` commands for macOS "Unknown / Unscanned Space" (usually APFS local snapshots).
    public static func adviceForUnknownSpace() -> PathAdvice {
        PathAdvice(
            safety: .reviewFirst,
            summary: L10n.tr("advisor.unknown_space"),
            cleanupCommands: [
                PathCleanupCommand(
                    title: L10n.tr("cmd.tmutil_list"),
                    command: "tmutil listlocalsnapshots /",
                    requiresSudo: false,
                    isReadOnly: true
                ),
                PathCleanupCommand(
                    title: L10n.tr("cmd.tmutil_thin"),
                    command: "sudo tmutil thinlocalsnapshots / 999999999999999 4",
                    requiresSudo: true,
                    isReadOnly: false
                )
            ],
            systemSettingsURL: storageSettingsURL
        )
    }

    /// Returns a built-in localized explanation + official cleanup commands for well-known macOS paths.
    /// Specific rules are evaluated before generic `/Library/Caches` or `/Library/Application Support`.
    public static func advice(forPath rawPath: String) -> PathAdvice? {
        let lower = rawPath.lowercased()

        // MARK: 1. Specific macOS / Apple / Xcode Hogs

        if lower.contains("com.google.chrome.code_sign_clone") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.chrome_codesign"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.chrome_codesign"),
                        command: "rm -rf /private/var/folders/*/*/*/com.google.Chrome.code_sign_clone/*"
                    )
                ]
            )
        }

        if lower.contains("/coresimulator/devices")
            || lower.contains("/coresimulator/caches")
            || lower.contains("com_apple_mobileasset_iossimulatorruntime") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.coresimulator"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.simctl_delete_unavailable"),
                        command: "xcrun simctl delete unavailable"
                    ),
                    PathCleanupCommand(
                        title: L10n.tr("cmd.simctl_erase_all"),
                        command: "xcrun simctl erase all"
                    ),
                    PathCleanupCommand(
                        title: L10n.tr("cmd.simctl_runtime_list"),
                        command: "xcrun simctl runtime list",
                        isReadOnly: true
                    )
                ],
                systemSettingsURL: storageSettingsURL
            )
        }

        if lower.contains("/xcode/deriveddata") || lower.hasSuffix("/deriveddata") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.xcode_deriveddata"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.xcode_deriveddata"),
                        command: "rm -rf ~/Library/Developer/Xcode/DerivedData/*"
                    )
                ]
            )
        }

        if lower.contains("/xcode/ios devicesupport") || lower.contains("/xcode/watchos devicesupport") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.xcode_devicesupport"),
                systemSettingsURL: storageSettingsURL
            )
        }

        if lower.contains("com.apple.mediaanalysisd") || lower.contains("e5bundlecache") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.mediaanalysisd"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.mediaanalysisd"),
                        command: "rm -rf ~/Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches/com.apple.mediaanalysisd/*"
                    )
                ]
            )
        }

        if lower.contains("/library/messages/attachments") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.messages_attachments"),
                systemSettingsURL: storageSettingsURL
            )
        }

        if lower.contains("/containers/com.apple.podcasts") || lower.contains("/containers/podcasts") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.podcasts")
            )
        }

        // MARK: 2. AI Coding Agents & Local LLMs

        // Codex (~/.codex & Application Support/Codex)
        if lower.contains("/.codex/tmp") || lower.hasSuffix("/.codex/tmp") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.codex_tmp"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.codex_tmp"),
                        command: "rm -rf ~/.codex/tmp/*"
                    )
                ]
            )
        }
        if lower.contains("/.codex/worktrees") || lower.hasSuffix("/.codex/worktrees") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.codex_worktrees"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.codex_worktrees_list"),
                        command: "du -sh ~/.codex/worktrees/* 2>/dev/null | sort -hr",
                        isReadOnly: true
                    )
                ]
            )
        }
        if lower.contains("/.codex/sessions") || lower.contains("/.codex/archived_sessions") || lower.contains("/.codex/thread_history") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.codex_sessions")
            )
        }
        if lower.contains("/application support/codex/crashpad") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.codex_crashpad"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.codex_crashpad"),
                        command: "rm -rf ~/Library/Application\\ Support/Codex/Crashpad/*"
                    )
                ]
            )
        }

        // Antigravity
        if lower.contains("antigravity-browser-profile/optguideondevicemodel") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.antigravity_model"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.antigravity_model"),
                        command: "rm -rf ~/.gemini/antigravity-browser-profile/OptGuideOnDeviceModel"
                    )
                ]
            )
        }
        if lower.contains("/application support/antigravity/cache")
            || lower.contains("/application support/antigravity/code cache")
            || lower.contains("/application support/antigravity/cacheddata")
            || lower.contains("/application support/antigravity/gpucache")
            || lower.contains("/application support/antigravity/partitions") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.electron_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.antigravity_cache"),
                        command: "rm -rf ~/Library/Application\\ Support/Antigravity/Cache/* ~/Library/Application\\ Support/Antigravity/Code\\ Cache/*"
                    )
                ]
            )
        }
        if lower.contains("/.gemini/antigravity/brain") || lower.contains("/.gemini/antigravity/conversations") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.antigravity_data")
            )
        }

        // Claude Code
        if lower.contains("/.claude/debug") || lower.contains("/.claude/shell-snapshots") || lower.contains("/caches/claude-cli-nodejs") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.claude_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.claude_cache"),
                        command: "rm -rf ~/.claude/debug ~/.claude/shell-snapshots/* ~/Library/Caches/claude-cli-nodejs/*"
                    )
                ]
            )
        }

        // Cursor / Windsurf / VS Code
        if lower.contains("/application support/cursor/snapshots") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.cursor_snapshots"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.cursor_snapshots"),
                        command: "rm -rf ~/Library/Application\\ Support/Cursor/snapshots/*"
                    )
                ]
            )
        }
        if lower.hasSuffix("state.vscdb.backup") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.vscdb_backup")
            )
        }
        if lower.hasSuffix("state.vscdb") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.vscdb")
            )
        }
        if let editorName = matchedElectronEditorCache(lower) {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.electron_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.editor_cache", editorName),
                        command: "rm -rf ~/Library/Application\\ Support/\(editorName)/CachedData/* ~/Library/Application\\ Support/\(editorName)/Cache/* ~/Library/Application\\ Support/\(editorName)/Code\\ Cache/*"
                    )
                ]
            )
        }

        // Local LLMs (Ollama, Hugging Face, LM Studio)
        if lower.contains("/.ollama") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.ollama"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.ollama_list"),
                        command: "ollama list",
                        isReadOnly: true
                    )
                ]
            )
        }
        if lower.contains("/.cache/huggingface") || lower.contains("/huggingface/hub") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.huggingface"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.huggingface_clean"),
                        command: "huggingface-cli delete-cache"
                    )
                ]
            )
        }
        if lower.contains("/.lmstudio") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.lmstudio")
            )
        }

        // MARK: 3. Developer Toolchains & Package Managers

        if lower.contains("docker.raw") || lower.contains("com.docker.docker") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.docker"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.docker_prune"),
                        command: "docker system prune"
                    ),
                    PathCleanupCommand(
                        title: L10n.tr("cmd.docker_builder_prune"),
                        command: "docker builder prune"
                    )
                ]
            )
        }

        if lower.contains("/caches/homebrew") || lower.contains("/opt/homebrew") || lower.contains("/usr/local/homebrew") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.homebrew"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.brew_cleanup"),
                        command: "brew cleanup --prune=all"
                    ),
                    PathCleanupCommand(
                        title: L10n.tr("cmd.brew_autoremove"),
                        command: "brew autoremove"
                    )
                ]
            )
        }

        if lower.contains("/.npm") || lower.hasSuffix("/.npm") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.npm_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.npm_cache"),
                        command: "npm cache clean --force"
                    )
                ]
            )
        }
        if lower.contains("/pnpm/store") || lower.contains("/.pnpm-store") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.pnpm_store"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.pnpm_prune"),
                        command: "pnpm store prune"
                    )
                ]
            )
        }
        if lower.contains("/caches/yarn") || lower.contains("/yarn/cache") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.yarn_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.yarn_clean"),
                        command: "yarn cache clean"
                    )
                ]
            )
        }
        if lower.contains("/.bun/install/cache") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.bun_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.bun_clean"),
                        command: "bun pm cache rm"
                    )
                ]
            )
        }
        if lower.contains("/node_modules") || lower.hasSuffix("/node_modules") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.node_modules"))
        }

        if lower.contains("/caches/pip") || lower.contains("/.cache/pip") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.pip_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.pip_purge"),
                        command: "python3 -m pip cache purge"
                    )
                ]
            )
        }
        if lower.contains("/caches/uv") || lower.contains("/.cache/uv") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.uv_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.uv_clean"),
                        command: "uv cache clean"
                    )
                ]
            )
        }
        if lower.contains("/pypoetry/cache") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.poetry_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.poetry_list"),
                        command: "poetry cache list",
                        isReadOnly: true
                    )
                ]
            )
        }
        if lower.contains("/conda/pkgs") || lower.contains("miniconda") || lower.contains("anaconda") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.conda"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.conda_clean"),
                        command: "conda clean --all"
                    )
                ]
            )
        }

        if lower.contains("/go/pkg/mod") || lower.contains("/caches/go-build") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.go_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.go_clean"),
                        command: "go clean -cache -modcache"
                    )
                ]
            )
        }
        if lower.contains("/.gradle/caches") || lower.hasSuffix("/.gradle/caches") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.gradle_cache"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.gradle_clean"),
                        command: "rm -rf ~/.gradle/caches/"
                    )
                ]
            )
        }
        if lower.contains("ms-playwright") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.playwright"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.playwright_cache"),
                        command: "npx playwright clear-cache"
                    ),
                    PathCleanupCommand(
                        title: L10n.tr("cmd.playwright_uninstall"),
                        command: "npx playwright uninstall"
                    )
                ]
            )
        }
        if lower.contains("/caches/cocoapods") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.cocoapods"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.pod_clean"),
                        command: "pod cache clean --all"
                    )
                ]
            )
        }
        if lower.contains("/.gem/") || lower.hasSuffix("/.gem") {
            return PathAdvice(
                safety: .safeToClean,
                summary: L10n.tr("advisor.rubygems"),
                cleanupCommands: [
                    PathCleanupCommand(
                        title: L10n.tr("cmd.gem_cleanup"),
                        command: "gem cleanup"
                    )
                ]
            )
        }

        // MARK: 4. Everyday Mac Apps (Safe In-App Tips)

        if lower.contains("/caches/adobe") || lower.contains("media cache files") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.adobe_cache"))
        }
        if lower.contains("ru.keepcoder.telegram") || lower.contains("telegram desktop") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.telegram"))
        }
        if lower.contains("/spotify/storage") || lower.contains("/spotify/persistentcache") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.spotify"))
        }
        if lower.contains("/steam/steamapps") {
            return PathAdvice(safety: .reviewFirst, summary: L10n.tr("advisor.steam"))
        }

        // MARK: 5. Generic macOS Directories

        if lower.contains("/library/caches") || lower.hasSuffix("/caches") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.caches"))
        }
        if lower.contains("/private/var/folders") || lower.contains("/var/folders") {
            return PathAdvice(safety: .safeToClean, summary: L10n.tr("advisor.var_folders"))
        }
        if lower.contains("/mobilesync/backup") {
            return PathAdvice(
                safety: .reviewFirst,
                summary: L10n.tr("advisor.ios_backup"),
                systemSettingsURL: storageSettingsURL
            )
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

    private static func matchedElectronEditorCache(_ lowerPath: String) -> String? {
        let editors = [("cursor", "Cursor"), ("code", "Code"), ("windsurf", "Windsurf")]
        for (needle, display) in editors {
            let base = "/application support/\(needle)/"
            if lowerPath.contains(base + "cacheddata")
                || lowerPath.contains(base + "cache")
                || lowerPath.contains(base + "code cache")
                || lowerPath.contains(base + "gpucache") {
                return display
            }
        }
        return nil
    }

    /// Strips personal macOS username (`/Users/Joe/...` -> `~/...`) and random `/var/folders/xx/hash/` tokens
    /// so Google returns accurate answers without exposing private local identifiers.
    public static func sanitizedQuery(forPath rawPath: String, name: String) -> String {
        var cleaned = rawPath

        if let regex = try? NSRegularExpression(pattern: "^/Users/[^/]+", options: []) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "~")
        }

        if let regex = try? NSRegularExpression(pattern: "^(?:/private)?/var/folders/[^/]+/[^/]+/[A-Za-z0-9]+/", options: []) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "/var/folders/ ")
        }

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
