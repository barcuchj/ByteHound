import Foundation

/// Live shared scan session combining a `DiskTree`, its `FastScanner`, and its `FSEventsMonitor`.
/// Multiple windows observing the same path (or a subpath of an already-scanned volume) share
/// one `ScanSession` — SpaceSniffer's Smart Cache architecture.
public final class ScanSession: @unchecked Sendable {
    public let id = UUID()
    public let tree: DiskTree
    public let scanner: FastScanner
    public let watcher: FSEventsMonitor?

    public static let didUpdateNotification = Notification.Name("ByteHoundScanSessionDidUpdate")
    public static let didCompleteNotification = Notification.Name("ByteHoundScanSessionDidComplete")

    private let refCountLock = NSLock()
    private var viewerCount: Int = 0

    public init(tree: DiskTree, configProvider: @escaping @Sendable () -> AppConfig = { ConfigStore.shared.config }) {
        self.tree = tree
        let sessionId = self.id

        self.scanner = FastScanner(
            tree: tree,
            configProvider: configProvider,
            onUpdate: {
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: sessionId)
            },
            onComplete: { completedNormally in
                NotificationCenter.default.post(
                    name: Self.didCompleteNotification,
                    object: sessionId,
                    userInfo: ["completed": completedNormally]
                )
            }
        )

        if !tree.isSnapshot {
            self.watcher = FSEventsMonitor(
                tree: tree,
                configProvider: configProvider,
                onUpdate: {
                    NotificationCenter.default.post(name: Self.didUpdateNotification, object: sessionId)
                }
            )
        } else {
            self.watcher = nil
        }
    }

    public func retainViewer() {
        refCountLock.withLock { viewerCount += 1 }
    }

    /// Returns true if no viewers remain and the session can be torn down.
    public func releaseViewer() -> Bool {
        let remaining = refCountLock.withLock { () -> Int in
            viewerCount = max(0, viewerCount - 1)
            return viewerCount
        }
        if remaining == 0 {
            scanner.stopMasterScan()
            scanner.stopSubScan()
            watcher?.stop()
            return true
        }
        return false
    }

    public func startIfNeeded() {
        guard !tree.isSnapshot else { return }
        if ConfigStore.shared.config.enableFSEvents {
            watcher?.start()
        }
        if tree.scanState == .idle {
            scanner.startMasterScan()
        }
    }

    public func restartMasterScan() {
        guard !tree.isSnapshot else { return }
        if scanner.isScanning {
            scanner.stopMasterScan()
        } else {
            scanner.startMasterScan()
        }
    }

    public func toggleSubScan(on node: FileNode) {
        guard !tree.isSnapshot else { return }
        if scanner.isSubScanning {
            scanner.stopSubScan()
        } else {
            scanner.startSubScan(on: node)
        }
    }
}

/// Global registry of live scan sessions implementing SpaceSniffer's Smart Cache:
/// Opening the same path twice (e.g. for the "shopping cart" tag workflow or parallel filters)
/// reuses the single live `DiskTree` without scanning the disk twice.
public final class ScanSessionManager: @unchecked Sendable {
    public static let shared = ScanSessionManager()

    private let lock = NSLock()
    private var liveSessionsByRoot: [String: ScanSession] = [:]

    public func acquireSession(forPath rawPath: String) -> (session: ScanSession, initialFocusPath: String) {
        let normPath = DiskTree.normalizePath(rawPath)

        // Reuse an exact existing session OR an enclosing parent volume/folder session if already active
        let existing: ScanSession? = lock.withLock {
            if let exact = liveSessionsByRoot[normPath] {
                exact.retainViewer()
                return exact
            }
            // Check if a parent session already covers this path (e.g. `/` or `/Users/me`)
            for (root, sess) in liveSessionsByRoot {
                let prefix = root == "/" ? "/" : root + "/"
                if normPath.hasPrefix(prefix) {
                    sess.retainViewer()
                    return sess
                }
            }
            return nil
        }

        if let existing {
            return (existing, normPath)
        }

        let cap = VolumeInfo.capacity(forPath: normPath)
        let isVolRoot = cap?.isVolumeRoot ?? (normPath == "/")
        let tree = DiskTree(rootPath: normPath, isVolumeRoot: isVolRoot)
        if let cap {
            tree.updateVolumeMetrics(total: cap.total, available: cap.available)
        }
        let session = ScanSession(tree: tree)
        session.retainViewer()
        lock.withLock {
            liveSessionsByRoot[normPath] = session
        }
        session.startIfNeeded()
        return (session, normPath)
    }

    public func createSnapshotSession(tree: DiskTree) -> ScanSession {
        let session = ScanSession(tree: tree)
        session.retainViewer()
        return session
    }

    public func releaseSession(_ session: ScanSession) {
        if session.releaseViewer() {
            lock.withLock {
                if liveSessionsByRoot[session.tree.rootPath]?.id == session.id {
                    liveSessionsByRoot.removeValue(forKey: session.tree.rootPath)
                }
            }
        }
    }
}
