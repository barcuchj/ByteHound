import Foundation

public struct FileClassConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var extensions: [String] // lowercase without leading dot, e.g. ["mp3", "flac"]
    public var hexColor: String

    public init(id: UUID = UUID(), name: String, extensions: [String], hexColor: String) {
        self.id = id
        self.name = name
        self.extensions = extensions.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
            .filter { !$0.isEmpty }
        self.hexColor = hexColor
    }

    public var extensionsString: String {
        extensions.joined(separator: ";")
    }
}

public enum VisualizationStyle: String, Codable, CaseIterable, Sendable {
    case flatColors = "flat"
    case fileClasses = "classes"
}

public enum ExportBlockSort: String, Codable, CaseIterable, Sendable {
    case none = "none"
    case foldersFirst = "foldersFirst"
    case filesFirst = "filesFirst"
}

public enum ExportFineSort: String, Codable, CaseIterable, Sendable {
    case none = "none"
    case name = "name"
    case size = "size"
    case diskSize = "diskSize"
    case modifiedDate = "modifiedDate"
}

public struct ExportProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var fileExtension: String
    public var blockSort: ExportBlockSort
    public var fineSort: ExportFineSort
    public var descending: Bool
    public var headerTemplate: String
    public var detailTemplate: String
    public var footerTemplate: String

    public init(
        id: UUID = UUID(),
        name: String,
        fileExtension: String,
        blockSort: ExportBlockSort = .foldersFirst,
        fineSort: ExportFineSort = .diskSize,
        descending: Bool = true,
        headerTemplate: String = "",
        detailTemplate: String = "",
        footerTemplate: String = ""
    ) {
        self.id = id
        self.name = name
        self.fileExtension = fileExtension
        self.blockSort = blockSort
        self.fineSort = fineSort
        self.descending = descending
        self.headerTemplate = headerTemplate
        self.detailTemplate = detailTemplate
        self.footerTemplate = footerTemplate
    }
}

/// Complete SpaceSniffer-compatible configuration persisted as portable JSON.
public struct AppConfig: Codable, Equatable, Sendable {
    // Language
    public var language: AppLanguage = .system

    // Geometry
    public var fontSize: Double = 11.0
    public var minElementSizePx: Double = 10.0
    public var elementProportions: Double = 1.15 // 0.5 = vertical, 1.0 = square, 2.0 = horizontal
    public var initialDetailLevel: Int = 2
    public var showFreeSpace: Bool = true
    public var showUnknownSpace: Bool = true
    public var sortItemsBySize: Bool = true
    public var useDiskSize: Bool = true

    // Animation
    public var zoomAnimationDurationMs: Double = 240.0
    public var dynaZoom: Bool = true
    public var animationFPS: Double = 15.0
    public var dynaSmooth: Bool = true
    public var enableFlashing: Bool = true

    // Behavior
    public var scanExtendedAttributes: Bool = false
    public var enableFSEvents: Bool = true
    public var bounceDockOnComplete: Bool = true
    public var keepTooltipOpenOnChange: Bool = true
    public var showFileDateAndTime: Bool = true
    public var showFileAge: Bool = true
    public var popupLogConsoleOnEvent: Bool = true
    public var logScanWarnings: Bool = true

    // Look
    public var levelContrast: Double = 0.22       // 0.0 (flat) .. 0.6 (deep nesting darkening)
    public var borderContrast: Double = 0.45      // 0.0 (soft) .. 1.0 (sharp dark edges)
    public var highlightHaloLevels: Int = 2       // 0 .. 5 parent levels highlighted on hover
    public var mouseHoverHighlight: Bool = true
    public var dropShadowOnSelected: Bool = true
    public var mouseTrail: Bool = false
    public var defaultFilterGrayOut: Bool = false

    // Styles — Classic SpaceSniffer palette
    public var defaultStyle: VisualizationStyle = .flatColors
    public var driveColorHex: String = "#E8961E"    // Warm amber/orange
    public var folderColorHex: String = "#DFB889"   // Warm SpaceSniffer ochre/tan
    public var fileColorHex: String = "#7CB3E6"     // Classic SpaceSniffer steel/sky blue
    public var freeSpaceColorHex: String = "#4E8B52"// Muted SpaceSniffer green
    public var unknownSpaceColorHex: String = "#8E8E8E" // Neutral SpaceSniffer gray

    public var fileClasses: [FileClassConfig] = AppConfig.defaultFileClasses
    public var exportProfiles: [ExportProfile] = AppConfig.defaultExportProfiles

    public init() {}

    public static let defaultFileClasses: [FileClassConfig] = [
        FileClassConfig(
            name: "Audio/Music",
            extensions: ["mp2", "mp3", "wav", "ogg", "aif", "aiff", "au", "3gp", "ac3", "amr", "aac", "m4a", "wma", "flac", "opus", "alac"],
            hexColor: "#E6A23C"
        ),
        FileClassConfig(
            name: "Video",
            extensions: ["mp4", "mkv", "mov", "avi", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "ts", "mts", "vob", "prores"],
            hexColor: "#D9534F"
        ),
        FileClassConfig(
            name: "Images",
            extensions: ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "svg", "psd", "raw", "cr2", "nef", "arw", "dng", "icns"],
            hexColor: "#5CB85C"
        ),
        FileClassConfig(
            name: "Archives",
            extensions: ["zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst", "lz4", "cab", "iso", "dmg", "pkg", "xip"],
            hexColor: "#9B59B6"
        ),
        FileClassConfig(
            name: "Documents",
            extensions: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers", "key", "txt", "rtf", "md", "csv", "epub"],
            hexColor: "#4A90D9"
        ),
        FileClassConfig(
            name: "Code",
            extensions: ["swift", "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "py", "js", "ts", "tsx", "jsx", "java", "kt", "rb", "php", "html", "css", "json", "xml", "yaml", "yml", "sql", "sh"],
            hexColor: "#1ABC9C"
        ),
        FileClassConfig(
            name: "Executables/Apps",
            extensions: ["app", "dylib", "so", "framework", "kext", "bundle", "exe", "dll", "bin", "wasm"],
            hexColor: "#E67E22"
        ),
        FileClassConfig(
            name: "Disk Images/VMs",
            extensions: ["vmdk", "vdi", "qcow2", "vhd", "vhdx", "ova", "sparseimage", "sparsebundle", "img"],
            hexColor: "#7F8C8D"
        )
    ]

    public static let defaultExportProfiles: [ExportProfile] = [
        ExportProfile(
            name: "Grouped by folder",
            fileExtension: "txt",
            blockSort: .foldersFirst,
            fineSort: .diskSize,
            descending: true,
            headerTemplate: "ByteHound Export — <%pathfile%>\nTotal on disk: <%disksize%> (Logical: <%size%>)\n============================================================\n",
            detailTemplate: "{script}{if{<%isfolder%>}=={true}?{{&br}{nest{  }}[<%filename%>] (<%disksize%>){&br}}:{{nest{  }}{rightpad{<%filename%>}{ }{48}} {leftpad{<%disksize%>}{ }{12}}  <%filemodifydate%>{&br}}}",
            footerTemplate: "\n============================================================\nExported <%filecount%> files in <%foldercount%> folders.\n"
        ),
        ExportProfile(
            name: "Flat file list",
            fileExtension: "txt",
            blockSort: .filesFirst,
            fineSort: .diskSize,
            descending: true,
            headerTemplate: "ByteHound File List — <%pathfile%>\n------------------------------------------------------------\n",
            detailTemplate: "{script}{if{<%isfile%>}=={true}?{{leftpad{<%disksize%>}{ }{12}}  <%pathfile%>{&br}}}",
            footerTemplate: "------------------------------------------------------------\nTotal files: <%filecount%>\n"
        ),
        ExportProfile(
            name: "CSV",
            fileExtension: "csv",
            blockSort: .foldersFirst,
            fineSort: .diskSize,
            descending: true,
            headerTemplate: "Type,Path,Name,Extension,DiskBytes,LogicalBytes,DiskSize,ModifiedDate,NestingLevel\n",
            detailTemplate: "{script}{if{<%isfolder%>}=={true}?{Folder}:{File}},\"<%pathfile%>\",\"<%filename%>\",\"<%fileext%>\",<%disksizebytes%>,<%sizebytes%>,\"<%disksize%>\",\"<%filemodifydate%>\",<%nestinglevel%>{&br}",
            footerTemplate: ""
        ),
        ExportProfile(
            name: "Shell script (paths only)",
            fileExtension: "sh",
            blockSort: .filesFirst,
            fineSort: .diskSize,
            descending: true,
            headerTemplate: "#!/bin/zsh\n# Generated by ByteHound from <%pathfile%>\n# Review carefully before uncommenting commands!\n\n",
            detailTemplate: "{script}{if{<%isfile%>}=={true}?{# rm -f \"<%pathfile%>\"  # <%disksize%>{&br}}}",
            footerTemplate: ""
        )
    ]

    public func fileClassColorHex(forLowercaseExtension ext: String) -> String? {
        guard !ext.isEmpty else { return nil }
        for fc in fileClasses {
            if fc.extensions.contains(ext) {
                return fc.hexColor
            }
        }
        return nil
    }

    public func fileClass(named query: String) -> FileClassConfig? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return fileClasses.first { $0.name.lowercased() == q }
    }
}

/// Manages loading/saving `AppConfig` to Application Support (or portable adjacent path).
public final class ConfigStore: @unchecked Sendable {
    public static let shared = ConfigStore()
    public static let didChangeNotification = Notification.Name("ByteHoundConfigDidChange")

    private let lock = NSLock()
    private var _config: AppConfig
    public let configURL: URL

    public init(configURL: URL? = nil) {
        if let configURL {
            self.configURL = configURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
            let dir = appSupport.appendingPathComponent("ByteHound", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.configURL = dir.appendingPathComponent("config.json")
        }

        if let data = try? Data(contentsOf: self.configURL),
           let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) {
            self._config = decoded
        } else {
            self._config = AppConfig()
        }
        L10n.currentLanguage = self._config.language
    }

    public var config: AppConfig {
        get { lock.withLock { _config } }
        set {
            lock.withLock { _config = newValue }
            L10n.currentLanguage = newValue.language
            save()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    public func update(_ transform: (inout AppConfig) -> Void) {
        var copy = config
        transform(&copy)
        config = copy
    }

    public func save() {
        let snapshot = lock.withLock { _config }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    public func resetToDefaults() {
        config = AppConfig()
    }
}
