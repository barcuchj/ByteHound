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

    /// Saves the tree (starting from `focusNode`, optionally restricted by `evaluation`) to `url`.
    public static func save(
        tree: DiskTree,
        focusNode: FileNode? = nil,
        evaluation: FilterEvaluation? = nil,
        to url: URL
    ) throws {
        let payload: SnapshotPayload = tree.withReadLock {
            let rootTarget = focusNode ?? tree.root
            let isFiltered = evaluation.map { !$0.filter.isEmpty } ?? false
            let serialized = serializeNode(rootTarget, evaluation: isFiltered ? evaluation : nil)
            return SnapshotPayload(
                formatVersion: 1,
                createdAt: Date().timeIntervalSince1970,
                rootPath: rootTarget.fullPath,
                isVolumeRoot: (rootTarget.id == tree.root.id) && tree.isVolumeRoot,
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
            populateNode(tree.root, from: payload.root, in: tree)
        }
        return tree
    }

    private static func serializeNode(_ node: FileNode, evaluation: FilterEvaluation?) -> SerializedNode {
        var childList: [SerializedNode]? = nil
        var diskSz = node.diskSize
        var logicalSz = node.logicalSize

        if node.isDirectory {
            var kids: [SerializedNode] = []
            kids.reserveCapacity(node.children.count)
            var sumDisk: UInt64 = 0
            var sumLogical: UInt64 = 0
            for ch in node.children {
                if let eval = evaluation, eval.effectiveSize(for: ch) == 0 {
                    continue
                }
                let s = serializeNode(ch, evaluation: evaluation)
                kids.append(s)
                sumDisk &+= s.ds
                sumLogical &+= s.ls
            }
            if evaluation != nil {
                diskSz = sumDisk
                logicalSz = sumLogical
            }
            childList = kids.isEmpty ? nil : kids
        }

        return SerializedNode(
            n: node.name,
            d: node.isDirectory,
            ds: diskSz,
            ls: logicalSz,
            xs: node.xattrSize,
            ct: node.createdAt,
            mt: node.modifiedAt,
            at: node.accessedAt,
            a: node.attributes.rawValue,
            t: node.tag.rawValue,
            c: childList
        )
    }

    private static func populateNode(_ target: FileNode, from src: SerializedNode, in tree: DiskTree) {
        target.diskSize = src.ds
        target.logicalSize = src.ls
        target.xattrSize = src.xs
        target.createdAt = src.ct
        target.modifiedAt = src.mt
        target.accessedAt = src.at
        target.attributes = FileAttributes(rawValue: src.a)
        target.tag = TagColor(rawValue: src.t) ?? .none
        target.isScanned = true

        guard let kids = src.c else { return }
        target.children.reserveCapacity(kids.count)

        var directFiles = 0
        var directFolders = 0
        var totalFiles = 0
        var totalFolders = 0

        for k in kids {
            let child = tree.allocateNode(name: k.n, isDirectory: k.d, parent: target)
            populateNode(child, from: k, in: tree)
            target.children.append(child)
            if k.d {
                directFolders += 1
                totalFolders += 1 + child.totalFolderCount
                totalFiles += child.totalFileCount
            } else {
                directFiles += 1
                totalFiles += 1
            }
        }

        target.directFileCount = directFiles
        target.directFolderCount = directFolders
        target.totalFileCount = totalFiles
        target.totalFolderCount = totalFolders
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
