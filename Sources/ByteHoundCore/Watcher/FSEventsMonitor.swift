import Foundation
import CoreServices
import os

/// Real-time macOS `FSEvents` watcher that keeps a `DiskTree` continuously synchronized
/// with external file creations, modifications, renames, and deletions — triggering
/// SpaceSniffer's signature blinking feedback.
public final class FSEventsMonitor: @unchecked Sendable {
    private let tree: DiskTree
    private let configProvider: @Sendable () -> AppConfig
    private let onUpdate: @Sendable () -> Void

    private let queue = DispatchQueue(label: "com.bytehound.fsevents", qos: .utility)
    private let lock = OSAllocatedUnfairLock()
    private var streamRef: FSEventStreamRef?
    private var _isRunning = false

    public init(
        tree: DiskTree,
        configProvider: @escaping @Sendable () -> AppConfig = { ConfigStore.shared.config },
        onUpdate: @escaping @Sendable () -> Void = {}
    ) {
        self.tree = tree
        self.configProvider = configProvider
        self.onUpdate = onUpdate
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.withLock { _isRunning }
    }

    public func start() {
        guard !tree.isSnapshot else { return }
        let shouldStart = lock.withLock { () -> Bool in
            if _isRunning { return false }
            _isRunning = true
            return true
        }
        guard shouldStart else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let pathsToWatch = [tree.rootPath] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagIgnoreSelf
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, clientInfo, numEvents, eventPaths, eventFlags, _ in
                guard let clientInfo else { return }
                let monitor = Unmanaged<FSEventsMonitor>.fromOpaque(clientInfo).takeUnretainedValue()
                guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
                let flagsBuf = UnsafeBufferPointer(start: eventFlags, count: numEvents)
                monitor.handleEvents(paths: paths, flags: Array(flagsBuf))
            },
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else {
            lock.withLock { _isRunning = false }
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        lock.lock()
        self.streamRef = stream
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        _isRunning = false
        let stream = streamRef
        streamRef = nil
        lock.unlock()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func handleEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
        let cfg = configProvider()
        guard cfg.enableFSEvents else { return }
        let blinkDuration: TimeInterval = cfg.enableFlashing ? 0.75 : 0.0
        let scanXattr = cfg.scanExtendedAttributes
        var changed = false

        for (index, rawPath) in paths.enumerated() {
            let normPath = DiskTree.normalizePath(rawPath)
            guard normPath == tree.rootPath
                || normPath.hasPrefix(tree.rootPath == "/" ? "/" : tree.rootPath + "/") else {
                continue
            }

            let flag = index < flags.count ? flags[index] : 0
            let isRemoved = (flag & UInt32(kFSEventStreamEventFlagItemRemoved)) != 0

            // Check live state on disk (never hydrates dataless files)
            if let statInfo = FastScanner.statSingleItem(at: normPath, scanXattr: scanXattr) {
                if applyCreateOrModify(
                    path: normPath,
                    info: statInfo,
                    blinkDuration: blinkDuration
                ) {
                    changed = true
                }
            } else if isRemoved || !FileManager.default.fileExists(atPath: normPath) {
                if applyRemove(path: normPath, blinkDuration: blinkDuration) {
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

    private func applyRemove(path: String, blinkDuration: TimeInterval) -> Bool {
        var didChange = false
        tree.withWriteLock {
            if let existing = tree.findNodeUnlocked(atPath: path), !existing.isRoot {
                tree.removeNodeUnlocked(existing, blinkDuration: blinkDuration)
                didChange = true
            }
        }
        return didChange
    }

    private func applyCreateOrModify(
        path: String,
        info: (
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
        ),
        blinkDuration: TimeInterval
    ) -> Bool {
        var didChange = false
        tree.withWriteLock {
            if let existing = tree.findNodeUnlocked(atPath: path) {
                if !existing.isDirectory && !info.isDirectory {
                    existing.modifiedAt = info.modifiedAt
                    existing.accessedAt = info.accessedAt
                    existing.attributes = info.attributes
                    existing.xattrSize = info.xattrSize
                    tree.updateFileSizesUnlocked(
                        existing,
                        newDiskSize: info.diskSize,
                        newLogicalSize: info.logicalSize,
                        blinkDuration: blinkDuration
                    )
                    didChange = true
                }
                return
            }

            // Ensure parent chain exists inside the tree
            let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
            guard let parentNode = ensureParentUnlocked(atPath: parentPath) else { return }
            let name = URL(fileURLWithPath: path).lastPathComponent
            let newNode = tree.allocateNode(name: name, isDirectory: info.isDirectory, parent: parentNode)
            newNode.diskSize = info.diskSize
            newNode.logicalSize = info.logicalSize
            newNode.xattrSize = info.xattrSize
            newNode.createdAt = info.createdAt
            newNode.modifiedAt = info.modifiedAt
            newNode.accessedAt = info.accessedAt
            newNode.attributes = info.attributes
            newNode.inode = info.inode
            newNode.deviceId = info.dev
            tree.attachChildUnlocked(newNode, to: parentNode, blinkDuration: blinkDuration)
            didChange = true
        }
        return didChange
    }

    private func ensureParentUnlocked(atPath path: String) -> FileNode? {
        let norm = DiskTree.normalizePath(path)
        if let found = tree.findNodeUnlocked(atPath: norm) {
            return found
        }
        let prefix = tree.rootPath == "/" ? "/" : tree.rootPath + "/"
        guard norm.hasPrefix(prefix) else { return nil }
        let relative = String(norm.dropFirst(prefix.count))
        let parts = relative.split(separator: "/").map(String.init)
        var current = tree.root
        for part in parts {
            if let next = current.children.first(where: { $0.name == part && $0.isDirectory }) {
                current = next
            } else {
                let dirNode = tree.allocateNode(name: part, isDirectory: true, parent: current)
                tree.attachChildUnlocked(dirNode, to: current)
                current = dirNode
            }
        }
        return current
    }
}
