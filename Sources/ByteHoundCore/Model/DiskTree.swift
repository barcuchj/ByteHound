import Foundation
import os

public enum ScanState: Equatable, Sendable {
    case idle
    case scanning
    case completed
    case stopped
    case snapshot
}

/// Thread-safe shared filesystem tree representing a scanned volume, folder, or loaded snapshot.
/// Multiple windows/views share a single `DiskTree` instance (SpaceSniffer's Smart Cache).
public final class DiskTree: @unchecked Sendable {
    public let id = UUID()
    public let rootPath: String
    public let isVolumeRoot: Bool
    public let isSnapshot: Bool
    public let snapshotName: String?

    private let lock = NSRecursiveLock()
    private var nextNodeId: UInt64 = 1
    private var nodesById: [UInt64: FileNode] = [:]

    public let root: FileNode

    // Volume capacity metadata (for Free Space / Unknown Space & progress bar)
    public private(set) var volumeTotalBytes: UInt64 = 0
    public private(set) var volumeAvailableBytes: UInt64 = 0
    public private(set) var volumeUsedBytes: UInt64 = 0

    // Scan status
    public private(set) var scanState: ScanState = .idle
    public private(set) var subScanPath: String? = nil
    public private(set) var revision: UInt64 = 0
    public private(set) var scannedItemCount: Int = 0
    public private(set) var lastModifiedTime: TimeInterval = 0

    public init(
        rootPath: String,
        displayName: String? = nil,
        isVolumeRoot: Bool = false,
        isSnapshot: Bool = false,
        snapshotName: String? = nil
    ) {
        let normalized = Self.normalizePath(rootPath)
        self.rootPath = normalized
        self.isVolumeRoot = isVolumeRoot
        self.isSnapshot = isSnapshot
        self.snapshotName = snapshotName
        self.scanState = isSnapshot ? .snapshot : .idle

        let rootName: String
        if let displayName, !displayName.isEmpty {
            rootName = displayName
        } else if normalized == "/" {
            rootName = FileManager.default.displayName(atPath: "/")
        } else {
            rootName = URL(fileURLWithPath: normalized).lastPathComponent
        }

        let rootNode = FileNode(
            id: 1,
            name: rootName,
            isDirectory: true,
            isRoot: true,
            rootPath: normalized,
            parent: nil
        )
        self.root = rootNode
        self.nextNodeId = 2
        self.nodesById[1] = rootNode
    }

    public static func normalizePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        return url.path
    }

    // MARK: - Synchronized Access

    @discardableResult
    public func withReadLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    @discardableResult
    public func withWriteLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        let result = try body()
        revision &+= 1
        return result
    }

    /// Allocates a new node ID. Must be called inside `withWriteLock`.
    public func allocateNode(
        name: String,
        isDirectory: Bool,
        parent: FileNode
    ) -> FileNode {
        let id = nextNodeId
        nextNodeId &+= 1
        let node = FileNode(id: id, name: name, isDirectory: isDirectory, isRoot: false, parent: parent)
        nodesById[id] = node
        return node
    }

    public func registerExistingNode(_ node: FileNode) {
        nodesById[node.id] = node
        if node.id >= nextNodeId {
            nextNodeId = node.id &+ 1
        }
    }

    public func node(for id: UInt64) -> FileNode? {
        lock.lock()
        defer { lock.unlock() }
        return nodesById[id]
    }

    /// Finds a node by absolute path (caller must hold lock or use `findNode(atPath:)`).
    public func findNodeUnlocked(atPath path: String) -> FileNode? {
        let norm = Self.normalizePath(path)
        if norm == rootPath { return root }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard norm.hasPrefix(prefix) else { return nil }
        let relative = String(norm.dropFirst(prefix.count))
        if relative.isEmpty { return root }
        let parts = relative.split(separator: "/").map(String.init)
        var current = root
        for part in parts {
            guard let next = current.children.first(where: { $0.name == part }) else {
                return nil
            }
            current = next
        }
        return current
    }

    public func findNode(atPath path: String) -> FileNode? {
        lock.lock()
        defer { lock.unlock() }
        return findNodeUnlocked(atPath: path)
    }

    public func updateVolumeMetrics(total: UInt64, available: UInt64) {
        lock.lock()
        self.volumeTotalBytes = total
        self.volumeAvailableBytes = available
        self.volumeUsedBytes = total >= available ? (total - available) : 0
        self.revision &+= 1
        lock.unlock()
    }

    public func setScanState(_ state: ScanState) {
        lock.lock()
        self.scanState = state
        self.revision &+= 1
        lock.unlock()
    }

    public func setSubScanPath(_ path: String?) {
        lock.lock()
        self.subScanPath = path
        self.revision &+= 1
        lock.unlock()
    }

    public func incrementScannedItems(by delta: Int) {
        scannedItemCount += delta
    }

    /// Clears all children under `folder` in preparation for a fresh scan. Must be called inside `withWriteLock`.
    public func clearSubtreeUnlocked(_ folder: FileNode) {
        let oldDisk = folder.diskSize
        let oldLogical = folder.logicalSize
        let oldFiles = folder.totalFileCount
        let oldFolders = folder.totalFolderCount

        var stack = folder.children
        while let n = stack.popLast() {
            nodesById.removeValue(forKey: n.id)
            stack.append(contentsOf: n.children)
        }
        folder.children.removeAll(keepingCapacity: true)
        folder.diskSize = 0
        folder.logicalSize = 0
        folder.directFileCount = 0
        folder.directFolderCount = 0
        folder.totalFileCount = 0
        folder.totalFolderCount = 0
        folder.isScanned = false

        propagateSizeDeltaUnlocked(
            from: folder.parent,
            diskDelta: -Int64(oldDisk),
            logicalDelta: -Int64(oldLogical),
            fileCountDelta: -oldFiles,
            folderCountDelta: -oldFolders
        )
    }

    /// Adds a child to `parent` and propagates its size/counts upward. Must be called inside `withWriteLock`.
    public func attachChildUnlocked(_ child: FileNode, to parent: FileNode, blinkDuration: TimeInterval = 0) {
        child.parent = parent
        parent.children.append(child)
        if child.isDirectory {
            parent.directFolderCount += 1
        } else {
            parent.directFileCount += 1
        }
        if blinkDuration > 0 {
            let until = Date().timeIntervalSince1970 + blinkDuration
            child.blinkUntil = until
            parent.blinkUntil = max(parent.blinkUntil, until)
        }
        propagateSizeDeltaUnlocked(
            from: parent,
            diskDelta: Int64(child.diskSize),
            logicalDelta: Int64(child.logicalSize),
            fileCountDelta: child.isDirectory ? child.totalFileCount : 1,
            folderCountDelta: child.isDirectory ? (1 + child.totalFolderCount) : 0
        )
    }

    /// Removes `node` from its parent and updates ancestor totals. Must be called inside `withWriteLock`.
    public func removeNodeUnlocked(_ node: FileNode, blinkDuration: TimeInterval = 0) {
        guard let parent = node.parent else { return }
        parent.children.removeAll { $0.id == node.id }
        if node.isDirectory {
            parent.directFolderCount = max(0, parent.directFolderCount - 1)
        } else {
            parent.directFileCount = max(0, parent.directFileCount - 1)
        }
        if blinkDuration > 0 {
            parent.blinkUntil = Date().timeIntervalSince1970 + blinkDuration
        }

        let disk = node.diskSize
        let logical = node.logicalSize
        let fCount = node.isDirectory ? node.totalFileCount : 1
        let dCount = node.isDirectory ? (1 + node.totalFolderCount) : 0

        var stack = [node]
        while let n = stack.popLast() {
            nodesById.removeValue(forKey: n.id)
            stack.append(contentsOf: n.children)
        }

        propagateSizeDeltaUnlocked(
            from: parent,
            diskDelta: -Int64(disk),
            logicalDelta: -Int64(logical),
            fileCountDelta: -fCount,
            folderCountDelta: -dCount
        )
    }

    /// Updates a single file node's size and propagates deltas upward. Must be called inside `withWriteLock`.
    public func updateFileSizesUnlocked(
        _ node: FileNode,
        newDiskSize: UInt64,
        newLogicalSize: UInt64,
        blinkDuration: TimeInterval = 0
    ) {
        let diskDelta = Int64(newDiskSize) - Int64(node.diskSize)
        let logicalDelta = Int64(newLogicalSize) - Int64(node.logicalSize)
        node.diskSize = newDiskSize
        node.logicalSize = newLogicalSize
        if blinkDuration > 0 {
            let until = Date().timeIntervalSince1970 + blinkDuration
            node.blinkUntil = until
            var p = node.parent
            while let cur = p {
                cur.blinkUntil = max(cur.blinkUntil, until)
                p = cur.parent
            }
        }
        propagateSizeDeltaUnlocked(
            from: node.parent,
            diskDelta: diskDelta,
            logicalDelta: logicalDelta,
            fileCountDelta: 0,
            folderCountDelta: 0
        )
    }

    public func propagateSizeDeltaUnlocked(
        from start: FileNode?,
        diskDelta: Int64,
        logicalDelta: Int64,
        fileCountDelta: Int,
        folderCountDelta: Int
    ) {
        var cursor = start
        while let node = cursor {
            if diskDelta >= 0 {
                node.diskSize &+= UInt64(diskDelta)
            } else {
                let sub = UInt64(-diskDelta)
                node.diskSize = node.diskSize > sub ? (node.diskSize - sub) : 0
            }
            if logicalDelta >= 0 {
                node.logicalSize &+= UInt64(logicalDelta)
            } else {
                let sub = UInt64(-logicalDelta)
                node.logicalSize = node.logicalSize > sub ? (node.logicalSize - sub) : 0
            }
            node.totalFileCount = max(0, node.totalFileCount + fileCountDelta)
            node.totalFolderCount = max(0, node.totalFolderCount + folderCountDelta)
            cursor = node.parent
        }
    }

    /// Toggles tag on a node (if already that tag, clears to `.none`).
    public func toggleTag(_ color: TagColor, on nodeId: UInt64) {
        withWriteLock {
            guard let node = nodesById[nodeId] else { return }
            node.tag = (node.tag == color) ? .none : color
        }
    }

    /// Sets explicit tag on a node.
    public func setTag(_ color: TagColor, on nodeId: UInt64) {
        withWriteLock {
            guard let node = nodesById[nodeId] else { return }
            node.tag = color
        }
    }

    /// Clears tags on all nodes within the subtree rooted at `nodeId` (SpaceSniffer's `0` / `⌃0` behavior).
    public func clearTags(under nodeId: UInt64) {
        withWriteLock {
            guard let rootNode = nodesById[nodeId] else { return }
            var stack = [rootNode]
            while let cur = stack.popLast() {
                cur.tag = .none
                stack.append(contentsOf: cur.children)
            }
        }
    }

    /// Unaccounted / not-yet-scanned space on the volume (only meaningful on volume roots).
    public var unknownSpaceBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard isVolumeRoot, volumeUsedBytes > root.diskSize else { return 0 }
        return volumeUsedBytes - root.diskSize
    }

    /// Progress fraction [0, 1] when scanning a volume root.
    public var scanProgressFraction: Double? {
        lock.lock()
        defer { lock.unlock() }
        guard isVolumeRoot, volumeUsedBytes > 0 else { return nil }
        return min(1.0, Double(root.diskSize) / Double(volumeUsedBytes))
    }
}
