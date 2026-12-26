import Foundation
import CryptoKit
import Darwin

/// Multi-stage, cloud-safe, APFS-aware duplicate finder operating directly over `DiskTree`'s flat arena.
///
/// Pipeline stages:
/// 1. **In-memory size bucketing (`withReadLock`)**: scans `NodeRecord` arena, skips cloud `.offline`,
///    symlinks, small files, and deduplicates `(dev, inode)` hardlinks. Discards 70-90% unique sizes immediately.
/// 2. **APFS clone detection + Partial SHA-256 (`pread`)**: checks `F_LOG2PHYS_EXT` physical extent offsets
///    to detect zero-savings APFS Copy-on-Write clones, then hashes 3 × 16 KB samples (head/mid/tail)
///    using hardware-accelerated `CryptoKit.SHA256`.
/// 3. **Full streaming SHA-256**: reads surviving candidates in 512 KB chunks across bounded I/O workers.
/// 4. **Duplicate folder detection (optional)**: computes bottom-up Merkle hashes for size/count-matched
///    directories and prunes nested child duplicates already covered by a duplicate parent folder.
public final class DuplicateFinder: @unchecked Sendable {
    private static let sfDataless: UInt32 = 0x4000_0000
    private static let sampleChunkSize: Int = 16 * 1024
    private static let fullChunkSize: Int = 512 * 1024

    private let stateLock = NSLock()
    private var _isCancelled = false
    private var _isFoldersSkipped = false

    public init() {}

    public var isCancelled: Bool {
        stateLock.withLock { _isCancelled }
    }

    public var isFoldersSkipped: Bool {
        stateLock.withLock { _isFoldersSkipped }
    }

    public func cancel() {
        stateLock.withLock { _isCancelled = true }
    }

    /// Stops Phase 4 (duplicate folder detection) early while keeping all already-verified file duplicates.
    public func skipFolders() {
        stateLock.withLock { _isFoldersSkipped = true }
    }

    private struct InodeKey: Hashable {
        let dev: UInt64
        let inode: UInt64
    }

    private struct ExtentKey: Hashable {
        let dev: UInt64
        let physOffset: Int64
        let size: UInt64
    }

    private struct Candidate {
        let nodeId: NodeID
        let path: String
        let name: String
        let parentPath: String
        let logicalSize: UInt64
        let diskSize: UInt64
        let modifiedAt: TimeInterval
        let inode: UInt64
        let deviceId: UInt64
        let isProtectedPath: Bool
    }

    /// Runs duplicate detection synchronously on the calling background queue, reporting progress via `onProgress`
    /// and streaming verified file duplicate snapshots via `onPartialResult` as largest groups complete.
    public func scan(
        tree: DiskTree,
        focusNodeId: NodeID = DiskTree.rootId,
        evaluation: FilterEvaluation? = nil,
        options: DuplicateScanOptions = DuplicateScanOptions(),
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)? = nil,
        onPartialResult: (@Sendable (DuplicateScanResult) -> Void)? = nil
    ) -> DuplicateScanResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        stateLock.withLock {
            _isCancelled = false
            _isFoldersSkipped = false
        }

        onProgress?(DuplicateScanProgress(phase: .collecting, completed: 0, total: 1, groupsFound: 0, reclaimableBytes: 0))

        // MARK: Phase 1 — Fast In-Memory Size Bucketing over Flat Arena
        let phase1 = collectCandidates(
            tree: tree,
            focusNodeId: focusNodeId,
            evaluation: evaluation,
            options: options
        )

        if isCancelled {
            return makeEmptyResult(rootPath: phase1.rootPath, focusNodeId: phase1.resolvedFocusId, start: startTime, phase1: phase1)
        }

        let sizeBuckets = phase1.buckets
        let totalCandidates = sizeBuckets.reduce(0) { $0 + $1.count }

        if totalCandidates == 0 && !options.detectDuplicateFolders {
            onProgress?(DuplicateScanProgress(phase: .done, completed: 1, total: 1, groupsFound: 0, reclaimableBytes: 0))
            return makeEmptyResult(rootPath: phase1.rootPath, focusNodeId: phase1.resolvedFocusId, start: startTime, phase1: phase1)
        }

        // MARK: Phase 2 — APFS Clone Check + Partial SHA-256 (head / middle / tail)
        let ioSem = DispatchSemaphore(value: options.maxConcurrentIO)
        let ioQueue = DispatchQueue(label: "com.bytehound.dup.io", qos: .utility, attributes: .concurrent)

        struct PartialEntry: Sendable {
            let candidate: Candidate
            let partialHash: String
            let isFullHashAlready: Bool
            let isAPFSClone: Bool
        }

        final class Phase2State: @unchecked Sendable {
            let lock = NSLock()
            var completed = 0
            var lastProgressPing = CFAbsoluteTimeGetCurrent()
            var skippedAPFSClones = 0
            var partialBuckets: [String: [PartialEntry]] = [:]
        }

        let p2State = Phase2State()
        let p2Group = DispatchGroup()

        for bucket in sizeBuckets {
            if isCancelled { break }
            p2Group.enter()
            ioSem.wait()
            ioQueue.async {
                defer {
                    ioSem.signal()
                    p2Group.leave()
                }
                if self.isCancelled { return }

                var seenExtents: Set<ExtentKey> = []
                var localEntries: [(key: String, entry: PartialEntry)] = []
                var localSkippedClones = 0

                for cand in bucket {
                    if self.isCancelled { return }
                    guard let sample = Self.readPartialHashAndExtent(path: cand.path, expectedSize: cand.logicalSize) else {
                        continue
                    }

                    var isClone = false
                    if let phys = sample.physOffset, cand.deviceId != 0 {
                        let eKey = ExtentKey(dev: cand.deviceId, physOffset: phys, size: cand.logicalSize)
                        if !seenExtents.insert(eKey).inserted {
                            isClone = true
                        }
                    }

                    if isClone && options.skipAPFSClones {
                        localSkippedClones += 1
                        continue
                    }

                    let bucketKey = "\(cand.logicalSize):\(sample.hashHex)"
                    localEntries.append((
                        key: bucketKey,
                        entry: PartialEntry(
                            candidate: cand,
                            partialHash: sample.hashHex,
                            isFullHashAlready: sample.isFullHash,
                            isAPFSClone: isClone
                        )
                    ))
                }

                let (shouldPing, doneNow): (Bool, Int) = p2State.lock.withLock {
                    p2State.skippedAPFSClones += localSkippedClones
                    for item in localEntries {
                        p2State.partialBuckets[item.key, default: []].append(item.entry)
                    }
                    p2State.completed += bucket.count
                    let now = CFAbsoluteTimeGetCurrent()
                    let ping = (now - p2State.lastProgressPing >= 0.08) || p2State.completed == totalCandidates
                    if ping { p2State.lastProgressPing = now }
                    return (ping, p2State.completed)
                }

                if shouldPing {
                    onProgress?(DuplicateScanProgress(
                        phase: .partialHash,
                        completed: doneNow,
                        total: max(1, totalCandidates),
                        groupsFound: 0,
                        reclaimableBytes: 0
                    ))
                }
            }
        }
        p2Group.wait()

        let skippedAPFSClones = p2State.skippedAPFSClones
        if isCancelled {
            return makeEmptyResult(rootPath: phase1.rootPath, focusNodeId: phase1.resolvedFocusId, start: startTime, phase1: phase1, skippedClones: skippedAPFSClones)
        }

        // Split Phase 2 survivors into already-complete small files and larger buckets needing full SHA-256
        final class Phase3State: @unchecked Sendable {
            let lock = NSLock()
            var completed = 0
            var lastPing = CFAbsoluteTimeGetCurrent()
            var lastPartialEmit = CFAbsoluteTimeGetCurrent()
            var lastEmittedGroupCount = 0
            var finalGroupsByHash: [String: [DuplicateFileItem]] = [:]
            var fileHashByNodeId: [NodeID: String] = [:]
        }

        let p3State = Phase3State()
        var pendingBuckets: [[PartialEntry]] = []

        for (_, entries) in p2State.partialBuckets where entries.count >= 2 {
            var bucketPending: [PartialEntry] = []
            for e in entries {
                if e.isFullHashAlready {
                    let item = makeFileItem(from: e.candidate, isAPFSClone: e.isAPFSClone)
                    p3State.finalGroupsByHash[e.partialHash, default: []].append(item)
                    p3State.fileHashByNodeId[e.candidate.nodeId] = e.partialHash
                } else {
                    bucketPending.append(e)
                }
            }
            if bucketPending.count >= 2 {
                pendingBuckets.append(bucketPending)
            }
        }

        // Process highest-savings partial buckets first so largest GB duplicate groups stream to UI immediately!
        pendingBuckets.sort { lhs, rhs in
            let lSavings = UInt64(max(0, lhs.count - 1)) * (lhs.first?.candidate.logicalSize ?? 0)
            let rSavings = UInt64(max(0, rhs.count - 1)) * (rhs.first?.candidate.logicalSize ?? 0)
            if lSavings != rSavings { return lSavings > rSavings }
            return (lhs.first?.candidate.logicalSize ?? 0) > (rhs.first?.candidate.logicalSize ?? 0)
        }

        // Emit any already-complete <= 48 KB duplicate groups before full hashing starts
        if let onPartialResult, !p3State.finalGroupsByHash.isEmpty {
            let (earlyGroups, earlyIds) = Self.buildSnapshot(from: p3State.finalGroupsByHash)
            if !earlyGroups.isEmpty {
                p3State.lastEmittedGroupCount = earlyGroups.count
                p3State.lastPartialEmit = CFAbsoluteTimeGetCurrent()
                onPartialResult(DuplicateScanResult(
                    rootPath: phase1.rootPath,
                    focusNodeId: phase1.resolvedFocusId,
                    fileGroups: earlyGroups,
                    folderGroups: [],
                    duplicateNodeIds: earlyIds,
                    skippedCloudCount: phase1.skippedCloud,
                    skippedHardlinkCount: phase1.skippedHardlinks,
                    skippedAPFSCloneCount: skippedAPFSClones,
                    skippedSmallCount: phase1.skippedSmall,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                ))
            }
        }

        // MARK: Phase 3 — Full Streaming SHA-256 for Surviving Candidates (Bucket-Grouped for Complete Streaming Groups)
        let totalFull = pendingBuckets.reduce(0) { $0 + $1.count }
        if totalFull > 0 {
            let p3Group = DispatchGroup()

            for bucket in pendingBuckets {
                if isCancelled { break }
                p3Group.enter()
                ioSem.wait()
                ioQueue.async {
                    defer {
                        ioSem.signal()
                        p3Group.leave()
                    }
                    if self.isCancelled { return }

                    var localItemsByHash: [String: [DuplicateFileItem]] = [:]
                    var localHashByNode: [NodeID: String] = [:]

                    for entry in bucket {
                        if self.isCancelled { return }
                        let fullHash = Self.computeFullSHA256(
                            path: entry.candidate.path,
                            expectedSize: entry.candidate.logicalSize,
                            isCancelled: { self.isCancelled }
                        )
                        if let fullHash {
                            let item = self.makeFileItem(from: entry.candidate, isAPFSClone: entry.isAPFSClone)
                            localItemsByHash[fullHash, default: []].append(item)
                            localHashByNode[entry.candidate.nodeId] = fullHash
                        }

                        // Emit fine-grained progress even within large buckets (e.g. multi-GB files)
                        let (shouldPing, doneNow, curGroups, curBytes): (Bool, Int, Int, UInt64) = p3State.lock.withLock {
                            p3State.completed += 1
                            let now = CFAbsoluteTimeGetCurrent()
                            let ping = (now - p3State.lastPing >= 0.08) || p3State.completed == totalFull
                            if ping { p3State.lastPing = now }
                            return (ping, p3State.completed, p3State.lastEmittedGroupCount, 0)
                        }
                        if shouldPing {
                            onProgress?(DuplicateScanProgress(
                                phase: .fullHash,
                                completed: doneNow,
                                total: totalFull,
                                groupsFound: curGroups,
                                reclaimableBytes: curBytes
                            ))
                        }
                    }

                    // Merge completed bucket atomically so partial groups are always complete!
                    let partialSnapshot: ([DuplicateGroup], Set<NodeID>)? = p3State.lock.withLock {
                        for (h, items) in localItemsByHash {
                            p3State.finalGroupsByHash[h, default: []].append(contentsOf: items)
                        }
                        for (nid, h) in localHashByNode {
                            p3State.fileHashByNodeId[nid] = h
                        }
                        guard onPartialResult != nil else { return nil }
                        let now = CFAbsoluteTimeGetCurrent()
                        let hasNewComplete = localItemsByHash.values.contains { $0.count >= 2 }
                        guard hasNewComplete else { return nil }
                        // Emit immediately on first found group, then throttle to every 0.75s
                        let shouldEmit = p3State.lastEmittedGroupCount == 0 || (now - p3State.lastPartialEmit >= 0.75)
                        guard shouldEmit else { return nil }
                        let snap = Self.buildSnapshot(from: p3State.finalGroupsByHash)
                        guard snap.0.count > p3State.lastEmittedGroupCount else { return nil }
                        p3State.lastEmittedGroupCount = snap.0.count
                        p3State.lastPartialEmit = now
                        return snap
                    }

                    if let (snapGroups, snapIds) = partialSnapshot, let onPartialResult, !self.isCancelled {
                        onPartialResult(DuplicateScanResult(
                            rootPath: phase1.rootPath,
                            focusNodeId: phase1.resolvedFocusId,
                            fileGroups: snapGroups,
                            folderGroups: [],
                            duplicateNodeIds: snapIds,
                            skippedCloudCount: phase1.skippedCloud,
                            skippedHardlinkCount: phase1.skippedHardlinks,
                            skippedAPFSCloneCount: skippedAPFSClones,
                            skippedSmallCount: phase1.skippedSmall,
                            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                        ))
                    }
                }
            }
            p3Group.wait()
        }

        if isCancelled {
            return makeEmptyResult(rootPath: phase1.rootPath, focusNodeId: phase1.resolvedFocusId, start: startTime, phase1: phase1, skippedClones: skippedAPFSClones)
        }

        // Assemble final sorted DuplicateGroups and duplicateNodeIds
        let (fileGroups, dupNodeIds) = Self.buildSnapshot(from: p3State.finalGroupsByHash)
        let totalFileReclaimable = fileGroups.reduce(0) { $0 &+ $1.reclaimableBytes }

        // Publish completed File duplicates IMMEDIATELY before Phase 4 (folder detection) runs!
        if let onPartialResult, !isCancelled {
            onPartialResult(DuplicateScanResult(
                rootPath: phase1.rootPath,
                focusNodeId: phase1.resolvedFocusId,
                fileGroups: fileGroups,
                folderGroups: [],
                duplicateNodeIds: dupNodeIds,
                skippedCloudCount: phase1.skippedCloud,
                skippedHardlinkCount: phase1.skippedHardlinks,
                skippedAPFSCloneCount: skippedAPFSClones,
                skippedSmallCount: phase1.skippedSmall,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
            ))
        }

        // MARK: Phase 4 — Optional Duplicate Folders (In-Memory Structural Pre-Filter + Parallel Merkle Hash)
        var folderGroups: [DuplicateFolderGroup] = []
        if options.detectDuplicateFolders && !isCancelled && !isFoldersSkipped {
            onProgress?(DuplicateScanProgress(
                phase: .folders,
                completed: 0,
                total: 1,
                groupsFound: fileGroups.count,
                reclaimableBytes: totalFileReclaimable
            ))
            folderGroups = detectDuplicateFolders(
                tree: tree,
                focusNodeId: phase1.resolvedFocusId,
                options: options,
                knownFileHashes: p3State.fileHashByNodeId,
                ioQueue: ioQueue,
                ioSem: ioSem,
                fileGroupsCount: fileGroups.count,
                fileReclaimableBytes: totalFileReclaimable,
                onProgress: onProgress
            )
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        let result = DuplicateScanResult(
            rootPath: phase1.rootPath,
            focusNodeId: phase1.resolvedFocusId,
            fileGroups: fileGroups,
            folderGroups: folderGroups,
            duplicateNodeIds: dupNodeIds,
            skippedCloudCount: phase1.skippedCloud,
            skippedHardlinkCount: phase1.skippedHardlinks,
            skippedAPFSCloneCount: skippedAPFSClones,
            skippedSmallCount: phase1.skippedSmall,
            elapsedSeconds: elapsed
        )

        onProgress?(DuplicateScanProgress(
            phase: .done,
            completed: 1,
            total: 1,
            groupsFound: result.fileGroups.count,
            reclaimableBytes: result.totalReclaimableBytes
        ))
        return result
    }

    // MARK: - Phase 1 Implementation

    private struct Phase1Output {
        let rootPath: String
        let resolvedFocusId: NodeID
        let buckets: [[Candidate]]
        let skippedCloud: Int
        let skippedHardlinks: Int
        let skippedSmall: Int
    }

    private func collectCandidates(
        tree: DiskTree,
        focusNodeId: NodeID,
        evaluation: FilterEvaluation?,
        options: DuplicateScanOptions
    ) -> Phase1Output {
        tree.withReadLock {
            let resolvedFocus = tree.isValidUnlocked(focusNodeId) ? focusNodeId : DiskTree.rootId
            let rootPath = tree.fullPathUnlocked(of: resolvedFocus)
            let useFilter = options.respectActiveFilter && (evaluation.map { !$0.filter.isEmpty } ?? false)

            var bySize: [UInt64: [NodeID]] = [:]
            var seenHardlinks: Set<InodeKey> = []
            var skippedCloud = 0
            var skippedHardlinks = 0
            var skippedSmall = 0

            var stack: [NodeID] = [resolvedFocus]
            while let current = stack.popLast() {
                let rec = tree.nodes[Int(current)]
                if rec.isDeleted { continue }
                if useFilter, let eval = evaluation, eval.effectiveSize(for: current, in: tree) == 0 {
                    continue
                }

                if rec.isDirectory {
                    var ch = rec.firstChild
                    while ch != .invalid {
                        stack.append(ch)
                        ch = tree.nodes[Int(ch)].nextSibling
                    }
                    continue
                }

                let attrs = rec.attributes
                if attrs.contains(.symlink) { continue }
                if attrs.contains(.offline) {
                    if options.skipCloudOffline {
                        skippedCloud += 1
                        continue
                    }
                }

                let sz = rec.logicalSize
                if sz == 0 || sz < options.minFileSizeBytes {
                    skippedSmall += 1
                    continue
                }

                if options.skipHardlinks && rec.inode != 0 {
                    let dev = tree.deviceIdUnlocked(of: current)
                    let key = InodeKey(dev: dev, inode: rec.inode)
                    if !seenHardlinks.insert(key).inserted {
                        skippedHardlinks += 1
                        continue
                    }
                }

                bySize[sz, default: []].append(current)
            }

            // Build `Candidate` structs (with fullPath) ONLY for buckets with >= 2 files
            var buckets: [[Candidate]] = []
            for (size, nodeIds) in bySize where nodeIds.count >= 2 {
                var cands: [Candidate] = []
                cands.reserveCapacity(nodeIds.count)
                for nid in nodeIds {
                    let rec = tree.nodes[Int(nid)]
                    let path = tree.fullPathUnlocked(of: nid)
                    let name = tree.nameUnlocked(of: nid)
                    let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
                    let isProtected = KnownPathAdvisor.advice(forPath: path)?.safety == .systemProtected
                    cands.append(Candidate(
                        nodeId: nid,
                        path: path,
                        name: name,
                        parentPath: parentPath,
                        logicalSize: size,
                        diskSize: rec.diskSize,
                        modifiedAt: TimeInterval(rec.modifiedAt),
                        inode: rec.inode,
                        deviceId: tree.deviceIdUnlocked(of: nid),
                        isProtectedPath: isProtected
                    ))
                }
                buckets.append(cands)
            }

            // Process largest file size buckets first for early high-impact progress
            buckets.sort { ($0.first?.logicalSize ?? 0) > ($1.first?.logicalSize ?? 0) }

            return Phase1Output(
                rootPath: rootPath,
                resolvedFocusId: resolvedFocus,
                buckets: buckets,
                skippedCloud: skippedCloud,
                skippedHardlinks: skippedHardlinks,
                skippedSmall: skippedSmall
            )
        }
    }

    // MARK: - Phase 2 & 3 File I/O Helpers (Strictly Cloud-Safe)

    private struct PartialSampleResult {
        let hashHex: String
        let isFullHash: Bool
        let physOffset: Int64?
    }

    private static func readPartialHashAndExtent(path: String, expectedSize: UInt64) -> PartialSampleResult? {
        // Double-check live lstat BEFORE opening so cloud placeholders are never hydrated
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard (st.st_flags & sfDataless) == 0 else { return nil }
        let liveSize = UInt64(max(0, st.st_size))
        guard liveSize == expectedSize, liveSize > 0 else { return nil }

        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        // Detect APFS Copy-on-Write clones via physical block offset of first extent
        let physOffset = firstPhysicalExtentOffset(fd: fd)

        var hasher = SHA256()
        let sampleLen = sampleChunkSize

        // For files <= 3 * sampleChunkSize (48 KB), read the entire file now so Phase 3 is skipped!
        if liveSize <= UInt64(sampleLen * 3) {
            var buf = [UInt8](repeating: 0, count: Int(liveSize))
            var offset = 0
            while offset < buf.count {
                let n = buf.withUnsafeMutableBytes { raw in
                    pread(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, off_t(offset))
                }
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return nil
                }
                offset += n
            }
            hasher.update(data: buf)
            let digest = hasher.finalize()
            return PartialSampleResult(hashHex: hexString(digest), isFullHash: true, physOffset: physOffset)
        }

        // Sample head, middle, and tail (3 × 16 KB) via `pread`
        var buf = [UInt8](repeating: 0, count: sampleLen)
        let offsets: [off_t] = [
            0,
            off_t(liveSize / 2) - off_t(sampleLen / 2),
            off_t(liveSize) - off_t(sampleLen)
        ]

        for startOff in offsets {
            let n = buf.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress!, sampleLen, startOff)
            }
            guard n > 0 else { return nil }
            buf.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
            }
        }

        let digest = hasher.finalize()
        return PartialSampleResult(hashHex: hexString(digest), isFullHash: false, physOffset: physOffset)
    }

    private static func computeFullSHA256(
        path: String,
        expectedSize: UInt64,
        isCancelled: () -> Bool
    ) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard (st.st_flags & sfDataless) == 0 else { return nil }
        guard UInt64(max(0, st.st_size)) == expectedSize else { return nil }

        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        // Advise sequential read & avoid polluting OS page cache
        _ = fcntl(fd, F_NOCACHE, 1)

        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: fullChunkSize)

        while !isCancelled() {
            let n = buf.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress!, fullChunkSize)
            }
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            buf.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
            }
        }
        guard !isCancelled() else { return nil }
        return hexString(hasher.finalize())
    }

    /// Queries the physical disk offset of the first data extent via `F_LOG2PHYS_EXT` (APFS clone detection).
    internal static func firstPhysicalExtentOffset(fd: Int32) -> Int64? {
        var info = log2phys(l2p_flags: 0, l2p_contigbytes: 4096, l2p_devoffset: 0)
        guard fcntl(fd, F_LOG2PHYS_EXT, &info) == 0, info.l2p_devoffset > 0 else {
            return nil
        }
        return info.l2p_devoffset
    }

    @inline(__always)
    private static func hexString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Phase 4: Duplicate Folders (Bottom-Up Merkle Hash)

    private struct FolderKey: Hashable {
        let totalSize: UInt64
        let totalFiles: Int
        let totalSubfolders: Int
    }

    private struct FolderCandidateSnapshot {
        let nodeId: NodeID
        let path: String
        let name: String
        let parentPath: String
        let parentId: NodeID
        let totalSize: UInt64
        let fileCount: Int
        let modifiedAt: TimeInterval
        let isProtectedPath: Bool
    }

    private func detectDuplicateFolders(
        tree: DiskTree,
        focusNodeId: NodeID,
        options: DuplicateScanOptions,
        knownFileHashes: [NodeID: String],
        ioQueue: DispatchQueue,
        ioSem: DispatchSemaphore,
        fileGroupsCount: Int,
        fileReclaimableBytes: UInt64,
        onProgress: (@Sendable (DuplicateScanProgress) -> Void)?
    ) -> [DuplicateFolderGroup] {
        // 1. Collect candidate directories sharing identical (logicalSize, fileCount, folderCount)
        //    AND identical in-memory structural tree signature (relative child names + file sizes, zero disk I/O!).
        //    This eliminates ~85-95% of false-positive folder candidates in milliseconds before touching disk.
        let (candidateDirs, subtreeFilesToHash, emptyFileIds): ([FolderCandidateSnapshot], [(NodeID, String, UInt64)], [NodeID]) = tree.withReadLock {
            var buckets: [FolderKey: [NodeID]] = [:]
            var stack: [NodeID] = [focusNodeId]

            while let cur = stack.popLast() {
                let rec = tree.nodes[Int(cur)]
                if rec.isDeleted || !rec.isDirectory { continue }
                if cur != focusNodeId {
                    let fCount = tree.totalFileCountUnlocked(of: cur)
                    let dCount = tree.totalFolderCountUnlocked(of: cur)
                    let sz = rec.logicalSize
                    if fCount > 0 && sz >= options.minFileSizeBytes {
                        buckets[FolderKey(totalSize: sz, totalFiles: fCount, totalSubfolders: dCount), default: []].append(cur)
                    }
                }
                var ch = rec.firstChild
                while ch != .invalid {
                    if tree.nodes[Int(ch)].isDirectory {
                        stack.append(ch)
                    }
                    ch = tree.nodes[Int(ch)].nextSibling
                }
            }

            // In-memory structural pre-filter: two folders can ONLY be byte-identical if they have identical
            // recursive (name, isDir, logicalSize) trees and no offline/symlink descendants.
            var structMemo: [NodeID: String?] = [:]

            func structuralSignature(_ dirId: NodeID) -> String? {
                if let cached = structMemo[dirId] { return cached }
                let rec = tree.nodes[Int(dirId)]
                guard !rec.isDeleted, rec.isDirectory else {
                    structMemo[dirId] = nil
                    return nil
                }

                var entries: [(String, String)] = []
                var ch = rec.firstChild
                while ch != .invalid {
                    let cRec = tree.nodes[Int(ch)]
                    if !cRec.isDeleted {
                        let cName = tree.nameUnlocked(of: ch)
                        if cRec.isDirectory {
                            guard let subSig = structuralSignature(ch) else {
                                structMemo[dirId] = nil
                                return nil
                            }
                            entries.append(("D:\(cName)", subSig))
                        } else {
                            if cRec.attributes.contains(.offline) || cRec.attributes.contains(.symlink) {
                                structMemo[dirId] = nil
                                return nil
                            }
                            entries.append(("F:\(cName):\(cRec.logicalSize)", ""))
                        }
                    }
                    ch = cRec.nextSibling
                }

                entries.sort { $0.0 < $1.0 }
                var hasher = SHA256()
                for (label, sub) in entries {
                    hasher.update(data: Data(label.utf8))
                    hasher.update(data: Data([0]))
                    if !sub.isEmpty {
                        hasher.update(data: Data(sub.utf8))
                    }
                    hasher.update(data: Data([10]))
                }
                let digest = Self.hexString(hasher.finalize())
                structMemo[dirId] = digest
                return digest
            }

            var candDirIds: Set<NodeID> = []
            for (_, ids) in buckets where ids.count >= 2 {
                var byStructure: [String: [NodeID]] = [:]
                for dirId in ids {
                    if let sig = structuralSignature(dirId) {
                        byStructure[sig, default: []].append(dirId)
                    }
                }
                for (_, matchedIds) in byStructure where matchedIds.count >= 2 {
                    candDirIds.formUnion(matchedIds)
                }
            }
            guard !candDirIds.isEmpty else { return ([], [], []) }

            var snapshots: [FolderCandidateSnapshot] = []
            snapshots.reserveCapacity(candDirIds.count)
            var missingFiles: [(NodeID, String, UInt64)] = []
            var zeroByteIds: [NodeID] = []
            var visitedSubtreeNodes: Set<NodeID> = []

            for dirId in candDirIds {
                let rec = tree.nodes[Int(dirId)]
                let path = tree.fullPathUnlocked(of: dirId)
                let name = tree.nameUnlocked(of: dirId)
                let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
                snapshots.append(FolderCandidateSnapshot(
                    nodeId: dirId,
                    path: path,
                    name: name,
                    parentPath: parentPath,
                    parentId: rec.parent,
                    totalSize: rec.logicalSize,
                    fileCount: tree.totalFileCountUnlocked(of: dirId),
                    modifiedAt: TimeInterval(rec.modifiedAt),
                    isProtectedPath: KnownPathAdvisor.advice(forPath: path)?.safety == .systemProtected
                ))

                // Gather any files under this surviving candidate folder whose hash isn't known yet
                var subStack: [NodeID] = [dirId]
                while let n = subStack.popLast() {
                    if !visitedSubtreeNodes.insert(n).inserted { continue }
                    let nRec = tree.nodes[Int(n)]
                    if nRec.isDirectory {
                        var ch = nRec.firstChild
                        while ch != .invalid {
                            subStack.append(ch)
                            ch = tree.nodes[Int(ch)].nextSibling
                        }
                    } else if knownFileHashes[n] == nil && !nRec.attributes.contains(.offline) && !nRec.attributes.contains(.symlink) {
                        if nRec.logicalSize == 0 {
                            zeroByteIds.append(n)
                        } else {
                            missingFiles.append((n, tree.fullPathUnlocked(of: n), nRec.logicalSize))
                        }
                    }
                }
            }

            return (snapshots, missingFiles, zeroByteIds)
        }

        guard !candidateDirs.isEmpty, !isCancelled, !isFoldersSkipped else { return [] }

        // 2. Hash remaining small/unhashed files inside surviving candidate directories IN PARALLEL
        //    with real determinate progress reporting!
        final class Phase4HashState: @unchecked Sendable {
            let lock = NSLock()
            var completed = 0
            var lastPing = CFAbsoluteTimeGetCurrent()
            var hashes: [NodeID: String]
            init(initial: [NodeID: String]) { self.hashes = initial }
        }

        var initialHashes = knownFileHashes
        for nid in emptyFileIds { initialHashes[nid] = "empty" }
        let p4State = Phase4HashState(initial: initialHashes)

        let totalToHash = subtreeFilesToHash.count
        if totalToHash > 0 {
            onProgress?(DuplicateScanProgress(
                phase: .folders,
                completed: 0,
                total: totalToHash,
                groupsFound: fileGroupsCount,
                reclaimableBytes: fileReclaimableBytes
            ))

            // Batch small files in chunks of 32 per worker dispatch to avoid GCD overhead on thousands of tiny files
            let batchSize = 32
            let p4Group = DispatchGroup()

            var idx = 0
            while idx < totalToHash {
                if isCancelled || isFoldersSkipped { break }
                let end = min(idx + batchSize, totalToHash)
                let slice = Array(subtreeFilesToHash[idx..<end])
                idx = end

                p4Group.enter()
                ioSem.wait()
                ioQueue.async {
                    defer {
                        ioSem.signal()
                        p4Group.leave()
                    }
                    if self.isCancelled || self.isFoldersSkipped { return }

                    var localHashes: [(NodeID, String)] = []
                    localHashes.reserveCapacity(slice.count)
                    var processedInSlice = 0

                    for (nid, path, sz) in slice {
                        if self.isCancelled || self.isFoldersSkipped { break }
                        if let h = Self.computeFullSHA256(
                            path: path,
                            expectedSize: sz,
                            isCancelled: { self.isCancelled || self.isFoldersSkipped }
                        ) {
                            localHashes.append((nid, h))
                        }
                        processedInSlice += 1
                    }

                    let (shouldPing, doneNow): (Bool, Int) = p4State.lock.withLock {
                        for (nid, h) in localHashes {
                            p4State.hashes[nid] = h
                        }
                        p4State.completed += processedInSlice
                        let now = CFAbsoluteTimeGetCurrent()
                        let ping = (now - p4State.lastPing >= 0.08) || p4State.completed >= totalToHash
                        if ping { p4State.lastPing = now }
                        return (ping, p4State.completed)
                    }

                    if shouldPing {
                        onProgress?(DuplicateScanProgress(
                            phase: .folders,
                            completed: doneNow,
                            total: totalToHash,
                            groupsFound: fileGroupsCount,
                            reclaimableBytes: fileReclaimableBytes
                        ))
                    }
                }
            }
            p4Group.wait()
        }

        if isCancelled || isFoldersSkipped { return [] }
        let allFileHashes = p4State.hashes

        // 3. Compute deterministic Merkle signature for each candidate directory under read lock
        let groupsBySig: [String: [FolderCandidateSnapshot]] = tree.withReadLock {
            var memo: [NodeID: String?] = [:]

            func folderSignature(_ dirId: NodeID) -> String? {
                if let cached = memo[dirId] { return cached }
                let rec = tree.nodes[Int(dirId)]
                guard !rec.isDeleted, rec.isDirectory else {
                    memo[dirId] = nil
                    return nil
                }

                var childEntries: [(String, String)] = []
                var ch = rec.firstChild
                while ch != .invalid {
                    let cRec = tree.nodes[Int(ch)]
                    if !cRec.isDeleted {
                        let cName = tree.nameUnlocked(of: ch)
                        if cRec.isDirectory {
                            guard let subSig = folderSignature(ch) else {
                                memo[dirId] = nil
                                return nil
                            }
                            childEntries.append(("D:\(cName)", subSig))
                        } else {
                            if cRec.attributes.contains(.offline) || cRec.attributes.contains(.symlink) {
                                memo[dirId] = nil
                                return nil
                            }
                            guard let fh = allFileHashes[ch] else {
                                memo[dirId] = nil
                                return nil
                            }
                            childEntries.append(("F:\(cName):\(cRec.logicalSize)", fh))
                        }
                    }
                    ch = cRec.nextSibling
                }

                childEntries.sort { $0.0 < $1.0 }
                var hasher = SHA256()
                for (label, sig) in childEntries {
                    hasher.update(data: Data(label.utf8))
                    hasher.update(data: Data([0]))
                    hasher.update(data: Data(sig.utf8))
                    hasher.update(data: Data([10]))
                }
                let result = Self.hexString(hasher.finalize())
                memo[dirId] = result
                return result
            }

            var grouped: [String: [FolderCandidateSnapshot]] = [:]
            for snap in candidateDirs {
                if let sig = folderSignature(snap.nodeId) {
                    grouped[sig, default: []].append(snap)
                }
            }
            return grouped
        }

        // 4. Filter to groups with >= 2 folders and prune nested child folders already covered by a duplicate ancestor
        var dupDirIds: Set<NodeID> = []
        for (_, snaps) in groupsBySig where snaps.count >= 2 {
            for s in snaps { dupDirIds.insert(s.nodeId) }
        }

        var result: [DuplicateFolderGroup] = []
        for (sig, snaps) in groupsBySig where snaps.count >= 2 {
            // If every folder in this group has an ancestor that is ALREADY in a duplicate folder group, skip the child noise
            let allCoveredByDuplicateAncestor = tree.withReadLock {
                snaps.allSatisfy { snap in
                    var p = snap.parentId
                    while p != .invalid {
                        if dupDirIds.contains(p) { return true }
                        p = tree.parentUnlocked(of: p)
                    }
                    return false
                }
            }
            if allCoveredByDuplicateAncestor { continue }

            let items = snaps
                .sorted { $0.path < $1.path }
                .map { s in
                    DuplicateFolderItem(
                        nodeId: s.nodeId,
                        path: s.path,
                        name: s.name,
                        parentPath: s.parentPath,
                        totalSize: s.totalSize,
                        fileCount: s.fileCount,
                        modifiedAt: s.modifiedAt,
                        isProtectedPath: s.isProtectedPath
                    )
                }
            guard let first = items.first else { continue }
            result.append(DuplicateFolderGroup(
                signature: sig,
                totalSize: first.totalSize,
                fileCount: first.fileCount,
                items: items
            ))
        }

        result.sort { $0.wastedBytes > $1.wastedBytes }
        return result
    }

    // MARK: - Helpers

    private static func buildSnapshot(from groupsByHash: [String: [DuplicateFileItem]]) -> ([DuplicateGroup], Set<NodeID>) {
        var groups: [DuplicateGroup] = []
        groups.reserveCapacity(groupsByHash.count)
        var ids: Set<NodeID> = []
        for (hash, rawItems) in groupsByHash where rawItems.count >= 2 {
            let items = rawItems.sorted { lhs, rhs in
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.path < rhs.path
            }
            let fileSize = items.first?.logicalSize ?? 0
            let group = DuplicateGroup(sha256: hash, fileSize: fileSize, items: items)
            groups.append(group)
            for item in items { ids.insert(item.nodeId) }
        }
        groups.sort { lhs, rhs in
            if lhs.reclaimableBytes != rhs.reclaimableBytes {
                return lhs.reclaimableBytes > rhs.reclaimableBytes
            }
            if lhs.fileSize != rhs.fileSize {
                return lhs.fileSize > rhs.fileSize
            }
            return lhs.sha256 < rhs.sha256
        }
        return (groups, ids)
    }

    private func makeFileItem(from c: Candidate, isAPFSClone: Bool) -> DuplicateFileItem {
        DuplicateFileItem(
            nodeId: c.nodeId,
            path: c.path,
            name: c.name,
            parentPath: c.parentPath,
            logicalSize: c.logicalSize,
            diskSize: c.diskSize,
            modifiedAt: c.modifiedAt,
            inode: c.inode,
            deviceId: c.deviceId,
            isAPFSClone: isAPFSClone,
            isProtectedPath: c.isProtectedPath
        )
    }

    private func makeEmptyResult(
        rootPath: String,
        focusNodeId: NodeID,
        start: CFAbsoluteTime,
        phase1: Phase1Output,
        skippedClones: Int = 0
    ) -> DuplicateScanResult {
        DuplicateScanResult(
            rootPath: rootPath,
            focusNodeId: focusNodeId,
            fileGroups: [],
            folderGroups: [],
            duplicateNodeIds: [],
            skippedCloudCount: phase1.skippedCloud,
            skippedHardlinkCount: phase1.skippedHardlinks,
            skippedAPFSCloneCount: skippedClones,
            skippedSmallCount: phase1.skippedSmall,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - start
        )
    }
}
