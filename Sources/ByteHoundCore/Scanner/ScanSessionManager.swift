import Foundation
import CoreServices

/// Live shared scan session combining a `DiskTree`, its `FastScanner`, and its `FSEventsMonitor`.
/// Multiple windows observing the same path (or a subpath of an already-scanned volume) share
/// one `ScanSession` — SpaceSniffer's Smart Cache architecture.
///
/// Lifecycle improvements:
/// - Records the `FSEvents` cursor right before the master scan starts, and only begins live watching
///   *after* the initial master scan completes (so the watcher never contends with the scanner).
/// - Automatically pauses `FSEventsMonitor` when the system is locked/asleep or all viewer windows
///   are hidden/occluded, and resumes from `lastEventId` when a window becomes visible again.
public final class ScanSession: @unchecked Sendable {
    public let id = UUID()
    public let tree: DiskTree
    public private(set) var scanner: FastScanner!
    public private(set) var watcher: FSEventsMonitor?

    public static let didUpdateNotification = Notification.Name("ByteHoundScanSessionDidUpdate")
    public static let didCompleteNotification = Notification.Name("ByteHoundScanSessionDidComplete")
    public static let didUpdateDuplicatesNotification = Notification.Name("ByteHoundScanSessionDidUpdateDuplicates")

    private let stateLock = NSLock()
    private var viewerCount: Int = 0
    private var visibleViewers: Set<UUID> = []
    private var isSystemPaused: Bool = false
    private var baselineEventId: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    private var watcherStartedOnce: Bool = false
    private var _duplicateResult: DuplicateScanResult?
    private var _duplicateRevision: UInt64 = 0
    private let configProvider: @Sendable () -> AppConfig

    public init(tree: DiskTree, configProvider: @escaping @Sendable () -> AppConfig = { ConfigStore.shared.config }) {
        self.tree = tree
        self.configProvider = configProvider
        let sessionId = self.id

        self.scanner = FastScanner(
            tree: tree,
            configProvider: configProvider,
            onUpdate: {
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: sessionId)
            },
            onComplete: { [weak self] completedNormally in
                if completedNormally {
                    self?.handleMasterScanCompleted()
                }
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
                shouldBlink: { [weak self] in
                    guard let self else { return false }
                    return self.stateLock.withLock { !self.isSystemPaused && !self.visibleViewers.isEmpty }
                },
                onUpdate: {
                    NotificationCenter.default.post(name: Self.didUpdateNotification, object: sessionId)
                }
            )
        } else {
            self.watcher = nil
        }
    }

    public func retainViewer() {
        stateLock.withLock { viewerCount += 1 }
    }

    /// Tracks whether a specific window viewing this session is currently visible (not occluded/minimized).
    public func setViewerVisible(_ visible: Bool, viewerId: UUID) {
        stateLock.withLock {
            if visible {
                visibleViewers.insert(viewerId)
            } else {
                visibleViewers.remove(viewerId)
            }
        }
        reconcileWatcherState()
    }

    /// Called by `ScanSessionManager` when macOS locks screen, sleeps display, or wakes/unlocks.
    internal func setSystemPaused(_ paused: Bool) {
        stateLock.withLock {
            isSystemPaused = paused
        }
        reconcileWatcherState()
    }

    /// Returns true if no viewers remain and the session can be torn down.
    public func releaseViewer(viewerId: UUID? = nil) -> Bool {
        let remaining = stateLock.withLock { () -> Int in
            if let viewerId {
                visibleViewers.remove(viewerId)
            }
            viewerCount = max(0, viewerCount - 1)
            return viewerCount
        }
        if remaining == 0 {
            scanner.stopMasterScan()
            scanner.stopSubScan()
            watcher?.stop()
            return true
        }
        reconcileWatcherState()
        return false
    }

    public func startIfNeeded() {
        guard !tree.isSnapshot else { return }
        if tree.scanState == .idle {
            stateLock.withLock {
                baselineEventId = FSEventsMonitor.currentEventId()
                watcherStartedOnce = false
            }
            scanner.startMasterScan()
        } else if tree.scanState == .completed {
            reconcileWatcherState()
        }
    }

    public func restartMasterScan() {
        guard !tree.isSnapshot else { return }
        if scanner.isScanning {
            scanner.stopMasterScan()
        } else {
            watcher?.stop()
            stateLock.withLock {
                baselineEventId = FSEventsMonitor.currentEventId()
                watcherStartedOnce = false
            }
            scanner.startMasterScan()
        }
    }

    public func toggleSubScan(on nodeId: NodeID) {
        guard !tree.isSnapshot else { return }
        if scanner.isSubScanning {
            scanner.stopSubScan()
        } else {
            scanner.startSubScan(on: nodeId)
        }
    }

    // MARK: - Shared Duplicate Results (powers `:dup` filter across views)

    public var duplicateResult: DuplicateScanResult? {
        stateLock.withLock { _duplicateResult }
    }

    public var duplicateNodeIds: Set<NodeID> {
        stateLock.withLock { _duplicateResult?.duplicateNodeIds ?? [] }
    }

    public var duplicateRevision: UInt64 {
        stateLock.withLock { _duplicateRevision }
    }

    public func setDuplicateResult(_ result: DuplicateScanResult?) {
        stateLock.withLock {
            _duplicateResult = result
            _duplicateRevision &+= 1
        }
        NotificationCenter.default.post(name: Self.didUpdateDuplicatesNotification, object: id)
    }

    private func handleMasterScanCompleted() {
        reconcileWatcherState()
    }

    /// Starts, pauses, or resumes `FSEventsMonitor` based on scan state, config, system sleep/lock, and window visibility.
    public func reconcileWatcherState() {
        guard !tree.isSnapshot, let watcher else { return }
        guard configProvider().enableFSEvents else {
            watcher.stop()
            return
        }
        // Wait until the initial master scan finishes before starting live FSEvents
        guard tree.scanState == .completed else { return }

        let (shouldBeActive, startEventId, needsInitialStart) = stateLock.withLock { () -> (Bool, FSEventStreamEventId, Bool) in
            let active = !isSystemPaused && !visibleViewers.isEmpty
            let initial = !watcherStartedOnce
            if active && initial {
                watcherStartedOnce = true
            }
            return (active, baselineEventId, initial)
        }

        if shouldBeActive {
            if needsInitialStart {
                watcher.start(since: startEventId)
            } else {
                watcher.resume()
            }
        } else {
            if watcher.isRunning {
                watcher.pause()
            } else if needsInitialStart {
                // Keep baselineEventId ready so the first resume catches up from the end of the master scan
                watcher.pause()
            }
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
    private var isSystemPaused: Bool = false

    public func acquireSession(forPath rawPath: String) -> (session: ScanSession, initialFocusPath: String) {
        let normPath = DiskTree.normalizePath(rawPath)

        // Reuse an exact existing session OR an enclosing parent volume/folder session if already active
        let existing: ScanSession? = lock.withLock {
            if let exact = liveSessionsByRoot[normPath] {
                exact.retainViewer()
                return exact
            }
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
        let paused = lock.withLock { () -> Bool in
            liveSessionsByRoot[normPath] = session
            return isSystemPaused
        }
        session.setSystemPaused(paused)
        session.startIfNeeded()
        return (session, normPath)
    }

    public func createSnapshotSession(tree: DiskTree) -> ScanSession {
        let session = ScanSession(tree: tree)
        session.retainViewer()
        return session
    }

    public func releaseSession(_ session: ScanSession, viewerId: UUID? = nil) {
        if session.releaseViewer(viewerId: viewerId) {
            lock.withLock {
                if liveSessionsByRoot[session.tree.rootPath]?.id == session.id {
                    liveSessionsByRoot.removeValue(forKey: session.tree.rootPath)
                }
            }
        }
    }

    /// Pauses or resumes `FSEvents` across all live sessions (invoked on screen lock / display sleep / wake).
    public func setSystemPaused(_ paused: Bool) {
        let sessions: [ScanSession] = lock.withLock {
            isSystemPaused = paused
            return Array(liveSessionsByRoot.values)
        }
        for s in sessions {
            s.setSystemPaused(paused)
        }
    }
}
