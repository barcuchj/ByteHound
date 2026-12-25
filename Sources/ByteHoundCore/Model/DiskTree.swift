import Foundation

public enum ScanState: Equatable, Sendable {
    case idle
    case scanning
    case completed
    case stopped
    case snapshot
}

/// Thread-safe, flat-arena filesystem tree representing a scanned volume, folder, or loaded snapshot.
///
/// Memory architecture:
/// - All nodes live in a single contiguous `ContiguousArray<NodeRecord>` (64 bytes/node, zero heap objects).
/// - All filenames are packed into one UTF-8 byte slab (`namePool`) with zero per-file `String` allocations.
/// - Lowercase extensions are interned in a tiny shared table (`extensionTable`, 2 bytes/node).
/// - Directory-only counters live in `dirMeta` (~10% of nodes).
/// - Rare fields (`xattrSizes`, `activeBlinks`) live in sparse dictionaries (0 bytes/node for 99.9% of files).
///
/// Result: ~85-95 bytes per file total (~250-320 MB for a 3M-file macOS disk, vs ~1.2 GB with class nodes).
public final class DiskTree: @unchecked Sendable {
    public let id = UUID()
    public let rootPath: String
    public let rootDisplayName: String
    public let isVolumeRoot: Bool
    public let isSnapshot: Bool
    public let snapshotName: String?

    public static let rootId: NodeID = 0

    private let lock = NSRecursiveLock()

    // Flat arena storage (accessed inside `withReadLock` / `withWriteLock`)
    internal var nodes: ContiguousArray<NodeRecord> = []
    internal var dirMeta: ContiguousArray<DirMeta> = []
    internal var namePool: ContiguousArray<UInt8> = []

    // Free lists for slot recycling on sub-scans / deletions
    private var freeNodeIds: [NodeID] = []
    private var freeDirIndices: [UInt32] = []

    // Interned lowercase extensions (index 0 = "")
    internal var extensionTable: [String] = [""]
    private var extensionLookup: [String: UInt16] = ["": 0]

    // Interned device IDs (index 0 = 0 / unknown)
    internal var deviceTable: [UInt64] = [0]
    private var deviceLookup: [UInt64: UInt8] = [0: 0]

    // Sparse side tables (only populated for the tiny fraction of nodes that use them)
    internal var xattrSizes: [NodeID: UInt64] = [:]
    internal var activeBlinks: [NodeID: TimeInterval] = [:]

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
        self.rootDisplayName = rootName

        self.nodes.reserveCapacity(1024)
        self.dirMeta.reserveCapacity(128)
        self.namePool.reserveCapacity(16_384)
        initRootNodeUnlocked()
    }

    private func initRootNodeUnlocked() {
        var root = NodeRecord()
        root.isDirectory = true
        root.isRoot = true
        root.parent = .invalid
        let (off, len) = appendNameUnlocked(rootDisplayName)
        root.nameOffset = off
        root.nameLength = len
        root.dirIndex = 0
        self.nodes.append(root)
        self.dirMeta.append(DirMeta())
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

    // MARK: - Interning Helpers (must hold write lock)

    @inline(__always)
    private func appendNameUnlocked(_ name: String) -> (UInt32, UInt16) {
        let utf8 = name.utf8
        let len = min(utf8.count, Int(UInt16.max))
        let offset = namePool.count
        if offset + len >= Int(UInt32.max) {
            return (0, 0)
        }
        namePool.append(contentsOf: utf8.prefix(len))
        return (UInt32(offset), UInt16(len))
    }

    @inline(__always)
    internal func internExtensionUnlocked(fromFileName name: String, isDirectory: Bool) -> UInt16 {
        guard !isDirectory else { return 0 }
        guard let dotIdx = name.lastIndex(of: "."), dotIdx != name.startIndex else { return 0 }
        let extStart = name.index(after: dotIdx)
        guard extStart < name.endIndex else { return 0 }
        let ext = String(name[extStart...]).lowercased()
        if let existing = extensionLookup[ext] {
            return existing
        }
        guard extensionTable.count < Int(UInt16.max) else { return 0 }
        let id = UInt16(extensionTable.count)
        extensionTable.append(ext)
        extensionLookup[ext] = id
        return id
    }

    @inline(__always)
    internal func internDeviceUnlocked(_ dev: UInt64) -> UInt8 {
        if let existing = deviceLookup[dev] {
            return existing
        }
        guard deviceTable.count < Int(UInt8.max) else { return UInt8.max }
        let idx = UInt8(deviceTable.count)
        deviceTable.append(dev)
        deviceLookup[dev] = idx
        return idx
    }

    // MARK: - Node Allocation & Access (Unlocked helpers — caller holds lock)

    @inline(__always)
    public func isValidUnlocked(_ id: NodeID) -> Bool {
        id != .invalid && Int(id) < nodes.count && !nodes[Int(id)].isDeleted
    }

    public func isValid(_ id: NodeID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isValidUnlocked(id)
    }

    /// Allocates a new node in the flat arena (does NOT attach it to `parent`'s child list yet).
    /// Must be called inside `withWriteLock`.
    @discardableResult
    public func allocateNodeUnlocked(
        name: String,
        isDirectory: Bool,
        parent: NodeID
    ) -> NodeID {
        let (off, len) = appendNameUnlocked(name)
        let extId = internExtensionUnlocked(fromFileName: name, isDirectory: isDirectory)

        var rec = NodeRecord()
        rec.parent = parent
        rec.nameOffset = off
        rec.nameLength = len
        rec.extId = extId
        rec.isDirectory = isDirectory

        if isDirectory {
            if let reusedDir = freeDirIndices.popLast() {
                dirMeta[Int(reusedDir)] = DirMeta()
                rec.dirIndex = reusedDir
            } else {
                rec.dirIndex = UInt32(dirMeta.count)
                dirMeta.append(DirMeta())
            }
        }

        if let reusedId = freeNodeIds.popLast() {
            nodes[Int(reusedId)] = rec
            return reusedId
        } else {
            let newId = NodeID(nodes.count)
            nodes.append(rec)
            return newId
        }
    }

    // MARK: - Fast Read Accessors (caller holds read or write lock)

    @inline(__always)
    public func nodeCountUnlocked() -> Int {
        nodes.count - freeNodeIds.count
    }

    @inline(__always)
    public func isDirectoryUnlocked(_ id: NodeID) -> Bool {
        nodes[Int(id)].isDirectory
    }

    @inline(__always)
    public func isRootUnlocked(_ id: NodeID) -> Bool {
        nodes[Int(id)].isRoot
    }

    @inline(__always)
    public func parentUnlocked(of id: NodeID) -> NodeID {
        nodes[Int(id)].parent
    }

    @inline(__always)
    public func diskSizeUnlocked(of id: NodeID) -> UInt64 {
        nodes[Int(id)].diskSize
    }

    @inline(__always)
    public func logicalSizeUnlocked(of id: NodeID) -> UInt64 {
        nodes[Int(id)].logicalSize
    }

    @inline(__always)
    public func sizeUnlocked(of id: NodeID, useDiskSize: Bool) -> UInt64 {
        nodes[Int(id)].size(useDiskSize: useDiskSize)
    }

    @inline(__always)
    public func xattrSizeUnlocked(of id: NodeID) -> UInt64 {
        xattrSizes[id] ?? 0
    }

    @inline(__always)
    public func setXattrSizeUnlocked(_ size: UInt64, for id: NodeID) {
        if size > 0 {
            xattrSizes[id] = size
        } else {
            xattrSizes.removeValue(forKey: id)
        }
    }

    @inline(__always)
    public func attributesUnlocked(of id: NodeID) -> FileAttributes {
        nodes[Int(id)].attributes
    }

    @inline(__always)
    public func tagUnlocked(of id: NodeID) -> TagColor {
        nodes[Int(id)].tag
    }

    @inline(__always)
    public func createdAtUnlocked(of id: NodeID) -> TimeInterval {
        TimeInterval(nodes[Int(id)].createdAt)
    }

    @inline(__always)
    public func modifiedAtUnlocked(of id: NodeID) -> TimeInterval {
        TimeInterval(nodes[Int(id)].modifiedAt)
    }

    @inline(__always)
    public func accessedAtUnlocked(of id: NodeID) -> TimeInterval {
        TimeInterval(nodes[Int(id)].accessedAt)
    }

    @inline(__always)
    public func inodeUnlocked(of id: NodeID) -> UInt64 {
        nodes[Int(id)].inode
    }

    @inline(__always)
    public func deviceIdUnlocked(of id: NodeID) -> UInt64 {
        let idx = Int(nodes[Int(id)].deviceIndex)
        return idx < deviceTable.count ? deviceTable[idx] : 0
    }

    @inline(__always)
    public func directFileCountUnlocked(of id: NodeID) -> Int {
        let di = nodes[Int(id)].dirIndex
        return di != NodeRecord.noDirMeta ? Int(dirMeta[Int(di)].directFileCount) : 0
    }

    @inline(__always)
    public func directFolderCountUnlocked(of id: NodeID) -> Int {
        let di = nodes[Int(id)].dirIndex
        return di != NodeRecord.noDirMeta ? Int(dirMeta[Int(di)].directFolderCount) : 0
    }

    @inline(__always)
    public func totalFileCountUnlocked(of id: NodeID) -> Int {
        let di = nodes[Int(id)].dirIndex
        return di != NodeRecord.noDirMeta ? Int(dirMeta[Int(di)].totalFileCount) : 0
    }

    @inline(__always)
    public func totalFolderCountUnlocked(of id: NodeID) -> Int {
        let di = nodes[Int(id)].dirIndex
        return di != NodeRecord.noDirMeta ? Int(dirMeta[Int(di)].totalFolderCount) : 0
    }

    @inline(__always)
    public func hasChildrenUnlocked(_ id: NodeID) -> Bool {
        nodes[Int(id)].firstChild != .invalid
    }

    @inline(__always)
    public func lowercaseExtensionUnlocked(of id: NodeID) -> String {
        let extId = Int(nodes[Int(id)].extId)
        return extId < extensionTable.count ? extensionTable[extId] : ""
    }

    @inline(__always)
    public func nameUnlocked(of id: NodeID) -> String {
        let rec = nodes[Int(id)]
        let len = Int(rec.nameLength)
        guard len > 0 else { return "" }
        let start = Int(rec.nameOffset)
        return namePool.withUnsafeBufferPointer { buf in
            let slice = UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: start), count: len)
            return String(decoding: slice, as: UTF8.self)
        }
    }

    /// Zero-allocation UTF-8 view of a node's name directly inside `namePool`.
    @inline(__always)
    public func withNameUTF8Unlocked<R>(of id: NodeID, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        let rec = nodes[Int(id)]
        let len = Int(rec.nameLength)
        let start = Int(rec.nameOffset)
        return namePool.withUnsafeBufferPointer { buf in
            let slice = UnsafeBufferPointer(
                start: len > 0 ? buf.baseAddress!.advanced(by: start) : nil,
                count: len
            )
            return body(slice)
        }
    }

    /// Checks whether node's name equals `targetUTF8` without allocating a `String`.
    @inline(__always)
    private func nameEqualsUTF8Unlocked(_ id: NodeID, _ target: [UInt8]) -> Bool {
        let rec = nodes[Int(id)]
        guard Int(rec.nameLength) == target.count else { return false }
        let start = Int(rec.nameOffset)
        return namePool.withUnsafeBufferPointer { pool in
            target.withUnsafeBufferPointer { tgt in
                guard let pBase = pool.baseAddress, let tBase = tgt.baseAddress else { return target.isEmpty }
                return memcmp(pBase.advanced(by: start), tBase, target.count) == 0
            }
        }
    }

    @inline(__always)
    public func forEachChildUnlocked(of id: NodeID, _ body: (NodeID) -> Void) {
        var child = nodes[Int(id)].firstChild
        while child != .invalid {
            let next = nodes[Int(child)].nextSibling
            body(child)
            child = next
        }
    }

    public func childrenArrayUnlocked(of id: NodeID) -> [NodeID] {
        var result: [NodeID] = []
        let di = nodes[Int(id)].dirIndex
        if di != NodeRecord.noDirMeta {
            let m = dirMeta[Int(di)]
            result.reserveCapacity(Int(m.directFileCount + m.directFolderCount))
        }
        var child = nodes[Int(id)].firstChild
        while child != .invalid {
            result.append(child)
            child = nodes[Int(child)].nextSibling
        }
        return result
    }

    /// Computes full POSIX path without storing duplicate paths across millions of nodes.
    public func fullPathUnlocked(of id: NodeID) -> String {
        if id == Self.rootId || nodes[Int(id)].isRoot {
            return rootPath
        }
        var components: [String] = []
        var cursor = id
        while cursor != .invalid {
            if nodes[Int(cursor)].isRoot { break }
            components.append(nameUnlocked(of: cursor))
            cursor = nodes[Int(cursor)].parent
        }
        components.reverse()
        if components.isEmpty { return rootPath }
        if rootPath == "/" {
            return "/" + components.joined(separator: "/")
        }
        return rootPath.hasSuffix("/")
            ? rootPath + components.joined(separator: "/")
            : rootPath + "/" + components.joined(separator: "/")
    }

    /// Inherits tag from parent folders when own tag is `.none`.
    public func effectiveTagUnlocked(of id: NodeID) -> TagColor {
        var cursor = id
        while cursor != .invalid {
            let t = nodes[Int(cursor)].tag
            if t != .none { return t }
            cursor = nodes[Int(cursor)].parent
        }
        return .none
    }

    /// Ancestor chain from root down to `id`.
    public func pathNodeIdsUnlocked(of id: NodeID) -> [NodeID] {
        var result: [NodeID] = []
        var cursor = id
        while cursor != .invalid {
            result.append(cursor)
            cursor = nodes[Int(cursor)].parent
        }
        result.reverse()
        return result
    }

    /// Checks whether `ancestor` is `id` or an ancestor of `id`.
    public func isDescendantUnlocked(_ id: NodeID, of ancestor: NodeID) -> Bool {
        var cursor = id
        while cursor != .invalid {
            if cursor == ancestor { return true }
            cursor = nodes[Int(cursor)].parent
        }
        return false
    }

    // MARK: - Active Blinking Side Table

    @inline(__always)
    public func blinkUntilUnlocked(of id: NodeID) -> TimeInterval {
        activeBlinks[id] ?? 0
    }

    @inline(__always)
    public func setBlinkUntilUnlocked(_ until: TimeInterval, for id: NodeID) {
        if until > 0 {
            if let existing = activeBlinks[id] {
                if until > existing { activeBlinks[id] = until }
            } else {
                activeBlinks[id] = until
            }
        }
    }

    public func pruneExpiredBlinksUnlocked(now: TimeInterval) {
        guard !activeBlinks.isEmpty else { return }
        activeBlinks = activeBlinks.filter { $0.value > now }
    }

    // MARK: - Path Lookup

    /// Finds a node by absolute path (caller must hold lock or use `findNodeId(atPath:)`).
    public func findNodeIdUnlocked(atPath path: String) -> NodeID? {
        let norm = Self.normalizePath(path)
        if norm == rootPath { return Self.rootId }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard norm.hasPrefix(prefix) else { return nil }
        let relative = String(norm.dropFirst(prefix.count))
        if relative.isEmpty { return Self.rootId }
        let parts = relative.split(separator: "/")
        var current = Self.rootId
        for part in parts {
            let targetBytes = Array(part.utf8)
            var found: NodeID = .invalid
            var child = nodes[Int(current)].firstChild
            while child != .invalid {
                if nameEqualsUTF8Unlocked(child, targetBytes) {
                    found = child
                    break
                }
                child = nodes[Int(child)].nextSibling
            }
            guard found != .invalid else { return nil }
            current = found
        }
        return current
    }

    public func findNodeId(atPath path: String) -> NodeID? {
        lock.lock()
        defer { lock.unlock() }
        return findNodeIdUnlocked(atPath: path)
    }

    /// Finds a direct child directory by exact name (used by `FSEventsMonitor`).
    public func findChildDirectoryUnlocked(named name: String, under parent: NodeID) -> NodeID? {
        let targetBytes = Array(name.utf8)
        var child = nodes[Int(parent)].firstChild
        while child != .invalid {
            if nodes[Int(child)].isDirectory && nameEqualsUTF8Unlocked(child, targetBytes) {
                return child
            }
            child = nodes[Int(child)].nextSibling
        }
        return nil
    }

    // MARK: - Volume & Scan Metadata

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

    // MARK: - Tree Mutations (must be called inside `withWriteLock`)

    /// Sets attributes, sizes, timestamps, inode, and device on a newly allocated node.
    @inline(__always)
    public func configureNodeUnlocked(
        _ id: NodeID,
        diskSize: UInt64,
        logicalSize: UInt64,
        xattrSize: UInt64 = 0,
        createdAt: TimeInterval = 0,
        modifiedAt: TimeInterval = 0,
        accessedAt: TimeInterval = 0,
        attributes: FileAttributes = [],
        inode: UInt64 = 0,
        deviceId: UInt64 = 0,
        tag: TagColor = .none,
        isScanned: Bool = false
    ) {
        let devIdx = deviceId != 0 ? internDeviceUnlocked(deviceId) : 0
        nodes[Int(id)].diskSize = diskSize
        nodes[Int(id)].logicalSize = logicalSize
        nodes[Int(id)].createdAt = NodeRecord.packTimestamp(createdAt)
        nodes[Int(id)].modifiedAt = NodeRecord.packTimestamp(modifiedAt)
        nodes[Int(id)].accessedAt = NodeRecord.packTimestamp(accessedAt)
        nodes[Int(id)].attributes = attributes
        nodes[Int(id)].inode = inode
        nodes[Int(id)].deviceIndex = devIdx
        nodes[Int(id)].tag = tag
        nodes[Int(id)].isScanned = isScanned
        if xattrSize > 0 {
            xattrSizes[id] = xattrSize
        }
    }

    /// Appends `child` to `parent`'s intrusive linked list WITHOUT propagating sizes (for bulk scanning).
    @inline(__always)
    public func linkChildRawUnlocked(_ child: NodeID, to parent: NodeID) {
        nodes[Int(child)].parent = parent
        nodes[Int(child)].nextSibling = .invalid
        let di = nodes[Int(parent)].dirIndex
        if di != NodeRecord.noDirMeta {
            let last = dirMeta[Int(di)].lastChild
            if last == .invalid {
                nodes[Int(parent)].firstChild = child
            } else {
                nodes[Int(last)].nextSibling = child
            }
            dirMeta[Int(di)].lastChild = child
        } else {
            // Fallback prepend if somehow no DirMeta
            nodes[Int(child)].nextSibling = nodes[Int(parent)].firstChild
            nodes[Int(parent)].firstChild = child
        }
    }

    /// Clears all children under `folderId` in preparation for a fresh scan. Must be called inside `withWriteLock`.
    public func clearSubtreeUnlocked(_ folderId: NodeID) {
        if folderId == Self.rootId {
            // Full reset: completely reclaim arena, namePool, and side tables!
            nodes.removeAll(keepingCapacity: false)
            dirMeta.removeAll(keepingCapacity: false)
            namePool.removeAll(keepingCapacity: false)
            freeNodeIds.removeAll(keepingCapacity: false)
            freeDirIndices.removeAll(keepingCapacity: false)
            xattrSizes.removeAll(keepingCapacity: false)
            activeBlinks.removeAll(keepingCapacity: false)
            scannedItemCount = 0

            nodes.reserveCapacity(4096)
            dirMeta.reserveCapacity(512)
            namePool.reserveCapacity(65_536)
            initRootNodeUnlocked()
            return
        }

        guard isValidUnlocked(folderId) else { return }
        let oldDisk = nodes[Int(folderId)].diskSize
        let oldLogical = nodes[Int(folderId)].logicalSize
        let oldFiles = totalFileCountUnlocked(of: folderId)
        let oldFolders = totalFolderCountUnlocked(of: folderId)

        var stack: [NodeID] = []
        var c = nodes[Int(folderId)].firstChild
        while c != .invalid {
            stack.append(c)
            c = nodes[Int(c)].nextSibling
        }

        while let n = stack.popLast() {
            var ch = nodes[Int(n)].firstChild
            while ch != .invalid {
                stack.append(ch)
                ch = nodes[Int(ch)].nextSibling
            }
            reclaimNodeSlotUnlocked(n)
        }

        nodes[Int(folderId)].firstChild = .invalid
        nodes[Int(folderId)].diskSize = 0
        nodes[Int(folderId)].logicalSize = 0
        nodes[Int(folderId)].isScanned = false
        let di = nodes[Int(folderId)].dirIndex
        if di != NodeRecord.noDirMeta {
            dirMeta[Int(di)] = DirMeta()
        }

        propagateSizeDeltaUnlocked(
            from: nodes[Int(folderId)].parent,
            diskDelta: -Int64(oldDisk),
            logicalDelta: -Int64(oldLogical),
            fileCountDelta: -oldFiles,
            folderCountDelta: -oldFolders
        )
    }

    private func reclaimNodeSlotUnlocked(_ id: NodeID) {
        let di = nodes[Int(id)].dirIndex
        if di != NodeRecord.noDirMeta {
            freeDirIndices.append(di)
        }
        nodes[Int(id)].isDeleted = true
        nodes[Int(id)].firstChild = .invalid
        nodes[Int(id)].nextSibling = .invalid
        nodes[Int(id)].dirIndex = NodeRecord.noDirMeta
        xattrSizes.removeValue(forKey: id)
        activeBlinks.removeValue(forKey: id)
        freeNodeIds.append(id)
    }

    /// Links `child` under `parent` and propagates its size & counts upward. Must be called inside `withWriteLock`.
    public func attachChildUnlocked(_ child: NodeID, to parent: NodeID, blinkDuration: TimeInterval = 0) {
        linkChildRawUnlocked(child, to: parent)
        let isDir = nodes[Int(child)].isDirectory
        let di = nodes[Int(parent)].dirIndex
        if di != NodeRecord.noDirMeta {
            if isDir {
                dirMeta[Int(di)].directFolderCount &+= 1
            } else {
                dirMeta[Int(di)].directFileCount &+= 1
            }
        }
        if blinkDuration > 0 {
            let until = Date().timeIntervalSince1970 + blinkDuration
            setBlinkUntilUnlocked(until, for: child)
            setBlinkUntilUnlocked(until, for: parent)
        }
        let childDisk = nodes[Int(child)].diskSize
        let childLogical = nodes[Int(child)].logicalSize
        let childFiles = isDir ? totalFileCountUnlocked(of: child) : 1
        let childFolders = isDir ? (1 + totalFolderCountUnlocked(of: child)) : 0
        propagateSizeDeltaUnlocked(
            from: parent,
            diskDelta: Int64(childDisk),
            logicalDelta: Int64(childLogical),
            fileCountDelta: childFiles,
            folderCountDelta: childFolders
        )
    }

    /// Removes `nodeId` from its parent and updates ancestor totals. Must be called inside `withWriteLock`.
    public func removeNodeUnlocked(_ nodeId: NodeID, blinkDuration: TimeInterval = 0) {
        guard isValidUnlocked(nodeId), !nodes[Int(nodeId)].isRoot else { return }
        let parent = nodes[Int(nodeId)].parent
        guard parent != .invalid else { return }

        // Unlink from parent's intrusive child list
        var prev: NodeID = .invalid
        var curr = nodes[Int(parent)].firstChild
        while curr != .invalid {
            if curr == nodeId {
                let next = nodes[Int(curr)].nextSibling
                if prev == .invalid {
                    nodes[Int(parent)].firstChild = next
                } else {
                    nodes[Int(prev)].nextSibling = next
                }
                let pdi = nodes[Int(parent)].dirIndex
                if pdi != NodeRecord.noDirMeta && dirMeta[Int(pdi)].lastChild == nodeId {
                    dirMeta[Int(pdi)].lastChild = prev
                }
                break
            }
            prev = curr
            curr = nodes[Int(curr)].nextSibling
        }

        let isDir = nodes[Int(nodeId)].isDirectory
        let pdi = nodes[Int(parent)].dirIndex
        if pdi != NodeRecord.noDirMeta {
            if isDir {
                if dirMeta[Int(pdi)].directFolderCount > 0 { dirMeta[Int(pdi)].directFolderCount -= 1 }
            } else {
                if dirMeta[Int(pdi)].directFileCount > 0 { dirMeta[Int(pdi)].directFileCount -= 1 }
            }
        }
        if blinkDuration > 0 {
            setBlinkUntilUnlocked(Date().timeIntervalSince1970 + blinkDuration, for: parent)
        }

        let disk = nodes[Int(nodeId)].diskSize
        let logical = nodes[Int(nodeId)].logicalSize
        let fCount = isDir ? totalFileCountUnlocked(of: nodeId) : 1
        let dCount = isDir ? (1 + totalFolderCountUnlocked(of: nodeId)) : 0

        var stack: [NodeID] = [nodeId]
        while let n = stack.popLast() {
            var ch = nodes[Int(n)].firstChild
            while ch != .invalid {
                stack.append(ch)
                ch = nodes[Int(ch)].nextSibling
            }
            reclaimNodeSlotUnlocked(n)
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
        _ nodeId: NodeID,
        newDiskSize: UInt64,
        newLogicalSize: UInt64,
        blinkDuration: TimeInterval = 0
    ) {
        let oldDisk = nodes[Int(nodeId)].diskSize
        let oldLogical = nodes[Int(nodeId)].logicalSize
        let diskDelta = Int64(bitPattern: newDiskSize &- oldDisk)
        let logicalDelta = Int64(bitPattern: newLogicalSize &- oldLogical)
        nodes[Int(nodeId)].diskSize = newDiskSize
        nodes[Int(nodeId)].logicalSize = newLogicalSize

        if blinkDuration > 0 {
            let until = Date().timeIntervalSince1970 + blinkDuration
            setBlinkUntilUnlocked(until, for: nodeId)
            var p = nodes[Int(nodeId)].parent
            while p != .invalid {
                setBlinkUntilUnlocked(until, for: p)
                p = nodes[Int(p)].parent
            }
        }
        propagateSizeDeltaUnlocked(
            from: nodes[Int(nodeId)].parent,
            diskDelta: diskDelta,
            logicalDelta: logicalDelta,
            fileCountDelta: 0,
            folderCountDelta: 0
        )
    }

    public func propagateSizeDeltaUnlocked(
        from start: NodeID,
        diskDelta: Int64,
        logicalDelta: Int64,
        fileCountDelta: Int,
        folderCountDelta: Int
    ) {
        var cursor = start
        while cursor != .invalid {
            let idx = Int(cursor)
            if diskDelta >= 0 {
                nodes[idx].diskSize &+= UInt64(diskDelta)
            } else {
                let sub = UInt64(-diskDelta)
                nodes[idx].diskSize = nodes[idx].diskSize > sub ? (nodes[idx].diskSize - sub) : 0
            }
            if logicalDelta >= 0 {
                nodes[idx].logicalSize &+= UInt64(logicalDelta)
            } else {
                let sub = UInt64(-logicalDelta)
                nodes[idx].logicalSize = nodes[idx].logicalSize > sub ? (nodes[idx].logicalSize - sub) : 0
            }
            let di = nodes[idx].dirIndex
            if di != NodeRecord.noDirMeta {
                let dmIdx = Int(di)
                let newF = Int(dirMeta[dmIdx].totalFileCount) + fileCountDelta
                let newD = Int(dirMeta[dmIdx].totalFolderCount) + folderCountDelta
                dirMeta[dmIdx].totalFileCount = UInt32(max(0, newF))
                dirMeta[dmIdx].totalFolderCount = UInt32(max(0, newD))
            }
            cursor = nodes[idx].parent
        }
    }

    /// Sets directory direct counts and marks it scanned (used by `FastScanner` batch attach).
    @inline(__always)
    public func setDirectoryCountsUnlocked(
        _ id: NodeID,
        directFiles: Int,
        directFolders: Int,
        isScanned: Bool = true
    ) {
        let di = nodes[Int(id)].dirIndex
        if di != NodeRecord.noDirMeta {
            dirMeta[Int(di)].directFileCount = UInt32(max(0, directFiles))
            dirMeta[Int(di)].directFolderCount = UInt32(max(0, directFolders))
        }
        nodes[Int(id)].isScanned = isScanned
    }

    /// Sets directory direct and total counts (used by `SnapshotCodec`).
    @inline(__always)
    public func setDirectoryAllCountsUnlocked(
        _ id: NodeID,
        directFiles: Int,
        directFolders: Int,
        totalFiles: Int,
        totalFolders: Int
    ) {
        let di = nodes[Int(id)].dirIndex
        if di != NodeRecord.noDirMeta {
            dirMeta[Int(di)].directFileCount = UInt32(max(0, directFiles))
            dirMeta[Int(di)].directFolderCount = UInt32(max(0, directFolders))
            dirMeta[Int(di)].totalFileCount = UInt32(max(0, totalFiles))
            dirMeta[Int(di)].totalFolderCount = UInt32(max(0, totalFolders))
        }
        nodes[Int(id)].isScanned = true
    }

    // MARK: - Tagging

    /// Toggles tag on a node (if already that tag, clears to `.none`).
    public func toggleTag(_ color: TagColor, on nodeId: NodeID) {
        withWriteLock {
            guard isValidUnlocked(nodeId) else { return }
            let cur = nodes[Int(nodeId)].tag
            nodes[Int(nodeId)].tag = (cur == color) ? .none : color
        }
    }

    /// Sets explicit tag on a node.
    public func setTag(_ color: TagColor, on nodeId: NodeID) {
        withWriteLock {
            guard isValidUnlocked(nodeId) else { return }
            nodes[Int(nodeId)].tag = color
        }
    }

    /// Clears tags on all nodes within the subtree rooted at `nodeId`.
    public func clearTags(under nodeId: NodeID) {
        withWriteLock {
            guard isValidUnlocked(nodeId) else { return }
            var stack: [NodeID] = [nodeId]
            while let cur = stack.popLast() {
                nodes[Int(cur)].tag = .none
                var ch = nodes[Int(cur)].firstChild
                while ch != .invalid {
                    stack.append(ch)
                    ch = nodes[Int(ch)].nextSibling
                }
            }
        }
    }

    // MARK: - Metrics

    /// Unaccounted / not-yet-scanned space on the volume (only meaningful on volume roots).
    public var unknownSpaceBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let rootDisk = nodes[Int(Self.rootId)].diskSize
        guard isVolumeRoot, volumeUsedBytes > rootDisk else { return 0 }
        return volumeUsedBytes - rootDisk
    }

    /// Progress fraction [0, 1] when scanning a volume root.
    public var scanProgressFraction: Double? {
        lock.lock()
        defer { lock.unlock() }
        guard isVolumeRoot, volumeUsedBytes > 0 else { return nil }
        let rootDisk = nodes[Int(Self.rootId)].diskSize
        return min(1.0, Double(rootDisk) / Double(volumeUsedBytes))
    }

    /// Approximate in-memory footprint of the flat arena in bytes (useful for diagnostics/tests).
    public var estimatedMemoryBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return nodes.count * MemoryLayout<NodeRecord>.stride
            + dirMeta.count * MemoryLayout<DirMeta>.stride
            + namePool.count
            + freeNodeIds.count * MemoryLayout<NodeID>.stride
            + freeDirIndices.count * MemoryLayout<UInt32>.stride
    }
}
