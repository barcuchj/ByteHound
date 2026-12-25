import Foundation
import Compression

/// Serializes and restores reloadable ByteHound Snapshot (`.bhs`) files.
/// Preserves the full scanned tree (or zoomed/filtered subtree), sizes, dates, attributes,
/// temporary tags, and volume free/unknown metrics using zlib-compressed JSON.
public enum SnapshotCodec {
    public static let fileExtension = "bhs"
    private static let magicHeader = Data("BHSN01".utf8)

    public enum SnapshotError: Error, LocalizedError {
        case invalidHeader
        case decompressionFailed
        case corruptedData

        public var errorDescription: String? {
            switch self {
            case .invalidHeader: return "Not a valid ByteHound snapshot (.bhs) file."
            case .decompressionFailed: return "Failed to decompress snapshot data."
            case .corruptedData: return "Snapshot file appears corrupted."
            }
        }
    }

    private struct SnapshotPayload: Codable {
        let formatVersion: Int
        let createdAt: TimeInterval
        let rootPath: String
        let isVolumeRoot: Bool
        let volumeTotalBytes: UInt64
        let volumeAvailableBytes: UInt64
        let root: SerializedNode
    }

    private struct SerializedNode: Codable {
        let n: String        // name
        let d: Bool          // isDirectory
        let ds: UInt64       // diskSize
        let ls: UInt64       // logicalSize
        let xs: UInt64       // xattrSize
        let ct: TimeInterval // createdAt
        let mt: TimeInterval // modifiedAt
        let at: TimeInterval // accessedAt
        let a: UInt32        // attributes rawValue
        let t: UInt8         // tag rawValue
        let c: [SerializedNode]? // children
    }

    /// Saves the tree (starting from `focusNodeId`, optionally restricted by `evaluation`) to `url`.
    public static func save(
        tree: DiskTree,
        focusNodeId: NodeID? = nil,
        evaluation: FilterEvaluation? = nil,
        to url: URL
    ) throws {
        let payload: SnapshotPayload = tree.withReadLock {
            let targetId = focusNodeId.flatMap { tree.isValidUnlocked($0) ? $0 : nil } ?? DiskTree.rootId
            let isFiltered = evaluation.map { !$0.filter.isEmpty } ?? false
            let serialized = serializeNode(targetId, in: tree, evaluation: isFiltered ? evaluation : nil)
            return SnapshotPayload(
                formatVersion: 1,
                createdAt: Date().timeIntervalSince1970,
                rootPath: tree.fullPathUnlocked(of: targetId),
                isVolumeRoot: (targetId == DiskTree.rootId) && tree.isVolumeRoot,
                volumeTotalBytes: tree.volumeTotalBytes,
                volumeAvailableBytes: tree.volumeAvailableBytes,
                root: serialized
            )
        }

        let jsonData = try JSONEncoder().encode(payload)
        let compressed = try compress(jsonData)

        var output = Data()
        output.append(magicHeader)
        var rawLen = UInt64(jsonData.count).littleEndian
        withUnsafeBytes(of: &rawLen) { output.append(contentsOf: $0) }
        output.append(compressed)

        try output.write(to: url, options: .atomic)
    }

    /// Loads a `.bhs` snapshot file into a non-live `DiskTree`.
    public static func load(from url: URL) throws -> DiskTree {
        let data = try Data(contentsOf: url)
        guard data.count > magicHeader.count + 8,
              data.prefix(magicHeader.count) == magicHeader else {
            throw SnapshotError.invalidHeader
        }

        let lenRange = magicHeader.count..<(magicHeader.count + 8)
        let expectedLen = data[lenRange].withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        // Safety bound against crafted/corrupt snapshot headers (max 1 GB uncompressed JSON)
        guard expectedLen > 0, expectedLen <= 1024 * 1024 * 1024 else {
            throw SnapshotError.corruptedData
        }

        let compressedSlice = data.suffix(from: magicHeader.count + 8)
        let jsonData = try decompress(Data(compressedSlice), expectedLength: Int(expectedLen))
        let payload = try JSONDecoder().decode(SnapshotPayload.self, from: jsonData)

        let snapName = url.lastPathComponent
        let tree = DiskTree(
            rootPath: payload.rootPath,
            displayName: payload.root.n,
            isVolumeRoot: payload.isVolumeRoot,
            isSnapshot: true,
            snapshotName: snapName
        )
        tree.updateVolumeMetrics(total: payload.volumeTotalBytes, available: payload.volumeAvailableBytes)

        tree.withWriteLock {
            populateNode(DiskTree.rootId, from: payload.root, in: tree)
        }
        return tree
    }

    private static func serializeNode(
        _ nodeId: NodeID,
        in tree: DiskTree,
        evaluation: FilterEvaluation?
    ) -> SerializedNode {
        let rec = tree.nodes[Int(nodeId)]
        var childList: [SerializedNode]? = nil
        var diskSz = rec.diskSize
        var logicalSz = rec.logicalSize

        if rec.isDirectory {
            var kids: [SerializedNode] = []
            var sumDisk: UInt64 = 0
            var sumLogical: UInt64 = 0
            var ch = rec.firstChild
            while ch != .invalid {
                let next = tree.nodes[Int(ch)].nextSibling
                if let eval = evaluation, eval.effectiveSize(for: ch, in: tree) == 0 {
                    ch = next
                    continue
                }
                let s = serializeNode(ch, in: tree, evaluation: evaluation)
                kids.append(s)
                sumDisk &+= s.ds
                sumLogical &+= s.ls
                ch = next
            }
            if evaluation != nil {
                diskSz = sumDisk
                logicalSz = sumLogical
            }
            childList = kids.isEmpty ? nil : kids
        }

        return SerializedNode(
            n: tree.nameUnlocked(of: nodeId),
            d: rec.isDirectory,
            ds: diskSz,
            ls: logicalSz,
            xs: tree.xattrSizeUnlocked(of: nodeId),
            ct: TimeInterval(rec.createdAt),
            mt: TimeInterval(rec.modifiedAt),
            at: TimeInterval(rec.accessedAt),
            a: rec.attributes.rawValue,
            t: rec.tag.rawValue,
            c: childList
        )
    }

    private static func populateNode(_ targetId: NodeID, from src: SerializedNode, in tree: DiskTree) {
        tree.configureNodeUnlocked(
            targetId,
            diskSize: src.ds,
            logicalSize: src.ls,
            xattrSize: src.xs,
            createdAt: src.ct,
            modifiedAt: src.mt,
            accessedAt: src.at,
            attributes: FileAttributes(rawValue: src.a),
            tag: TagColor(rawValue: src.t) ?? .none,
            isScanned: true
        )

        guard let kids = src.c else { return }

        var directFiles = 0
        var directFolders = 0
        var totalFiles = 0
        var totalFolders = 0

        for k in kids {
            let childId = tree.allocateNodeUnlocked(name: k.n, isDirectory: k.d, parent: targetId)
            populateNode(childId, from: k, in: tree)
            tree.linkChildRawUnlocked(childId, to: targetId)
            if k.d {
                directFolders += 1
                totalFolders += 1 + tree.totalFolderCountUnlocked(of: childId)
                totalFiles += tree.totalFileCountUnlocked(of: childId)
            } else {
                directFiles += 1
                totalFiles += 1
            }
        }

        tree.setDirectoryAllCountsUnlocked(
            targetId,
            directFiles: directFiles,
            directFolders: directFolders,
            totalFiles: totalFiles,
            totalFolders: totalFolders
        )
    }

    // MARK: - Compression (ZLIB)

    private static func compress(_ data: Data) throws -> Data {
        if data.isEmpty { return Data() }
        let dstCapacity = max(64, data.count + 1024)
        var dstBuffer = Data(count: dstCapacity)
        let compressedSize = data.withUnsafeBytes { srcPtr -> Int in
            dstBuffer.withUnsafeMutableBytes { dstPtr -> Int in
                guard let srcBase = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dstBase = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                return compression_encode_buffer(
                    dstBase, dstCapacity,
                    srcBase, data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard compressedSize > 0 else { throw SnapshotError.corruptedData }
        dstBuffer.count = compressedSize
        return dstBuffer
    }

    private static func decompress(_ data: Data, expectedLength: Int) throws -> Data {
        var dstBuffer = Data(count: expectedLength)
        let decodedSize = data.withUnsafeBytes { srcPtr -> Int in
            dstBuffer.withUnsafeMutableBytes { dstPtr -> Int in
                guard let srcBase = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dstBase = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                return compression_decode_buffer(
                    dstBase, expectedLength,
                    srcBase, data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize > 0 else { throw SnapshotError.decompressionFailed }
        dstBuffer.count = decodedSize
        return dstBuffer
    }
}
