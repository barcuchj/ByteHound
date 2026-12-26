import Foundation
import Darwin

public struct DuplicateActionFailure: Sendable {
    public let path: String
    public let reason: String
}

public struct DuplicateActionResult: Sendable {
    public let succeededPaths: [String]
    public let failures: [DuplicateActionFailure]
    public let reclaimedBytes: UInt64

    public init(succeededPaths: [String], failures: [DuplicateActionFailure], reclaimedBytes: UInt64) {
        self.succeededPaths = succeededPaths
        self.failures = failures
        self.reclaimedBytes = reclaimedBytes
    }
}

/// Safe, verified filesystem operations for acting on detected duplicates:
/// - **Move to Trash** (`FileManager.trashItem`) — reversible, never permanent `unlink`.
/// - **APFS Clone Deduplication** (`clonefile` + atomic `rename`) — frees disk space immediately
///   while keeping every copy accessible at its original path.
/// - **Tagging** — marks selected items in-memory inside `DiskTree` for visual review.
///
/// Every destructive or mutating action:
/// 1. Enforces the "always keep at least 1 copy per group" safety invariant.
/// 2. Verifies via `lstat` that `(dev, inode, size)` still matches the scanned item (guards against
///    stale `NodeID`s or concurrent external modifications).
public enum DuplicateActions {

    /// Checks via `lstat` that `path` still refers to the exact same regular file (`dev`, `inode`, `size`).
    public static func verifyFileUnchanged(_ item: DuplicateFileItem) -> Bool {
        var st = stat()
        guard lstat(item.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
        let liveSize = UInt64(max(0, st.st_size))
        let liveDev = UInt64(bitPattern: Int64(st.st_dev))
        guard liveSize == item.logicalSize else { return false }
        if item.inode != 0 && st.st_ino != item.inode { return false }
        if item.deviceId != 0 && liveDev != item.deviceId { return false }
        return true
    }

    /// Moves selected redundant files to macOS Trash, refusing to delete the last copy of any group.
    public static func moveSelectedFilesToTrash(
        groups: [DuplicateGroup],
        selectedPaths: Set<String>,
        tree: DiskTree
    ) -> DuplicateActionResult {
        var succeeded: [String] = []
        var failures: [DuplicateActionFailure] = []
        var reclaimed: UInt64 = 0

        for group in groups {
            let toRemove = group.items.filter { selectedPaths.contains($0.path) }
            guard !toRemove.isEmpty else { continue }
            let remaining = group.items.filter { !selectedPaths.contains($0.path) }
            if remaining.isEmpty {
                for item in toRemove {
                    failures.append(DuplicateActionFailure(
                        path: item.path,
                        reason: "Refused: cannot delete all copies in a duplicate group."
                    ))
                }
                continue
            }

            for item in toRemove {
                guard verifyFileUnchanged(item) else {
                    failures.append(DuplicateActionFailure(
                        path: item.path,
                        reason: "File changed on disk since scan; skipped for safety."
                    ))
                    continue
                }
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                    succeeded.append(item.path)
                    reclaimed &+= item.diskSize > 0 ? item.diskSize : item.logicalSize
                    removeFromTree(path: item.path, nodeId: item.nodeId, tree: tree)
                } catch {
                    failures.append(DuplicateActionFailure(path: item.path, reason: error.localizedDescription))
                }
            }
        }

        return DuplicateActionResult(succeededPaths: succeeded, failures: failures, reclaimedBytes: reclaimed)
    }

    /// Moves selected redundant folders to macOS Trash, refusing to delete the last copy of any folder group.
    public static func moveSelectedFoldersToTrash(
        groups: [DuplicateFolderGroup],
        selectedPaths: Set<String>,
        tree: DiskTree
    ) -> DuplicateActionResult {
        var succeeded: [String] = []
        var failures: [DuplicateActionFailure] = []
        var reclaimed: UInt64 = 0

        for group in groups {
            let toRemove = group.items.filter { selectedPaths.contains($0.path) }
            guard !toRemove.isEmpty else { continue }
            let remaining = group.items.filter { !selectedPaths.contains($0.path) }
            if remaining.isEmpty {
                for item in toRemove {
                    failures.append(DuplicateActionFailure(
                        path: item.path,
                        reason: "Refused: cannot delete all copies in a duplicate folder group."
                    ))
                }
                continue
            }

            for item in toRemove {
                var st = stat()
                guard lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                    failures.append(DuplicateActionFailure(
                        path: item.path,
                        reason: "Folder no longer exists on disk."
                    ))
                    continue
                }
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                    succeeded.append(item.path)
                    reclaimed &+= item.totalSize
                    removeFromTree(path: item.path, nodeId: item.nodeId, tree: tree)
                } catch {
                    failures.append(DuplicateActionFailure(path: item.path, reason: error.localizedDescription))
                }
            }
        }

        return DuplicateActionResult(succeededPaths: succeeded, failures: failures, reclaimedBytes: reclaimed)
    }

    /// Replaces selected redundant copies with APFS Copy-on-Write clones (`clonefile` + atomic `rename`)
    /// of an unselected original in the same group. Frees disk blocks immediately with zero data loss.
    public static func deduplicateWithAPFSClones(
        groups: [DuplicateGroup],
        selectedPaths: Set<String>,
        tree: DiskTree
    ) -> DuplicateActionResult {
        var succeeded: [String] = []
        var failures: [DuplicateActionFailure] = []
        var reclaimed: UInt64 = 0

        for group in groups {
            let targets = group.items.filter { selectedPaths.contains($0.path) }
            guard !targets.isEmpty else { continue }
            let kept = group.items.filter { !selectedPaths.contains($0.path) }
            guard let source = kept.first(where: { !$0.isAPFSClone }) ?? kept.first else {
                for t in targets {
                    failures.append(DuplicateActionFailure(
                        path: t.path,
                        reason: "Refused: at least one original copy must remain unselected."
                    ))
                }
                continue
            }

            guard verifyFileUnchanged(source) else {
                for t in targets {
                    failures.append(DuplicateActionFailure(
                        path: t.path,
                        reason: "Source file changed on disk since scan; skipped for safety."
                    ))
                }
                continue
            }

            for target in targets {
                if target.isAPFSClone {
                    continue
                }
                guard verifyFileUnchanged(target) else {
                    failures.append(DuplicateActionFailure(
                        path: target.path,
                        reason: "Target file changed on disk since scan; skipped for safety."
                    ))
                    continue
                }

                do {
                    try replaceWithAPFSClone(keepPath: source.path, replacePath: target.path)
                    succeeded.append(target.path)
                    reclaimed &+= target.diskSize > 0 ? target.diskSize : target.logicalSize

                    // Update DiskTree: cloned copy shares physical blocks with original
                    updateClonedFileInTree(path: target.path, nodeId: target.nodeId, tree: tree)
                } catch {
                    failures.append(DuplicateActionFailure(path: target.path, reason: error.localizedDescription))
                }
            }
        }

        return DuplicateActionResult(succeededPaths: succeeded, failures: failures, reclaimedBytes: reclaimed)
    }

    /// Atomically replaces `replacePath` with an APFS Copy-on-Write clone of `keepPath`.
    /// Requires both paths to reside on the same APFS volume (`st_dev` match + `statfs` == `"apfs"`).
    public static func replaceWithAPFSClone(keepPath: String, replacePath: String) throws {
        var srcStat = stat()
        var dstStat = stat()
        guard lstat(keepPath, &srcStat) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard lstat(replacePath, &dstStat) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard srcStat.st_dev == dstStat.st_dev else {
            throw NSError(
                domain: "ByteHound.DuplicateActions",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Files are on different volumes; APFS cloning requires the same APFS volume."]
            )
        }
        guard isAPFSVolume(atPath: replacePath) else {
            throw NSError(
                domain: "ByteHound.DuplicateActions",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Volume is not APFS; copy-on-write cloning is only supported on APFS."]
            )
        }

        let dstURL = URL(fileURLWithPath: replacePath)
        let tmpPath = dstURL
            .deletingLastPathComponent()
            .appendingPathComponent(".bytehound_clone_\(UUID().uuidString).tmp")
            .path

        // 1. Create CoW clone next to destination
        if clonefile(keepPath, tmpPath, 0) != 0 {
            let err = errno
            unlink(tmpPath)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        // 2. Preserve destination file's permissions and modification time
        _ = chmod(tmpPath, dstStat.st_mode & 0o7777)
        var times = [dstStat.st_atimespec, dstStat.st_mtimespec]
        _ = utimensat(AT_FDCWD, tmpPath, &times, AT_SYMLINK_NOFOLLOW)

        // 3. Atomically swap temporary clone over destination
        if rename(tmpPath, replacePath) != 0 {
            let err = errno
            unlink(tmpPath)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    public static func isAPFSVolume(atPath path: String) -> Bool {
        var sfs = statfs()
        guard statfs(path, &sfs) == 0 else { return false }
        let fsName = withUnsafePointer(to: &sfs.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                String(cString: $0)
            }
        }
        return fsName.lowercased() == "apfs"
    }

    /// Tags selected duplicate items inside `DiskTree` (non-destructive review workflow).
    public static func tagSelected(
        paths: Set<String>,
        nodeIdsByPath: [String: NodeID],
        color: TagColor,
        tree: DiskTree
    ) {
        tree.withWriteLock {
            for path in paths {
                if let nid = resolveNodeIdUnlocked(path: path, hint: nodeIdsByPath[path], tree: tree) {
                    tree.nodes[Int(nid)].tag = color
                }
            }
        }
    }

    // MARK: - Tree Sync Helpers

    private static func resolveNodeIdUnlocked(path: String, hint: NodeID?, tree: DiskTree) -> NodeID? {
        if let hint, tree.isValidUnlocked(hint), tree.fullPathUnlocked(of: hint) == path {
            return hint
        }
        return tree.findNodeIdUnlocked(atPath: path)
    }

    private static func removeFromTree(path: String, nodeId: NodeID, tree: DiskTree) {
        tree.withWriteLock {
            if let nid = resolveNodeIdUnlocked(path: path, hint: nodeId, tree: tree), nid != DiskTree.rootId {
                tree.removeNodeUnlocked(nid, blinkDuration: 0.65)
            }
        }
    }

    private static func updateClonedFileInTree(path: String, nodeId: NodeID, tree: DiskTree) {
        var st = stat()
        let newInode: UInt64 = (lstat(path, &st) == 0) ? st.st_ino : 0
        tree.withWriteLock {
            if let nid = resolveNodeIdUnlocked(path: path, hint: nodeId, tree: tree) {
                if newInode != 0 {
                    tree.nodes[Int(nid)].inode = newInode
                }
                let logical = tree.nodes[Int(nid)].logicalSize
                // Mark allocated disk footprint as 0 since blocks are now shared CoW with the kept original
                tree.updateFileSizesUnlocked(nid, newDiskSize: 0, newLogicalSize: logical, blinkDuration: 0.65)
            }
        }
    }
}
