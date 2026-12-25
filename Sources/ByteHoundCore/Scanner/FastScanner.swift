import Foundation
import Darwin

/// High-performance, cloud-safe macOS filesystem scanner powered by `getattrlistbulk`.
///
/// Key macOS safety & accuracy guarantees:
/// - **Zero cloud hydration**: detects `SF_DATALESS` (0x40000000) directly from `ATTR_CMN_FLAGS`
///   without opening files or calling `listxattr` on cloud placeholders (iCloud Drive, OneDrive,
///   Google Drive, Dropbox via macOS FileProvider). Dataless files report `diskSize = 0` and
///   `.offline` attribute while keeping their `logicalSize`.
/// - **APFS firmlink & mount-boundary safety**: skips `/System/Volumes/Data`, `/dev`, `/Volumes`
///   when scanning `/`, and stays within the starting device (`st_dev`) on volume scans so mounted
///   external/cloud volumes are never double-counted or recursively looped.
/// - **Hardlink deduplication**: tracks `(dev, inode)` for files with `linkCount > 1` so hardlinks
///   don't inflate total disk usage.
/// - **O(1) worker queue**: uses a head-index queue instead of `Array.removeFirst()` to eliminate
///   O(n) `memmove` overhead on large directory trees.
public final class FastScanner: @unchecked Sendable {
    // BSD flag for dataless / cloud-only FileProvider placeholders (macOS 10.15+)
    private static let sfDataless: UInt32 = 0x4000_0000
    // UF_COMPRESSED (HFS+/APFS transparent compression)
    private static let ufCompressed: UInt32 = 0x0000_0020

    private let tree: DiskTree
    private let configProvider: @Sendable () -> AppConfig

    private let stateLock = NSLock()
    private var _isCancelled = false
    private var _isSubScanCancelled = false
    private var _masterRunning = false
    private var _subScanRunning = false
    private var _seenHardlinks: Set<InodeKey> = []

    private let onUpdate: @Sendable () -> Void
    private let onComplete: @Sendable (Bool) -> Void

    private struct InodeKey: Hashable {
        let dev: UInt64
        let inode: UInt64
    }

    public init(
        tree: DiskTree,
        configProvider: @escaping @Sendable () -> AppConfig = { ConfigStore.shared.config },
        onUpdate: @escaping @Sendable () -> Void = {},
        onComplete: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.tree = tree
        self.configProvider = configProvider
        self.onUpdate = onUpdate
        self.onComplete = onComplete
    }

    public var isScanning: Bool {
        stateLock.withLock { _masterRunning }
    }

    public var isSubScanning: Bool {
        stateLock.withLock { _subScanRunning }
    }

    public func startMasterScan() {
        let canStart = stateLock.withLock { () -> Bool in
            if _masterRunning { return false }
            _masterRunning = true
            _isCancelled = false
            _seenHardlinks.removeAll(keepingCapacity: true)
            return true
        }
        guard canStart else { return }

        tree.setScanState(.scanning)
        refreshVolumeMetrics()

        tree.withWriteLock {
            tree.clearSubtreeUnlocked(DiskTree.rootId)
        }
        onUpdate()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.runConcurrentScan(
                startNodeId: DiskTree.rootId,
                startPath: self.tree.rootPath,
                isSubScan: false,
                checkCancelled: { self.stateLock.withLock { self._isCancelled } }
            )
            let cancelled = self.stateLock.withLock { () -> Bool in
                self._masterRunning = false
                self._seenHardlinks.removeAll(keepingCapacity: false)
                return self._isCancelled
            }
            self.refreshVolumeMetrics()
            self.tree.setScanState(cancelled ? .stopped : .completed)
            self.onUpdate()
            self.onComplete(!cancelled)
        }
    }

    public func stopMasterScan() {
        stateLock.withLock { _isCancelled = true }
    }

    /// Launches a high-priority secondary scan focused on a zoomed directory, even while master scan runs.
    public func startSubScan(on nodeId: NodeID) {
        let targetInfo: (path: String, valid: Bool) = tree.withReadLock {
            guard tree.isValidUnlocked(nodeId),
                  tree.isDirectoryUnlocked(nodeId),
                  !tree.isRootUnlocked(nodeId) else {
                return ("", false)
            }
            return (tree.fullPathUnlocked(of: nodeId), true)
        }
        guard targetInfo.valid else { return }

        let canStart = stateLock.withLock { () -> Bool in
            if _subScanRunning { return false }
            _subScanRunning = true
            _isSubScanCancelled = false
            return true
        }
        guard canStart else { return }

        let targetPath = targetInfo.path
        tree.setSubScanPath(targetPath)
        onUpdate()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            self.tree.withWriteLock {
                self.tree.clearSubtreeUnlocked(nodeId)
            }
            self.runConcurrentScan(
                startNodeId: nodeId,
                startPath: targetPath,
                isSubScan: true,
                checkCancelled: { self.stateLock.withLock { self._isSubScanCancelled } }
            )
            self.stateLock.withLock { self._subScanRunning = false }
            self.tree.setSubScanPath(nil)
            self.onUpdate()
        }
    }

    public func stopSubScan() {
        stateLock.withLock { _isSubScanCancelled = true }
    }

    public func refreshVolumeMetrics() {
        if let cap = VolumeInfo.capacity(forPath: tree.rootPath) {
            tree.updateVolumeMetrics(total: cap.total, available: cap.available)
        }
    }

    // MARK: - Special Path Filter (shared with FSEventsMonitor)

    @inline(__always)
    public static func shouldSkipSpecialPath(_ fullPath: String, rootPath: String) -> Bool {
        if rootPath == "/" {
            // Avoid macOS APFS firmlink double-counting & virtual filesystems
            if fullPath == "/System/Volumes/Data" || fullPath.hasPrefix("/System/Volumes/Data/")
                || fullPath == "/dev" || fullPath.hasPrefix("/dev/")
                || fullPath == "/Volumes" || fullPath.hasPrefix("/Volumes/")
                || fullPath == "/Network" || fullPath.hasPrefix("/Network/")
                || fullPath == "/net" || fullPath.hasPrefix("/net/")
                || fullPath == "/home" || fullPath.hasPrefix("/home/") {
                return true
            }
        }
        return false
    }

    // MARK: - Concurrent Worker Queue (O(1) Head-Index FIFO)

    private struct WorkItem: Sendable {
        let nodeId: NodeID
        let path: String
    }

    private final class ScanQueueState: @unchecked Sendable {
        let condition = NSCondition()
        var queue: [WorkItem]
        var head: Int = 0
        var activeWorkers = 0
        let notifyLock = NSLock()
        var lastNotifyTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

        init(initial: WorkItem) {
            self.queue = [initial]
        }

        @inline(__always)
        var isEmpty: Bool {
            head >= queue.count
        }

        @inline(__always)
        func popFirst() -> WorkItem {
            let item = queue[head]
            head += 1
            // Amortized O(1) compaction: only shift when half the buffer is consumed and large enough
            if head >= 4096 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            return item
        }

        func clear() {
            queue.removeAll(keepingCapacity: false)
            head = 0
        }
    }

    private func runConcurrentScan(
        startNodeId: NodeID,
        startPath: String,
        isSubScan: Bool,
        checkCancelled: @escaping @Sendable () -> Bool
    ) {
        var rootStat = stat()
        guard lstat(startPath, &rootStat) == 0 else {
            logScanError(path: startPath, err: errno)
            return
        }
        let rootDev = UInt64(bitPattern: Int64(rootStat.st_dev))
        let stayOnSameDevice = tree.isVolumeRoot && !isSubScan
        let cfg = configProvider()
        let scanXattr = cfg.scanExtendedAttributes
        let enableFlash = cfg.enableFlashing

        // Parallel work queue bounded to CPU cores for saturating Apple Silicon NVMe I/O
        let workerCount = isSubScan
            ? max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
            : max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))

        let qState = ScanQueueState(initial: WorkItem(nodeId: startNodeId, path: startPath))

        let group = DispatchGroup()
        let concurrentQueue = DispatchQueue(
            label: isSubScan ? "com.bytehound.subscan" : "com.bytehound.scan",
            qos: isSubScan ? .userInteractive : .userInitiated,
            attributes: .concurrent
        )

        for _ in 0..<workerCount {
            group.enter()
            concurrentQueue.async {
                defer { group.leave() }
                // Reusable 128 KB buffer per worker for `getattrlistbulk`
                let bufSize = 128 * 1024
                let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 8)
                defer { rawBuf.deallocate() }

                while true {
                    if checkCancelled() {
                        qState.condition.lock()
                        qState.clear()
                        qState.condition.broadcast()
                        qState.condition.unlock()
                        return
                    }

                    qState.condition.lock()
                    while qState.isEmpty && qState.activeWorkers > 0 && !checkCancelled() {
                        qState.condition.wait()
                    }
                    if qState.isEmpty || checkCancelled() {
                        qState.condition.unlock()
                        return
                    }
                    // O(1) BFS pop so top-level folders populate immediately without O(n) memmove!
                    let item = qState.popFirst()
                    qState.activeWorkers += 1
                    qState.condition.unlock()

                    let subDirs = self.scanDirectory(
                        nodeId: item.nodeId,
                        path: item.path,
                        rootDev: rootDev,
                        stayOnSameDevice: stayOnSameDevice,
                        scanXattr: scanXattr,
                        enableFlash: enableFlash,
                        buffer: rawBuf,
                        bufferSize: bufSize,
                        checkCancelled: checkCancelled
                    )

                    qState.condition.lock()
                    if !subDirs.isEmpty && !checkCancelled() {
                        qState.queue.append(contentsOf: subDirs)
                    }
                    qState.activeWorkers -= 1
                    qState.condition.broadcast()
                    qState.condition.unlock()

                    // Throttle UI update pings to ~20 Hz max from scanner
                    let shouldPing = qState.notifyLock.withLock { () -> Bool in
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - qState.lastNotifyTime >= 0.05 {
                            qState.lastNotifyTime = now
                            return true
                        }
                        return false
                    }
                    if shouldPing {
                        self.onUpdate()
                    }
                }
            }
        }

        group.wait()
    }

    // MARK: - Single Directory Fast Scan (`getattrlistbulk` + POSIX fallback)

    private struct ScannedEntry {
        let name: String
        let isDirectory: Bool
        let diskSize: UInt64
        let logicalSize: UInt64
        let xattrSize: UInt64
        let createdAt: TimeInterval
        let modifiedAt: TimeInterval
        let accessedAt: TimeInterval
        let attributes: FileAttributes
        let inode: UInt64
        let dev: UInt64
    }

    private func scanDirectory(
        nodeId: NodeID,
        path: String,
        rootDev: UInt64,
        stayOnSameDevice: Bool,
        scanXattr: Bool,
        enableFlash: Bool,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        checkCancelled: () -> Bool
    ) -> [WorkItem] {
        // Open directory strictly with O_NOFOLLOW | O_DIRECTORY | O_NONBLOCK so we never traverse symlinks or hang on pipes
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            logScanError(path: path, err: errno)
            return []
        }
        defer { close(fd) }

        // Check mount boundary if staying on same device
        if stayOnSameDevice && nodeId != DiskTree.rootId {
            var dirStat = stat()
            if fstat(fd, &dirStat) == 0 && UInt64(bitPattern: Int64(dirStat.st_dev)) != rootDev {
                return []
            }
        }

        // Request common + file attributes in a single bulk kernel syscall
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        var commonMask: UInt32 = 0
        commonMask |= UInt32(ATTR_CMN_RETURNED_ATTRS)
        commonMask |= UInt32(ATTR_CMN_NAME)
        commonMask |= UInt32(ATTR_CMN_DEVID)
        commonMask |= UInt32(ATTR_CMN_OBJTYPE)
        commonMask |= UInt32(ATTR_CMN_CRTIME)
        commonMask |= UInt32(ATTR_CMN_MODTIME)
        commonMask |= UInt32(ATTR_CMN_ACCTIME)
        commonMask |= UInt32(ATTR_CMN_FLAGS)
        commonMask |= UInt32(ATTR_CMN_FILEID)
        attrList.commonattr = commonMask

        var fileMask: UInt32 = 0
        fileMask |= UInt32(ATTR_FILE_LINKCOUNT)
        fileMask |= UInt32(ATTR_FILE_TOTALSIZE)
        fileMask |= UInt32(ATTR_FILE_ALLOCSIZE)
        fileMask |= UInt32(ATTR_FILE_DATALENGTH)
        fileMask |= UInt32(ATTR_FILE_DATAALLOCSIZE)
        attrList.fileattr = fileMask

        var entries: [ScannedEntry] = []
        entries.reserveCapacity(64)

        var fallbackToPosix = false

        while !checkCancelled() {
            let count = getattrlistbulk(
                fd,
                &attrList,
                buffer,
                bufferSize,
                UInt64(FSOPT_NOFOLLOW | FSOPT_PACK_INVAL_ATTRS)
            )
            if count == 0 { break }
            if count < 0 {
                let err = errno
                if err == ENOTSUP || err == EOPNOTSUPP || err == EINVAL {
                    fallbackToPosix = true
                } else if err != EINTR {
                    logScanError(path: path, err: err)
                }
                break
            }

            var cursor = buffer
            for _ in 0..<Int(count) {
                let entryStart = cursor
                let entryLength = entryStart.loadUnaligned(as: UInt32.self)
                guard entryLength >= 8 else { break }
                cursor = entryStart.advanced(by: 4)

                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                var name = ""
                if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                    let nameInfo = cursor.loadUnaligned(as: attrreference_t.self)
                    let namePtr = cursor.advanced(by: Int(nameInfo.attr_dataoffset))
                    name = String(cString: namePtr.assumingMemoryBound(to: CChar.self))
                    cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                }

                var devId: UInt64 = rootDev
                if (returned.commonattr & UInt32(ATTR_CMN_DEVID)) != 0 {
                    let rawDev = cursor.loadUnaligned(as: dev_t.self)
                    devId = UInt64(bitPattern: Int64(rawDev))
                    cursor = cursor.advanced(by: MemoryLayout<dev_t>.size)
                }

                var objType: fsobj_type_t = VNON.rawValue
                if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = cursor.loadUnaligned(as: fsobj_type_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var crTime: TimeInterval = 0
                if (returned.commonattr & UInt32(ATTR_CMN_CRTIME)) != 0 {
                    let ts = cursor.loadUnaligned(as: timespec.self)
                    crTime = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                var modTime: TimeInterval = 0
                if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                    let ts = cursor.loadUnaligned(as: timespec.self)
                    modTime = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                var accTime: TimeInterval = 0
                if (returned.commonattr & UInt32(ATTR_CMN_ACCTIME)) != 0 {
                    let ts = cursor.loadUnaligned(as: timespec.self)
                    accTime = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                }

                var bsdFlags: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    bsdFlags = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                var fileId: UInt64 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FILEID)) != 0 {
                    fileId = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }

                var linkCount: UInt32 = 1
                if (returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT)) != 0 {
                    linkCount = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                var totalSize: off_t = 0
                if (returned.fileattr & UInt32(ATTR_FILE_TOTALSIZE)) != 0 {
                    totalSize = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                var allocSize: off_t = 0
                if (returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE)) != 0 {
                    allocSize = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                var dataLength: off_t = 0
                if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                    dataLength = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                var dataAllocSize: off_t = 0
                if (returned.fileattr & UInt32(ATTR_FILE_DATAALLOCSIZE)) != 0 {
                    dataAllocSize = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                cursor = entryStart.advanced(by: Int(entryLength))

                if name.isEmpty || name == "." || name == ".." { continue }

                let childPath = path == "/" ? "/\(name)" : "\(path)/\(name)"
                if Self.shouldSkipSpecialPath(childPath, rootPath: tree.rootPath) { continue }

                let isDir = (objType == VDIR.rawValue)
                let isSymlink = (objType == VLNK.rawValue)
                let isDataless = (bsdFlags & Self.sfDataless) != 0

                var attrs: FileAttributes = []
                if name.hasPrefix(".") || (bsdFlags & UInt32(UF_HIDDEN)) != 0 { attrs.insert(.hidden) }
                if (bsdFlags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE))) != 0 {
                    attrs.insert(.locked)
                    attrs.insert(.readonly)
                }
                if (bsdFlags & Self.ufCompressed) != 0 { attrs.insert(.compressed) }
                if isSymlink { attrs.insert(.symlink) }
                if isDataless { attrs.insert(.offline) }
                if (bsdFlags & UInt32(SF_ARCHIVED)) != 0 { attrs.insert(.archive) }

                var logical: UInt64 = 0
                var disk: UInt64 = 0
                var extraXattr: UInt64 = 0

                if !isDir {
                    logical = UInt64(max(0, totalSize > 0 ? totalSize : dataLength))
                    if isDataless {
                        // Cloud placeholder occupies 0 bytes on local SSD — NEVER hydrate it!
                        disk = 0
                    } else {
                        disk = UInt64(max(0, allocSize > 0 ? allocSize : dataAllocSize))
                        if disk == 0 && logical > 0 && !isSymlink {
                            attrs.insert(.sparse)
                        } else if disk > 0 && disk < logical && !attrs.contains(.compressed) {
                            attrs.insert(.sparse)
                        }
                    }

                    // Deduplicate hardlinks (linkCount > 1) so disk total stays accurate
                    if linkCount > 1 && fileId != 0 && !isDataless {
                        let key = InodeKey(dev: devId, inode: fileId)
                        let alreadySeen = stateLock.withLock { !_seenHardlinks.insert(key).inserted }
                        if alreadySeen {
                            disk = 0
                        }
                    }

                    // Optional Extended Attributes / Resource Forks scan (NEVER on dataless cloud files!)
                    if scanXattr && !isDataless && !isSymlink {
                        let xSize = Self.measureExtendedAttributesSize(path: childPath)
                        if xSize > 0 {
                            extraXattr = xSize
                            attrs.insert(.hasXattr)
                            disk &+= xSize
                        }
                    }
                }

                entries.append(ScannedEntry(
                    name: name,
                    isDirectory: isDir,
                    diskSize: disk,
                    logicalSize: logical,
                    xattrSize: extraXattr,
                    createdAt: crTime,
                    modifiedAt: modTime,
                    accessedAt: accTime,
                    attributes: attrs,
                    inode: fileId,
                    dev: devId
                ))
            }
        }

        if fallbackToPosix && !checkCancelled() {
            entries = scanDirectoryPOSIXFallback(
                path: path,
                rootDev: rootDev,
                scanXattr: scanXattr
            )
        }

        // Attach batch to DiskTree in a single lock acquisition for high throughput
        var subDirs: [WorkItem] = []
        let now = Date().timeIntervalSince1970
        let blinkUntil = enableFlash ? (now + 0.55) : 0

        tree.withWriteLock {
            guard tree.isValidUnlocked(nodeId) else { return }
            var addedDisk: UInt64 = 0
            var addedLogical: UInt64 = 0
            var addedFiles = 0
            var addedFolders = 0

            for e in entries {
                let childId = tree.allocateNodeUnlocked(name: e.name, isDirectory: e.isDirectory, parent: nodeId)
                tree.configureNodeUnlocked(
                    childId,
                    diskSize: e.diskSize,
                    logicalSize: e.logicalSize,
                    xattrSize: e.xattrSize,
                    createdAt: e.createdAt,
                    modifiedAt: e.modifiedAt,
                    accessedAt: e.accessedAt,
                    attributes: e.attributes,
                    inode: e.inode,
                    deviceId: e.dev
                )
                tree.linkChildRawUnlocked(childId, to: nodeId)
                if e.isDirectory {
                    addedFolders += 1
                    let childPath = path == "/" ? "/\(e.name)" : "\(path)/\(e.name)"
                    subDirs.append(WorkItem(nodeId: childId, path: childPath))
                } else {
                    addedFiles += 1
                    addedDisk &+= e.diskSize
                    addedLogical &+= e.logicalSize
                }
            }

            tree.setDirectoryCountsUnlocked(nodeId, directFiles: addedFiles, directFolders: addedFolders, isScanned: true)
            if enableFlash && (addedFiles > 0 || addedFolders > 0) {
                // Blink the scanned directory rather than storing thousands of per-file blink timestamps
                tree.setBlinkUntilUnlocked(blinkUntil, for: nodeId)
            }

            tree.incrementScannedItems(by: entries.count)
            tree.propagateSizeDeltaUnlocked(
                from: nodeId,
                diskDelta: Int64(addedDisk),
                logicalDelta: Int64(addedLogical),
                fileCountDelta: addedFiles,
                folderCountDelta: addedFolders
            )
        }

        return subDirs
    }

    /// Fallback for network shares (SMB/NFS) that don't support `getattrlistbulk`.
    private func scanDirectoryPOSIXFallback(
        path: String,
        rootDev: UInt64,
        scanXattr: Bool
    ) -> [ScannedEntry] {
        guard let dir = opendir(path) else {
            logScanError(path: path, err: errno)
            return []
        }
        defer { closedir(dir) }

        var results: [ScannedEntry] = []
        while let dp = readdir(dir) {
            let name = withUnsafePointer(to: &dp.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            let childPath = path == "/" ? "/\(name)" : "\(path)/\(name)"
            if Self.shouldSkipSpecialPath(childPath, rootPath: tree.rootPath) { continue }

            var st = stat()
            guard lstat(childPath, &st) == 0 else { continue }

            let mode = st.st_mode & S_IFMT
            let isDir = (mode == S_IFDIR)
            let isSymlink = (mode == S_IFLNK)
            let isDataless = (st.st_flags & Self.sfDataless) != 0

            var attrs: FileAttributes = []
            if name.hasPrefix(".") || (st.st_flags & UInt32(UF_HIDDEN)) != 0 { attrs.insert(.hidden) }
            if (st.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE))) != 0 {
                attrs.insert(.locked)
                attrs.insert(.readonly)
            }
            if (st.st_flags & Self.ufCompressed) != 0 { attrs.insert(.compressed) }
            if isSymlink { attrs.insert(.symlink) }
            if isDataless { attrs.insert(.offline) }

            let logical = isDir ? 0 : UInt64(max(0, st.st_size))
            var disk = (isDir || isDataless) ? 0 : UInt64(max(0, st.st_blocks)) * 512
            var xSize: UInt64 = 0
            if !isDir && !isDataless && !isSymlink && scanXattr {
                xSize = Self.measureExtendedAttributesSize(path: childPath)
                if xSize > 0 {
                    attrs.insert(.hasXattr)
                    disk &+= xSize
                }
            }

            results.append(ScannedEntry(
                name: name,
                isDirectory: isDir,
                diskSize: disk,
                logicalSize: logical,
                xattrSize: xSize,
                createdAt: TimeInterval(st.st_birthtimespec.tv_sec),
                modifiedAt: TimeInterval(st.st_mtimespec.tv_sec),
                accessedAt: TimeInterval(st.st_atimespec.tv_sec),
                attributes: attrs,
                inode: st.st_ino,
                dev: UInt64(bitPattern: Int64(st.st_dev))
            ))
        }
        return results
    }

    /// Measures total byte size of all extended attributes (including Resource Forks) without following symlinks.
    public static func measureExtendedAttributesSize(path: String) -> UInt64 {
        let listSize = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard listSize > 0 else { return 0 }
        var nameBuf = [CChar](repeating: 0, count: listSize)
        let actual = listxattr(path, &nameBuf, listSize, XATTR_NOFOLLOW)
        guard actual > 0 else { return 0 }

        var total: UInt64 = 0
        var offset = 0
        while offset < actual {
            let attrName = nameBuf.withUnsafeBufferPointer { ptr -> String in
                String(cString: ptr.baseAddress!.advanced(by: offset))
            }
            let len = attrName.utf8.count + 1
            let valSize = getxattr(path, attrName, nil, 0, 0, XATTR_NOFOLLOW)
            if valSize > 0 {
                total &+= UInt64(valSize)
            }
            offset += len
        }
        return total
    }

    /// Stat helper for single-path updates triggered by `FSEvents`.
    public static func statSingleItem(at path: String, scanXattr: Bool) -> (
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
    )? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let mode = st.st_mode & S_IFMT
        let isDir = (mode == S_IFDIR)
        let isSymlink = (mode == S_IFLNK)
        let isDataless = (st.st_flags & sfDataless) != 0
        let name = URL(fileURLWithPath: path).lastPathComponent

        var attrs: FileAttributes = []
        if name.hasPrefix(".") || (st.st_flags & UInt32(UF_HIDDEN)) != 0 { attrs.insert(.hidden) }
        if (st.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE))) != 0 {
            attrs.insert(.locked)
            attrs.insert(.readonly)
        }
        if (st.st_flags & ufCompressed) != 0 { attrs.insert(.compressed) }
        if isSymlink { attrs.insert(.symlink) }
        if isDataless { attrs.insert(.offline) }

        let logical = isDir ? 0 : UInt64(max(0, st.st_size))
        var disk = (isDir || isDataless) ? 0 : UInt64(max(0, st.st_blocks)) * 512
        var xSize: UInt64 = 0
        if !isDir && !isDataless && !isSymlink && scanXattr {
            xSize = measureExtendedAttributesSize(path: path)
            if xSize > 0 {
                attrs.insert(.hasXattr)
                disk &+= xSize
            }
        }
        return (
            isDir,
            disk,
            logical,
            xSize,
            TimeInterval(st.st_birthtimespec.tv_sec),
            TimeInterval(st.st_mtimespec.tv_sec),
            TimeInterval(st.st_atimespec.tv_sec),
            attrs,
            st.st_ino,
            UInt64(bitPattern: Int64(st.st_dev))
        )
    }

    private func logScanError(path: String, err: Int32) {
        let cfg = configProvider()
        guard cfg.logScanWarnings else { return }
        let isPerm = (err == EACCES || err == EPERM)
        let errStr = String(cString: strerror(err))
        LogStore.shared.log(
            isPerm ? .warning : .error,
            path: path,
            message: "\(errStr) (errno \(err))",
            isPermissionDenied: isPerm
        )
    }
}
