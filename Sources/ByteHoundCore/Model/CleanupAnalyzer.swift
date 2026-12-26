import Foundation
import Darwin

public enum CleanupCategory: String, CaseIterable, Sendable {
    case macos
    case aiAgents
    case devTools
    case apps
}

/// A matched folder/file location discovered inside `DiskTree` for a `CleanupRuleReport`.
public struct CleanupMatchedPath: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let nodeId: NodeID
    public let path: String
    public let sizeBytes: UInt64

    public init(nodeId: NodeID, path: String, sizeBytes: UInt64) {
        self.nodeId = nodeId
        self.path = path
        self.sizeBytes = sizeBytes
    }
}

/// One curated cleanup rule evaluated against the current scanned `DiskTree`.
public struct CleanupRuleReport: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let category: CleanupCategory
    public let safety: PathSafetyLevel
    public let summary: String
    public let commands: [PathCleanupCommand]
    public let systemSettingsURL: String?
    public let estimatedBytes: UInt64
    public let matchedPaths: [CleanupMatchedPath]
    public let isUnknownSpaceRule: Bool

    /// True when this rule matched > 0 B in the current view and cleaning it can reclaim space.
    public var hasReclaimableSpace: Bool {
        estimatedBytes > 0
    }

    /// True when this rule has at least one CLI command or macOS Settings deep-link to invoke.
    public var hasCallableAction: Bool {
        !commands.isEmpty || systemSettingsURL != nil
    }

    public init(
        id: String,
        title: String,
        category: CleanupCategory,
        safety: PathSafetyLevel,
        summary: String,
        commands: [PathCleanupCommand],
        systemSettingsURL: String?,
        estimatedBytes: UInt64,
        matchedPaths: [CleanupMatchedPath],
        isUnknownSpaceRule: Bool = false
    ) {
        self.id = id
        self.title = title
        self.category = category
        self.safety = safety
        self.summary = summary
        self.commands = commands
        self.systemSettingsURL = systemSettingsURL
        self.estimatedBytes = estimatedBytes
        self.matchedPaths = matchedPaths
        self.isUnknownSpaceRule = isUnknownSpaceRule
    }
}

/// Full zero-I/O Smart Cleanup analysis snapshot over the in-memory `DiskTree`.
public struct CleanupAnalysisResult: Sendable {
    public let rootPath: String
    public let items: [CleanupRuleReport]
    public let safeReclaimableBytes: UInt64
    public let reviewReclaimableBytes: UInt64
    public let elapsedSeconds: TimeInterval

    public var totalReclaimableBytes: UInt64 {
        safeReclaimableBytes &+ reviewReclaimableBytes
    }

    public var actionableItems: [CleanupRuleReport] {
        items.filter { $0.hasReclaimableSpace }
    }

    public var inactiveItems: [CleanupRuleReport] {
        items.filter { !$0.hasReclaimableSpace }
    }

    public init(
        rootPath: String,
        items: [CleanupRuleReport],
        safeReclaimableBytes: UInt64,
        reviewReclaimableBytes: UInt64,
        elapsedSeconds: TimeInterval
    ) {
        self.rootPath = rootPath
        self.items = items
        self.safeReclaimableBytes = safeReclaimableBytes
        self.reviewReclaimableBytes = reviewReclaimableBytes
        self.elapsedSeconds = elapsedSeconds
    }
}

/// Zero-I/O analyzer that evaluates all curated macOS, Dev, AI Agent, and App cleanup rules directly
/// against `DiskTree`'s in-memory flat arena without double-counting nested matched folders.
public enum CleanupAnalyzer {
    private struct RuleSpec {
        let id: String
        let titleKey: String
        let category: CleanupCategory
        let safety: PathSafetyLevel
        let summaryKey: String
        let commands: [PathCleanupCommand]
        let systemSettingsURL: String?
        let isUnknownSpace: Bool
        let matchFileNames: Bool
        let matcher: (String, Bool) -> Bool
    }

    private static func buildCatalog() -> [RuleSpec] {
        let settings = KnownPathAdvisor.storageSettingsURL
        return [
            // MARK: macOS & System
            RuleSpec(
                id: "unknown_snapshots",
                titleKey: "cleanup.rule.unknown_snapshots",
                category: .macos,
                safety: .reviewFirst,
                summaryKey: "advisor.unknown_space",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.tmutil_list"), command: "tmutil listlocalsnapshots /", isReadOnly: true),
                    PathCleanupCommand(title: L10n.tr("cmd.tmutil_thin"), command: "sudo tmutil thinlocalsnapshots / 999999999999999 4", requiresSudo: true)
                ],
                systemSettingsURL: settings,
                isUnknownSpace: true,
                matchFileNames: false,
                matcher: { _, _ in false }
            ),
            RuleSpec(
                id: "chrome_codesign",
                titleKey: "cleanup.rule.chrome_codesign",
                category: .macos,
                safety: .safeToClean,
                summaryKey: "advisor.chrome_codesign",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.chrome_codesign"), command: "rm -rf /private/var/folders/*/*/*/com.google.Chrome.code_sign_clone/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/com.google.chrome.code_sign_clone") }
            ),
            RuleSpec(
                id: "mediaanalysisd",
                titleKey: "cleanup.rule.mediaanalysisd",
                category: .macos,
                safety: .safeToClean,
                summaryKey: "advisor.mediaanalysisd",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.mediaanalysisd"), command: "rm -rf ~/Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches/com.apple.mediaanalysisd/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/caches/com.apple.mediaanalysisd") || lower.hasSuffix("/e5bundlecache"))
                }
            ),
            RuleSpec(
                id: "messages_attachments",
                titleKey: "cleanup.rule.messages_attachments",
                category: .macos,
                safety: .reviewFirst,
                summaryKey: "advisor.messages_attachments",
                commands: [],
                systemSettingsURL: settings,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/library/messages/attachments") }
            ),
            RuleSpec(
                id: "ios_backups",
                titleKey: "cleanup.rule.ios_backups",
                category: .macos,
                safety: .reviewFirst,
                summaryKey: "advisor.ios_backup",
                commands: [],
                systemSettingsURL: settings,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/mobilesync/backup") }
            ),
            RuleSpec(
                id: "trash",
                titleKey: "cleanup.rule.trash",
                category: .macos,
                safety: .safeToClean,
                summaryKey: "advisor.trash",
                commands: [],
                systemSettingsURL: settings,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.trash") }
            ),

            // MARK: AI Coding Agents & Local LLMs
            RuleSpec(
                id: "codex_tmp",
                titleKey: "cleanup.rule.codex_tmp",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.codex_tmp",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.codex_tmp"), command: "rm -rf ~/.codex/tmp/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.codex/tmp") }
            ),
            RuleSpec(
                id: "codex_worktrees",
                titleKey: "cleanup.rule.codex_worktrees",
                category: .aiAgents,
                safety: .reviewFirst,
                summaryKey: "advisor.codex_worktrees",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.codex_worktrees_list"), command: "du -sh ~/.codex/worktrees/* 2>/dev/null | sort -hr", isReadOnly: true)
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.codex/worktrees") }
            ),
            RuleSpec(
                id: "codex_crashpad",
                titleKey: "cleanup.rule.codex_crashpad",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.codex_crashpad",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.codex_crashpad"), command: "rm -rf ~/Library/Application\\ Support/Codex/Crashpad/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/application support/codex/crashpad") }
            ),
            RuleSpec(
                id: "antigravity_model",
                titleKey: "cleanup.rule.antigravity_model",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.antigravity_model",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.antigravity_model"), command: "rm -rf ~/.gemini/antigravity-browser-profile/OptGuideOnDeviceModel")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/antigravity-browser-profile/optguideondevicemodel") }
            ),
            RuleSpec(
                id: "antigravity_cache",
                titleKey: "cleanup.rule.antigravity_cache",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.electron_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.antigravity_cache"), command: "rm -rf ~/Library/Application\\ Support/Antigravity/Cache/* ~/Library/Application\\ Support/Antigravity/Code\\ Cache/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/application support/antigravity/cache")
                        || lower.hasSuffix("/application support/antigravity/code cache")
                        || lower.hasSuffix("/application support/antigravity/cacheddata")
                        || lower.hasSuffix("/application support/antigravity/gpucache"))
                }
            ),
            RuleSpec(
                id: "claude_cache",
                titleKey: "cleanup.rule.claude_cache",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.claude_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.claude_cache"), command: "rm -rf ~/.claude/debug ~/.claude/shell-snapshots/* ~/Library/Caches/claude-cli-nodejs/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/.claude/debug")
                        || lower.hasSuffix("/.claude/shell-snapshots")
                        || lower.hasSuffix("/caches/claude-cli-nodejs"))
                }
            ),
            RuleSpec(
                id: "cursor_snapshots",
                titleKey: "cleanup.rule.cursor_snapshots",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.cursor_snapshots",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.cursor_snapshots"), command: "rm -rf ~/Library/Application\\ Support/Cursor/snapshots/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/application support/cursor/snapshots") }
            ),
            RuleSpec(
                id: "cursor_cache",
                titleKey: "cleanup.rule.cursor_cache",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.electron_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.editor_cache", "Cursor"), command: "rm -rf ~/Library/Application\\ Support/Cursor/CachedData/* ~/Library/Application\\ Support/Cursor/Cache/* ~/Library/Application\\ Support/Cursor/Code\\ Cache/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/application support/cursor/cache")
                        || lower.hasSuffix("/application support/cursor/code cache")
                        || lower.hasSuffix("/application support/cursor/cacheddata")
                        || lower.hasSuffix("/application support/cursor/gpucache"))
                }
            ),
            RuleSpec(
                id: "vscode_cache",
                titleKey: "cleanup.rule.vscode_cache",
                category: .aiAgents,
                safety: .safeToClean,
                summaryKey: "advisor.electron_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.editor_cache", "Code"), command: "rm -rf ~/Library/Application\\ Support/Code/CachedData/* ~/Library/Application\\ Support/Code/Cache/* ~/Library/Application\\ Support/Code/Code\\ Cache/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/application support/code/cache")
                        || lower.hasSuffix("/application support/code/code cache")
                        || lower.hasSuffix("/application support/code/cacheddata")
                        || lower.hasSuffix("/application support/code/gpucache"))
                }
            ),
            RuleSpec(
                id: "ollama_models",
                titleKey: "cleanup.rule.ollama_models",
                category: .aiAgents,
                safety: .reviewFirst,
                summaryKey: "advisor.ollama",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.ollama_list"), command: "ollama list", isReadOnly: true)
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.ollama") }
            ),
            RuleSpec(
                id: "huggingface_cache",
                titleKey: "cleanup.rule.huggingface_cache",
                category: .aiAgents,
                safety: .reviewFirst,
                summaryKey: "advisor.huggingface",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.huggingface_clean"), command: "huggingface-cli delete-cache")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/.cache/huggingface") || lower.hasSuffix("/huggingface/hub")) }
            ),
            RuleSpec(
                id: "lmstudio_models",
                titleKey: "cleanup.rule.lmstudio_models",
                category: .aiAgents,
                safety: .reviewFirst,
                summaryKey: "advisor.lmstudio",
                commands: [],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.lmstudio") }
            ),

            // MARK: Developer Toolchains & Xcode
            RuleSpec(
                id: "coresimulator",
                titleKey: "cleanup.rule.coresimulator",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.coresimulator",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.simctl_delete_unavailable"), command: "xcrun simctl delete unavailable"),
                    PathCleanupCommand(title: L10n.tr("cmd.simctl_erase_all"), command: "xcrun simctl erase all"),
                    PathCleanupCommand(title: L10n.tr("cmd.simctl_runtime_list"), command: "xcrun simctl runtime list", isReadOnly: true)
                ],
                systemSettingsURL: settings,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/coresimulator/devices") || lower.hasSuffix("/coresimulator/caches"))
                }
            ),
            RuleSpec(
                id: "xcode_deriveddata",
                titleKey: "cleanup.rule.xcode_deriveddata",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.xcode_deriveddata",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.xcode_deriveddata"), command: "rm -rf ~/Library/Developer/Xcode/DerivedData/*")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/xcode/deriveddata") }
            ),
            RuleSpec(
                id: "xcode_devicesupport",
                titleKey: "cleanup.rule.xcode_devicesupport",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.xcode_devicesupport",
                commands: [],
                systemSettingsURL: settings,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in
                    isDir && (lower.hasSuffix("/xcode/ios devicesupport") || lower.hasSuffix("/xcode/watchos devicesupport"))
                }
            ),
            RuleSpec(
                id: "docker",
                titleKey: "cleanup.rule.docker",
                category: .devTools,
                safety: .reviewFirst,
                summaryKey: "advisor.docker",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.docker_prune"), command: "docker system prune"),
                    PathCleanupCommand(title: L10n.tr("cmd.docker_builder_prune"), command: "docker builder prune")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: true,
                matcher: { lower, isDir in
                    (!isDir && lower.hasSuffix("/docker.raw")) || (isDir && lower.hasSuffix("/containers/com.docker.docker"))
                }
            ),
            RuleSpec(
                id: "homebrew",
                titleKey: "cleanup.rule.homebrew",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.homebrew",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.brew_cleanup"), command: "brew cleanup --prune=all"),
                    PathCleanupCommand(title: L10n.tr("cmd.brew_autoremove"), command: "brew autoremove")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/caches/homebrew") }
            ),
            RuleSpec(
                id: "npm_cache",
                titleKey: "cleanup.rule.npm_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.npm_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.npm_cache"), command: "npm cache clean --force")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.npm") }
            ),
            RuleSpec(
                id: "pnpm_store",
                titleKey: "cleanup.rule.pnpm_store",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.pnpm_store",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.pnpm_prune"), command: "pnpm store prune")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/pnpm/store") || lower.hasSuffix("/.pnpm-store")) }
            ),
            RuleSpec(
                id: "yarn_cache",
                titleKey: "cleanup.rule.yarn_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.yarn_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.yarn_clean"), command: "yarn cache clean")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/caches/yarn") || lower.hasSuffix("/yarn/cache")) }
            ),
            RuleSpec(
                id: "bun_cache",
                titleKey: "cleanup.rule.bun_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.bun_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.bun_clean"), command: "bun pm cache rm")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.bun/install/cache") }
            ),
            RuleSpec(
                id: "pip_cache",
                titleKey: "cleanup.rule.pip_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.pip_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.pip_purge"), command: "python3 -m pip cache purge")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/caches/pip") || lower.hasSuffix("/.cache/pip")) }
            ),
            RuleSpec(
                id: "uv_cache",
                titleKey: "cleanup.rule.uv_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.uv_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.uv_clean"), command: "uv cache clean")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/caches/uv") || lower.hasSuffix("/.cache/uv")) }
            ),
            RuleSpec(
                id: "poetry_cache",
                titleKey: "cleanup.rule.poetry_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.poetry_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.poetry_list"), command: "poetry cache list", isReadOnly: true)
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/pypoetry/cache") }
            ),
            RuleSpec(
                id: "conda_pkgs",
                titleKey: "cleanup.rule.conda_pkgs",
                category: .devTools,
                safety: .reviewFirst,
                summaryKey: "advisor.conda",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.conda_clean"), command: "conda clean --all")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/pkgs") && (lower.contains("conda") || lower.contains("mamba")) }
            ),
            RuleSpec(
                id: "go_cache",
                titleKey: "cleanup.rule.go_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.go_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.go_clean"), command: "go clean -cache -modcache")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/go/pkg/mod") || lower.hasSuffix("/caches/go-build")) }
            ),
            RuleSpec(
                id: "gradle_cache",
                titleKey: "cleanup.rule.gradle_cache",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.gradle_cache",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.gradle_clean"), command: "rm -rf ~/.gradle/caches/")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.gradle/caches") }
            ),
            RuleSpec(
                id: "playwright",
                titleKey: "cleanup.rule.playwright",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.playwright",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.playwright_cache"), command: "npx playwright clear-cache"),
                    PathCleanupCommand(title: L10n.tr("cmd.playwright_uninstall"), command: "npx playwright uninstall")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/ms-playwright") }
            ),
            RuleSpec(
                id: "cocoapods",
                titleKey: "cleanup.rule.cocoapods",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.cocoapods",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.pod_clean"), command: "pod cache clean --all")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/caches/cocoapods") }
            ),
            RuleSpec(
                id: "rubygems",
                titleKey: "cleanup.rule.rubygems",
                category: .devTools,
                safety: .safeToClean,
                summaryKey: "advisor.rubygems",
                commands: [
                    PathCleanupCommand(title: L10n.tr("cmd.gem_cleanup"), command: "gem cleanup")
                ],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && lower.hasSuffix("/.gem") }
            ),

            // MARK: Everyday Mac Apps
            RuleSpec(
                id: "adobe_cache",
                titleKey: "cleanup.rule.adobe_cache",
                category: .apps,
                safety: .safeToClean,
                summaryKey: "advisor.adobe_cache",
                commands: [],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/caches/adobe") || lower.hasSuffix("/media cache files")) }
            ),
            RuleSpec(
                id: "telegram_cache",
                titleKey: "cleanup.rule.telegram_cache",
                category: .apps,
                safety: .reviewFirst,
                summaryKey: "advisor.telegram",
                commands: [],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/ru.keepcoder.telegram") || lower.hasSuffix("/telegram desktop")) }
            ),
            RuleSpec(
                id: "spotify_cache",
                titleKey: "cleanup.rule.spotify_cache",
                category: .apps,
                safety: .reviewFirst,
                summaryKey: "advisor.spotify",
                commands: [],
                systemSettingsURL: nil,
                isUnknownSpace: false,
                matchFileNames: false,
                matcher: { lower, isDir in isDir && (lower.hasSuffix("/spotify/storage") || lower.hasSuffix("/spotify/persistentcache")) }
            )
        ]
    }

    /// Evaluates the full Smart Cleanup catalog against the current `DiskTree` in RAM (0 disk I/O).
    public static func analyze(
        tree: DiskTree,
        focusNodeId: NodeID = DiskTree.rootId,
        useDiskSize: Bool = true
    ) -> CleanupAnalysisResult {
        let start = CFAbsoluteTimeGetCurrent()
        let catalog = buildCatalog()

        // Pre-index non-unknown rules; also fast-check which leaf names can match so we skip 99% of fullPath constructions!
        let dirCandidateNames: Set<String> = [
            "com.google.chrome.code_sign_clone",
            "com.apple.mediaanalysisd", "e5bundlecache",
            "attachments", "backup", ".trash",
            "tmp", "worktrees", "crashpad",
            "optguideondevicemodel", "cache", "code cache", "cacheddata", "gpucache",
            "debug", "shell-snapshots", "claude-cli-nodejs", "snapshots",
            ".ollama", "huggingface", "hub", ".lmstudio",
            "devices", "caches", "deriveddata", "ios devicesupport", "watchos devicesupport",
            "com.docker.docker", "homebrew", ".npm", "store", ".pnpm-store", "yarn",
            "pip", "uv", "pkgs", "mod", "go-build", "ms-playwright", "cocoapods", ".gem",
            "adobe", "media cache files", "ru.keepcoder.telegram", "telegram desktop",
            "storage", "persistentcache"
        ]
        let fileCandidateNames: Set<String> = ["docker.raw"]

        var matchesByRule: [String: [CleanupMatchedPath]] = [:]
        var unknownBytes: UInt64 = 0
        var rootPath = ""

        tree.withReadLock {
            let resolvedFocus = tree.isValidUnlocked(focusNodeId) ? focusNodeId : DiskTree.rootId
            rootPath = tree.fullPathUnlocked(of: resolvedFocus)

            if resolvedFocus == DiskTree.rootId && tree.isVolumeRoot {
                unknownBytes = tree.unknownSpaceBytes
            }

            // DFS traversal carrying inherited matched-rule IDs so nested subtrees are never double-counted!
            var stack: [(nodeId: NodeID, claimedByRule: Bool)] = [(resolvedFocus, false)]

            while let (nid, alreadyClaimed) = stack.popLast() {
                let rec = tree.nodes[Int(nid)]
                if rec.isDeleted { continue }
                let size = useDiskSize ? rec.diskSize : rec.logicalSize
                if size == 0 { continue }

                var claimedNow = alreadyClaimed
                let lowerName = tree.nameUnlocked(of: nid).lowercased()

                if !alreadyClaimed {
                    let isDir = rec.isDirectory
                    let couldMatch = isDir ? dirCandidateNames.contains(lowerName) : fileCandidateNames.contains(lowerName)
                    if couldMatch {
                        let fullPath = tree.fullPathUnlocked(of: nid)
                        let lowerPath = fullPath.lowercased()
                        for spec in catalog where !spec.isUnknownSpace {
                            if !isDir && !spec.matchFileNames { continue }
                            if spec.matcher(lowerPath, isDir) {
                                matchesByRule[spec.id, default: []].append(
                                    CleanupMatchedPath(nodeId: nid, path: fullPath, sizeBytes: size)
                                )
                                claimedNow = true
                                break
                            }
                        }
                    }
                }

                if rec.isDirectory && !claimedNow {
                    var ch = rec.firstChild
                    while ch != .invalid {
                        stack.append((ch, false))
                        ch = tree.nodes[Int(ch)].nextSibling
                    }
                }
            }
        }

        // Build reports for ALL catalog rules (both matched > 0 B and grayed 0 B rules!)
        var reports: [CleanupRuleReport] = []
        reports.reserveCapacity(catalog.count)
        var safeTotal: UInt64 = 0
        var reviewTotal: UInt64 = 0

        for spec in catalog {
            let bytes: UInt64
            let paths: [CleanupMatchedPath]

            if spec.isUnknownSpace {
                bytes = unknownBytes
                paths = []
            } else {
                let rawPaths = (matchesByRule[spec.id] ?? []).sorted { $0.sizeBytes > $1.sizeBytes }
                paths = rawPaths
                bytes = rawPaths.reduce(0) { $0 &+ $1.sizeBytes }
            }

            if bytes > 0 {
                switch spec.safety {
                case .safeToClean: safeTotal &+= bytes
                case .reviewFirst: reviewTotal &+= bytes
                case .systemProtected: break
                }
            }

            reports.append(CleanupRuleReport(
                id: spec.id,
                title: L10n.tr(spec.titleKey),
                category: spec.category,
                safety: spec.safety,
                summary: L10n.tr(spec.summaryKey),
                commands: spec.commands,
                systemSettingsURL: spec.systemSettingsURL,
                estimatedBytes: bytes,
                matchedPaths: paths,
                isUnknownSpaceRule: spec.isUnknownSpace
            ))
        }

        // Sort: actionable items (> 0 B) first by largest estimated savings;
        // then inactive (0 B) items alphabetically (with callable CLI rules before tip-only rules)
        reports.sort { lhs, rhs in
            if lhs.hasReclaimableSpace != rhs.hasReclaimableSpace {
                return lhs.hasReclaimableSpace
            }
            if lhs.hasReclaimableSpace {
                if lhs.estimatedBytes != rhs.estimatedBytes {
                    return lhs.estimatedBytes > rhs.estimatedBytes
                }
                return lhs.title < rhs.title
            }
            if lhs.hasCallableAction != rhs.hasCallableAction {
                return lhs.hasCallableAction
            }
            return lhs.title < rhs.title
        }

        return CleanupAnalysisResult(
            rootPath: rootPath,
            items: reports,
            safeReclaimableBytes: safeTotal,
            reviewReclaimableBytes: reviewTotal,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - start
        )
    }

    /// Live-checks previously matched cleanup subtrees via `lstat` outside the lock, pruning deleted files/folders
    /// and updating shrunk files (such as `Docker.raw`) in `DiskTree` so both the treemap and Smart Cleanup
    /// reflect external Terminal cleanups immediately even before FSEvents catches up.
    public static func reconcileMatchedSubtrees(_ nodeIds: [NodeID], in tree: DiskTree) -> Bool {
        guard !nodeIds.isEmpty, !tree.isSnapshot else { return false }

        var missingTopLevel: [NodeID] = []
        var resizedFiles: [(NodeID, UInt64, UInt64)] = []

        // Snapshot (nodeId, path, isDir, oldDisk, oldLogical) top-down under read lock
        let entries: [(nodeId: NodeID, parentId: NodeID, path: String, isDir: Bool, oldDisk: UInt64, oldLogical: UInt64)] = tree.withReadLock {
            var out: [(NodeID, NodeID, String, Bool, UInt64, UInt64)] = []
            var visited: Set<NodeID> = []
            var queue: [NodeID] = nodeIds

            var head = 0
            while head < queue.count {
                let nid = queue[head]
                head += 1
                guard tree.isValidUnlocked(nid), visited.insert(nid).inserted else { continue }
                let rec = tree.nodes[Int(nid)]
                if rec.isDeleted { continue }
                out.append((nid, rec.parent, tree.fullPathUnlocked(of: nid), rec.isDirectory, rec.diskSize, rec.logicalSize))
                if rec.isDirectory {
                    var ch = rec.firstChild
                    while ch != .invalid {
                        queue.append(ch)
                        ch = tree.nodes[Int(ch)].nextSibling
                    }
                }
            }
            return out
        }

        // Perform live `lstat` outside the tree lock; skip descendants of already-missing directories!
        var deletedSubtreeRoots: Set<NodeID> = []
        for entry in entries {
            if deletedSubtreeRoots.contains(entry.parentId) {
                deletedSubtreeRoots.insert(entry.nodeId)
                continue
            }
            var st = stat()
            if lstat(entry.path, &st) != 0 {
                missingTopLevel.append(entry.nodeId)
                deletedSubtreeRoots.insert(entry.nodeId)
            } else if !entry.isDir && (st.st_mode & S_IFMT) == S_IFREG {
                let newLogical = UInt64(max(0, st.st_size))
                let isDataless = (st.st_flags & 0x4000_0000) != 0
                let newDisk = isDataless ? 0 : UInt64(max(0, Int64(st.st_blocks) * 512))
                if newDisk != entry.oldDisk || newLogical != entry.oldLogical {
                    resizedFiles.append((entry.nodeId, newDisk, newLogical))
                }
            }
        }

        guard !missingTopLevel.isEmpty || !resizedFiles.isEmpty else { return false }

        tree.withWriteLock {
            for nid in missingTopLevel {
                if tree.isValidUnlocked(nid) {
                    tree.removeNodeUnlocked(nid, blinkDuration: 0.6)
                }
            }
            for (nid, newDisk, newLogical) in resizedFiles {
                if tree.isValidUnlocked(nid) && !tree.isDirectoryUnlocked(nid) {
                    tree.updateFileSizesUnlocked(nid, newDiskSize: newDisk, newLogicalSize: newLogical, blinkDuration: 0.6)
                }
            }
        }
        return true
    }
}
