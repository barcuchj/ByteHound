import Foundation

/// Configuration options for on-demand duplicate detection.
public struct DuplicateScanOptions: Equatable, Sendable {
    /// Minimum logical file size to consider (default 1 MB to focus on meaningful GB savings).
    public var minFileSizeBytes: UInt64
    /// Never open or hydrate iCloud / FileProvider `SF_DATALESS` placeholders.
    public var skipCloudOffline: Bool
    /// Deduplicate hardlinks sharing the same `(deviceId, inode)` so they aren't reported as reclaimable.
    public var skipHardlinks: Bool
    /// Detect APFS Copy-on-Write clones via `F_LOG2PHYS_EXT` and exclude them from reclaimable savings.
    public var skipAPFSClones: Bool
    /// Also detect exact duplicate directories via bottom-up Merkle hashing.
    public var detectDuplicateFolders: Bool
    /// Restrict duplicate scan to items matching the window's active filter (when non-empty).
    public var respectActiveFilter: Bool
    /// Bounded concurrent file-reading workers to protect SSD responsiveness.
    public var maxConcurrentIO: Int

    public init(
        minFileSizeBytes: UInt64 = 1_048_576,
        skipCloudOffline: Bool = true,
        skipHardlinks: Bool = true,
        skipAPFSClones: Bool = true,
        detectDuplicateFolders: Bool = true,
        respectActiveFilter: Bool = true,
        maxConcurrentIO: Int = 3
    ) {
        self.minFileSizeBytes = minFileSizeBytes
        self.skipCloudOffline = skipCloudOffline
        self.skipHardlinks = skipHardlinks
        self.skipAPFSClones = skipAPFSClones
        self.detectDuplicateFolders = detectDuplicateFolders
        self.respectActiveFilter = respectActiveFilter
        self.maxConcurrentIO = max(1, min(6, maxConcurrentIO))
    }
}

public enum DuplicateScanPhase: String, Sendable {
    case collecting
    case partialHash
    case fullHash
    case folders
    case done
}

public struct DuplicateScanProgress: Sendable {
    public let phase: DuplicateScanPhase
    public let completed: Int
    public let total: Int
    public let groupsFound: Int
    public let reclaimableBytes: UInt64

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

/// A single file instance belonging to a `DuplicateGroup`.
/// Stores both `nodeId` AND `(path, inode, deviceId)` so actions remain 100% safe even if
/// `DiskTree` recycles `NodeID` slots or external changes occur via `FSEvents`.
public struct DuplicateFileItem: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let nodeId: NodeID
    public let path: String
    public let name: String
    public let parentPath: String
    public let logicalSize: UInt64
    public let diskSize: UInt64
    public let modifiedAt: TimeInterval
    public let inode: UInt64
    public let deviceId: UInt64
    public let isAPFSClone: Bool
    public let isProtectedPath: Bool

    public init(
        nodeId: NodeID,
        path: String,
        name: String,
        parentPath: String,
        logicalSize: UInt64,
        diskSize: UInt64,
        modifiedAt: TimeInterval,
        inode: UInt64,
        deviceId: UInt64,
        isAPFSClone: Bool = false,
        isProtectedPath: Bool = false
    ) {
        self.nodeId = nodeId
        self.path = path
        self.name = name
        self.parentPath = parentPath
        self.logicalSize = logicalSize
        self.diskSize = diskSize
        self.modifiedAt = modifiedAt
        self.inode = inode
        self.deviceId = deviceId
        self.isAPFSClone = isAPFSClone
        self.isProtectedPath = isProtectedPath
    }
}

/// A set of 2+ byte-identical files verified by full SHA-256.
public struct DuplicateGroup: Identifiable, Sendable {
    public var id: String { sha256 }
    public let sha256: String
    public let fileSize: UInt64
    public let items: [DuplicateFileItem]
    public let reclaimableBytes: UInt64
    public let hasAPFSClones: Bool

    public init(
        sha256: String,
        fileSize: UInt64,
        items: [DuplicateFileItem],
        reclaimableBytes: UInt64? = nil,
        hasAPFSClones: Bool? = nil
    ) {
        self.sha256 = sha256
        self.fileSize = fileSize
        self.items = items
        self.hasAPFSClones = hasAPFSClones ?? items.contains { $0.isAPFSClone }
        if let reclaimableBytes {
            self.reclaimableBytes = reclaimableBytes
        } else {
            let physicalCopies = items.filter { !$0.isAPFSClone }.count
            self.reclaimableBytes = physicalCopies > 1 ? UInt64(physicalCopies - 1) * fileSize : 0
        }
    }
}

/// A single directory belonging to a `DuplicateFolderGroup`.
public struct DuplicateFolderItem: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let nodeId: NodeID
    public let path: String
    public let name: String
    public let parentPath: String
    public let totalSize: UInt64
    public let fileCount: Int
    public let modifiedAt: TimeInterval
    public let isProtectedPath: Bool

    public init(
        nodeId: NodeID,
        path: String,
        name: String,
        parentPath: String,
        totalSize: UInt64,
        fileCount: Int,
        modifiedAt: TimeInterval,
        isProtectedPath: Bool = false
    ) {
        self.nodeId = nodeId
        self.path = path
        self.name = name
        self.parentPath = parentPath
        self.totalSize = totalSize
        self.fileCount = fileCount
        self.modifiedAt = modifiedAt
        self.isProtectedPath = isProtectedPath
    }
}

/// A set of 2+ directories containing the exact same files and relative substructure.
public struct DuplicateFolderGroup: Identifiable, Sendable {
    public var id: String { signature }
    public let signature: String
    public let totalSize: UInt64
    public let fileCount: Int
    public let items: [DuplicateFolderItem]

    public var wastedBytes: UInt64 {
        items.count > 1 ? UInt64(items.count - 1) * totalSize : 0
    }

    public init(
        signature: String,
        totalSize: UInt64,
        fileCount: Int,
        items: [DuplicateFolderItem]
    ) {
        self.signature = signature
        self.totalSize = totalSize
        self.fileCount = fileCount
        self.items = items
    }
}

/// Complete output of a duplicate scan run.
public struct DuplicateScanResult: Sendable {
    public let rootPath: String
    public let focusNodeId: NodeID
    public let fileGroups: [DuplicateGroup]
    public let folderGroups: [DuplicateFolderGroup]
    /// All file `NodeID`s participating in any duplicate file group (powers `:dup` filter).
    public let duplicateNodeIds: Set<NodeID>
    public let skippedCloudCount: Int
    public let skippedHardlinkCount: Int
    public let skippedAPFSCloneCount: Int
    public let skippedSmallCount: Int
    public let elapsedSeconds: TimeInterval

    public var totalReclaimableBytes: UInt64 {
        fileGroups.reduce(0) { $0 &+ $1.reclaimableBytes }
    }

    public var totalFolderWastedBytes: UInt64 {
        folderGroups.reduce(0) { $0 &+ $1.wastedBytes }
    }

    public static let empty = DuplicateScanResult(
        rootPath: "",
        focusNodeId: .invalid,
        fileGroups: [],
        folderGroups: [],
        duplicateNodeIds: [],
        skippedCloudCount: 0,
        skippedHardlinkCount: 0,
        skippedAPFSCloneCount: 0,
        skippedSmallCount: 0,
        elapsedSeconds: 0
    )

    public init(
        rootPath: String,
        focusNodeId: NodeID,
        fileGroups: [DuplicateGroup],
        folderGroups: [DuplicateFolderGroup],
        duplicateNodeIds: Set<NodeID>,
        skippedCloudCount: Int,
        skippedHardlinkCount: Int,
        skippedAPFSCloneCount: Int,
        skippedSmallCount: Int,
        elapsedSeconds: TimeInterval
    ) {
        self.rootPath = rootPath
        self.focusNodeId = focusNodeId
        self.fileGroups = fileGroups
        self.folderGroups = folderGroups
        self.duplicateNodeIds = duplicateNodeIds
        self.skippedCloudCount = skippedCloudCount
        self.skippedHardlinkCount = skippedHardlinkCount
        self.skippedAPFSCloneCount = skippedAPFSCloneCount
        self.skippedSmallCount = skippedSmallCount
        self.elapsedSeconds = elapsedSeconds
    }
}

/// Smart auto-selection strategies (always keeping at least 1 copy per group!).
public enum SmartSelectRule: String, CaseIterable, Sendable {
    case keepOldest
    case keepNewest
    case keepShortestPath
    case preferOutsideDownloads
}

public enum DuplicateSmartSelector {
    /// Selects redundant file copies across `groups` while strictly guaranteeing:
    /// 1. At least 1 copy per group ALWAYS remains unselected.
    /// 2. Protected macOS system paths (`isProtectedPath == true`) are never auto-selected.
    public static func selectFiles(
        in groups: [DuplicateGroup],
        rule: SmartSelectRule
    ) -> Set<String> {
        var selected: Set<String> = []
        for group in groups where group.items.count >= 2 {
            let sorted = sortItemsByKeepPriority(group.items, rule: rule)
            // Keep index 0; select the rest unless protected
            for item in sorted.dropFirst() {
                if !item.isProtectedPath {
                    selected.insert(item.path)
                }
            }
            // Double-check invariant: never select every item in the group
            if group.items.allSatisfy({ selected.contains($0.path) }), let keep = sorted.first {
                selected.remove(keep.path)
            }
        }
        return selected
    }

    /// Selects redundant folder copies across `groups` while keeping at least 1 folder per group.
    public static func selectFolders(
        in groups: [DuplicateFolderGroup],
        rule: SmartSelectRule
    ) -> Set<String> {
        var selected: Set<String> = []
        for group in groups where group.items.count >= 2 {
            let sorted = sortFoldersByKeepPriority(group.items, rule: rule)
            for item in sorted.dropFirst() {
                if !item.isProtectedPath {
                    selected.insert(item.path)
                }
            }
            if group.items.allSatisfy({ selected.contains($0.path) }), let keep = sorted.first {
                selected.remove(keep.path)
            }
        }
        return selected
    }

    /// Checks whether toggling `path` to selected would leave zero unselected copies in its group.
    public static func canSelect(path: String, in group: DuplicateGroup, currentSelection: Set<String>) -> Bool {
        if currentSelection.contains(path) { return true }
        var simulated = currentSelection
        simulated.insert(path)
        return group.items.contains { !simulated.contains($0.path) }
    }

    public static func canSelectFolder(path: String, in group: DuplicateFolderGroup, currentSelection: Set<String>) -> Bool {
        if currentSelection.contains(path) { return true }
        var simulated = currentSelection
        simulated.insert(path)
        return group.items.contains { !simulated.contains($0.path) }
    }

    private static func isTemporaryOrDownloadPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.contains("/downloads/")
            || lower.contains("/desktop/")
            || lower.contains("/.trash/")
            || lower.hasPrefix("/tmp/")
            || lower.hasPrefix("/private/tmp/")
            || lower.contains("/caches/")
    }

    private static func sortItemsByKeepPriority(_ items: [DuplicateFileItem], rule: SmartSelectRule) -> [DuplicateFileItem] {
        items.sorted { lhs, rhs in
            // Always prioritize keeping system-protected files
            if lhs.isProtectedPath != rhs.isProtectedPath {
                return lhs.isProtectedPath
            }
            // Prefer keeping non-clone original over APFS clone
            if lhs.isAPFSClone != rhs.isAPFSClone {
                return !lhs.isAPFSClone
            }
            switch rule {
            case .keepOldest:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.path.count < rhs.path.count
            case .keepNewest:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
                return lhs.path.count < rhs.path.count
            case .keepShortestPath:
                let ld = lhs.path.split(separator: "/").count
                let rd = rhs.path.split(separator: "/").count
                if ld != rd { return ld < rd }
                if lhs.path.count != rhs.path.count { return lhs.path.count < rhs.path.count }
                return lhs.modifiedAt < rhs.modifiedAt
            case .preferOutsideDownloads:
                let lTemp = isTemporaryOrDownloadPath(lhs.path)
                let rTemp = isTemporaryOrDownloadPath(rhs.path)
                if lTemp != rTemp { return !lTemp }
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.path.count < rhs.path.count
            }
        }
    }

    private static func sortFoldersByKeepPriority(_ items: [DuplicateFolderItem], rule: SmartSelectRule) -> [DuplicateFolderItem] {
        items.sorted { lhs, rhs in
            if lhs.isProtectedPath != rhs.isProtectedPath {
                return lhs.isProtectedPath
            }
            switch rule {
            case .keepOldest:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.path.count < rhs.path.count
            case .keepNewest:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
                return lhs.path.count < rhs.path.count
            case .keepShortestPath:
                let ld = lhs.path.split(separator: "/").count
                let rd = rhs.path.split(separator: "/").count
                if ld != rd { return ld < rd }
                return lhs.path.count < rhs.path.count
            case .preferOutsideDownloads:
                let lTemp = isTemporaryOrDownloadPath(lhs.path + "/")
                let rTemp = isTemporaryOrDownloadPath(rhs.path + "/")
                if lTemp != rTemp { return !lTemp }
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.path.count < rhs.path.count
            }
        }
    }
}
