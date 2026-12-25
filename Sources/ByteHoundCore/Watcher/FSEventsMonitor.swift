import Foundation
import CoreServices
import Darwin

/// Real-time macOS `FSEvents` watcher that keeps a `DiskTree` synchronized with
/// external file creations, modifications, renames, and deletions.
///
/// Power & stability safeguards:
/// - **Pause / resume with journal catch-up**: when paused (screen locked, display asleep,
///   or all viewer windows hidden), the stream is stopped cleanly (0% CPU, 0 `fseventsd` wakeups)
///   and its `lastEventId` is saved. On resume, macOS replays missed events from `lastEventId`
///   so the tree catches up automatically without a full rescan.
/// - **Coalesced 1.5s latency (no `NoDefer`)**: prevents event storms from thrashing the tree or UI.
/// - **Mount & special-path filtering**: shares `FastScanner.shouldSkipSpecialPath` and stays
///   within `rootDev` on volume scans so `/System/Volumes/Data`, `/Volumes`, `/dev` never pollute the tree.
/// - **Batched locking**: performs all `lstat` calls outside the lock, then applies changes in one lock acquisition.
public final class FSEventsMonitor: @unchecked Sendable {
    private let tree: DiskTree
    private let configProvider: @Sendable () -> AppConfig
    private let shouldBlink: @Sendable () -> Bool
    private let onUpdate: @Sendable () -> Void

    private let queue = DispatchQueue(label: "com.bytehound.fsevents", qos: .utility)
    private let lock = NSLock()
    private var streamRef: FSEventStreamRef?
    private var _isRunning = false
    private var _isPaused = false
    private var _lastEventId: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    private var _rootDev: UInt64?
    private let realRootPath: String

    public init(
        tree: DiskTree,
        configProvider: @escaping @Sendable () -> AppConfig = { ConfigStore.shared.config },
        shouldBlink: @escaping @Sendable () -> Bool = { true },
        onUpdate: @escaping @Sendable () -> Void = {}
    ) {
        self.tree = tree
        self.configProvider = configProvider
        self.shouldBlink = shouldBlink
        self.onUpdate = onUpdate
        self.realRootPath = URL(fileURLWithPath: tree.rootPath).resolvingSymlinksInPath().path

        var st = stat()
        if lstat(self.realRootPath, &st) == 0 {
            self._rootDev = UInt64(bitPattern: Int64(st.st_dev))
        }
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.withLock { _isRunning }
    }

    public var isPaused: Bool {
        lock.withLock { _isPaused }
    }

    /// Captures the current system FSEvents journal cursor (called right before a master scan starts).
    public static func currentEventId() -> FSEventStreamEventId {
        FSEventsGetCurrentEventId()
    }

    /// Starts watching from `since` (or the saved `lastEventId` if omitted).
    public func start(since eventId: FSEventStreamEventId? = nil) {
        guard !tree.isSnapshot else { return }
        let startId: FSEventStreamEventId? = lock.withLock {
            if let eventId {
                _lastEventId = eventId
            } else if _lastEventId == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                _lastEventId = FSEventsGetCurrentEventId()
            }
            if _isRunning { return nil }
            _isRunning = true
            _isPaused = false
            return _lastEventId
        }
        guard let sinceId = startId else { return }
        openStream(since: sinceId)
    }

    /// Stops the live stream while remembering `lastEventId` so `resume()` catches up seamlessly.
    public func pause() {
        let streamToStop: FSEventStreamRef? = lock.withLock {
            guard _isRunning else {
                if _lastEventId == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                    _lastEventId = FSEventsGetCurrentEventId()
                }
                _isPaused = true
                return nil
            }
            if let stream = streamRef {
                let latest = FSEventStreamGetLatestEventId(stream)
                if latest != 0 && latest != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                    _lastEventId = latest
                } else if _lastEventId == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                    _lastEventId = FSEventsGetCurrentEventId()
                }
            }
            _isRunning = false
            _isPaused = true
            let s = streamRef
            streamRef = nil
            return s
        }
        if let s = streamToStop {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }

    /// Resumes watching from the saved `lastEventId` so all filesystem changes during pause are caught up.
    public func resume() {
        guard !tree.isSnapshot else { return }
        let cfg = configProvider()
        guard cfg.enableFSEvents else { return }
        let resumeId: FSEventStreamEventId? = lock.withLock {
            if _isRunning {
                _isPaused = false
                return nil
            }
            _isRunning = true
            _isPaused = false
            return _lastEventId
        }
        guard let sinceId = resumeId else { return }
        openStream(since: sinceId)
    }

    /// Permanently stops the stream (called on teardown).
    public func stop() {
        let streamToStop: FSEventStreamRef? = lock.withLock {
            _isRunning = false
            _isPaused = false
            let s = streamRef
            streamRef = nil
            return s
        }
        if let s = streamToStop {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }

    private func openStream(since sinceId: FSEventStreamEventId) {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let pathsToWatch = [realRootPath] as CFArray
        // Note: intentionally omit kFSEventStreamCreateFlagNoDefer so macOS coalesces bursts naturally.
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagIgnoreSelf
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, clientInfo, numEvents, eventPaths, eventFlags, eventIds in
                guard let clientInfo else { return }
                let monitor = Unmanaged<FSEventsMonitor>.fromOpaque(clientInfo).takeUnretainedValue()
                guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
                let flagsBuf = UnsafeBufferPointer(start: eventFlags, count: numEvents)
                let idsBuf = UnsafeBufferPointer(start: eventIds, count: numEvents)
                monitor.handleEvents(paths: paths, flags: Array(flagsBuf), eventIds: Array(idsBuf))
            },
            &context,
            pathsToWatch,
            sinceId,
            1.5, // Coalesce bursts over 1.5 seconds instead of 0.25s
            flags
        ) else {
            lock.withLock { _isRunning = false }
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)

        let stillRunning: Bool = lock.withLock {
            if _isRunning {
                self.streamRef = stream
                return true
            }
            return false
        }
        if !stillRunning {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private enum PendingChange {
        case upsert(
            path: String,
            isDirectory: Bool,
            diskSize: UInt64,
            logicalSize: UInt64,
            xattrSize: UInt64,
            createdAt: TimeInterval,
            modifiedAt: TimeInterval,
            accessedAt: TimeInterval,
            attributes: FileAttributes,
            inode: UInt64,
            dev: UInt64
        )
        case remove(path: String)
    }

    private func handleEvents(
        paths: [String],
        flags: [FSEventStreamEventFlags],
        eventIds: [FSEventStreamEventId]
    ) {
        if let maxId = eventIds.max(), maxId != 0, maxId != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
            lock.withLock {
                if _lastEventId == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) || maxId > _lastEventId {
                    _lastEventId = maxId
                }
            }
        }

        let cfg = configProvider()
        guard cfg.enableFSEvents else { return }
        let allowBlink = cfg.enableFlashing && shouldBlink()
        let blinkDuration: TimeInterval = allowBlink ? 0.65 : 0.0
        let scanXattr = cfg.scanExtendedAttributes
        let stayOnSameDevice = tree.isVolumeRoot
        let expectedDev = _rootDev
        let rootPrefix = tree.rootPath == "/" ? "/" : tree.rootPath + "/"
        let realRootPrefix = realRootPath == "/" ? "/" : realRootPath + "/"

        // Deduplicate paths within this batch & perform all lstat() calls OUTSIDE DiskTree's lock
        var seen = Set<String>()
        seen.reserveCapacity(paths.count)
        var pending: [PendingChange] = []
        pending.reserveCapacity(paths.count)

        for (index, rawPath) in paths.enumerated() {
            let flag = index < flags.count ? flags[index] : 0
            // Ignore synthetic history-done / mount marker events
            if (flag & UInt32(kFSEventStreamEventFlagHistoryDone)) != 0 { continue }

            var normPath = DiskTree.normalizePath(rawPath)
            // Remap resolved symlink prefix (e.g. /private/var -> /var) back to tree.rootPath
            if realRootPath != tree.rootPath {
                if normPath == realRootPath {
                    normPath = tree.rootPath
                } else if normPath.hasPrefix(realRootPrefix) {
                    let rel = String(normPath.dropFirst(realRootPrefix.count))
                    normPath = rootPrefix + rel
                }
            }
            guard normPath == tree.rootPath || normPath.hasPrefix(rootPrefix) else { continue }
            if FastScanner.shouldSkipSpecialPath(normPath, rootPath: tree.rootPath) { continue }
            guard seen.insert(normPath).inserted else { continue }

            let isRemoved = (flag & UInt32(kFSEventStreamEventFlagItemRemoved)) != 0

            if let statInfo = FastScanner.statSingleItem(at: normPath, scanXattr: scanXattr) {
                if stayOnSameDevice, let expectedDev, statInfo.dev != expectedDev {
                    continue
                }
                pending.append(.upsert(
                    path: normPath,
                    isDirectory: statInfo.isDirectory,
                    diskSize: statInfo.diskSize,
                    logicalSize: statInfo.logicalSize,
                    xattrSize: statInfo.xattrSize,
                    createdAt: statInfo.createdAt,
                    modifiedAt: statInfo.modifiedAt,
                    accessedAt: statInfo.accessedAt,
                    attributes: statInfo.attributes,
                    inode: statInfo.inode,
                    dev: statInfo.dev
                ))
            } else if isRemoved || !FileManager.default.fileExists(atPath: normPath) {
                pending.append(.remove(path: normPath))
            }
        }

        guard !pending.isEmpty else { return }

        // Apply the entire batch in a single write lock acquisition
        var changed = false
        tree.withWriteLock {
            let now = Date().timeIntervalSince1970
            tree.pruneExpiredBlinksUnlocked(now: now)

            for item in pending {
                switch item {
                case .remove(let path):
                    if let existing = tree.findNodeIdUnlocked(atPath: path), existing != DiskTree.rootId {
                        tree.removeNodeUnlocked(existing, blinkDuration: blinkDuration)
                        changed = true
                    }

                case .upsert(
                    let path, let isDir, let diskSize, let logicalSize, let xattrSize,
                    let createdAt, let modifiedAt, let accessedAt, let attributes, let inode, let dev
                ):
                    if let existing = tree.findNodeIdUnlocked(atPath: path) {
                        if !tree.isDirectoryUnlocked(existing) && !isDir {
                            let idx = Int(existing)
                            let oldDisk = tree.nodes[idx].diskSize
                            let oldLogical = tree.nodes[idx].logicalSize
                            tree.nodes[idx].modifiedAt = NodeRecord.packTimestamp(modifiedAt)
                            tree.nodes[idx].accessedAt = NodeRecord.packTimestamp(accessedAt)
                            tree.nodes[idx].attributes = attributes
                            tree.setXattrSizeUnlocked(xattrSize, for: existing)
                            if oldDisk != diskSize || oldLogical != logicalSize {
                                tree.updateFileSizesUnlocked(
                                    existing,
                                    newDiskSize: diskSize,
                                    newLogicalSize: logicalSize,
                                    blinkDuration: blinkDuration
                                )
                                changed = true
                            }
                        }
                        continue
                    }

                    let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
                    guard let parentId = ensureParentUnlocked(atPath: parentPath) else { continue }
                    let name = URL(fileURLWithPath: path).lastPathComponent
                    guard !name.isEmpty else { continue }
                    let newId = tree.allocateNodeUnlocked(name: name, isDirectory: isDir, parent: parentId)
                    tree.configureNodeUnlocked(
                        newId,
                        diskSize: diskSize,
                        logicalSize: logicalSize,
                        xattrSize: xattrSize,
                        createdAt: createdAt,
                        modifiedAt: modifiedAt,
                        accessedAt: accessedAt,
                        attributes: attributes,
                        inode: inode,
                        deviceId: dev
                    )
                    tree.attachChildUnlocked(newId, to: parentId, blinkDuration: blinkDuration)
                    changed = true
                }
            }
        }

        if changed {
            if let cap = VolumeInfo.capacity(forPath: tree.rootPath) {
                tree.updateVolumeMetrics(total: cap.total, available: cap.available)
            }
            onUpdate()
        }
    }

    private func ensureParentUnlocked(atPath path: String) -> NodeID? {
        let norm = DiskTree.normalizePath(path)
        if let found = tree.findNodeIdUnlocked(atPath: norm) {
            return found
        }
        let prefix = tree.rootPath == "/" ? "/" : tree.rootPath + "/"
        guard norm.hasPrefix(prefix) else { return nil }
        let relative = String(norm.dropFirst(prefix.count))
        let parts = relative.split(separator: "/").map(String.init)
        var current = DiskTree.rootId
        for part in parts {
            if let next = tree.findChildDirectoryUnlocked(named: part, under: current) {
                current = next
            } else {
                let dirId = tree.allocateNodeUnlocked(name: part, isDirectory: true, parent: current)
                tree.attachChildUnlocked(dirId, to: current)
                current = dirId
            }
        }
        return current
    }
}
