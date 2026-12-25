import Foundation

/// Compact 32-bit index identifying a node inside a `DiskTree`'s flat arena.
/// Supports up to ~4.29 billion nodes while cutting reference & map overhead by 2x-4x.
public typealias NodeID = UInt32

public extension NodeID {
    /// Sentinel value representing "no node" (missing parent, end of sibling list, etc.).
    static let invalid: NodeID = UInt32.max
}

/// Fixed-size 64-byte (single CPU cache line) flat node record stored contiguously in `DiskTree`.
/// Zero heap allocations, zero ARC traffic, zero padding bytes.
///
/// Memory layout (64 bytes, 8-byte aligned):
/// - 0..7   : `diskSize` (UInt64)
/// - 8..15  : `logicalSize` (UInt64)
/// - 16..23 : `inode` (UInt64)
/// - 24..27 : `parent` (NodeID / UInt32)
/// - 28..31 : `firstChild` (NodeID / UInt32)
/// - 32..35 : `nextSibling` (NodeID / UInt32)
/// - 36..39 : `nameOffset` (UInt32 into DiskTree.namePool)
/// - 40..41 : `nameLength` (UInt16 UTF-8 byte length)
/// - 42..43 : `extId` (UInt16 interned lowercase extension index; 0 = "")
/// - 44..47 : `createdAt` (UInt32 Unix seconds)
/// - 48..51 : `modifiedAt` (UInt32 Unix seconds)
/// - 52..55 : `accessedAt` (UInt32 Unix seconds)
/// - 56..59 : `dirIndex` (UInt32 into DiskTree.dirMeta; UInt32.max for files)
/// - 60..61 : `attributesRaw` (UInt16 packed FileAttributes)
/// - 62     : `flagsAndTag` (UInt8: bits 0..2 TagColor, bit 3 isDir, bit 4 isRoot, bit 5 isScanned, bit 6 isDeleted)
/// - 63     : `deviceIndex` (UInt8 into DiskTree.deviceTable)
public struct NodeRecord: Sendable {
    public static let noDirMeta: UInt32 = UInt32.max

    // Bit layout inside `flagsAndTag`
    private static let tagMask: UInt8       = 0x07 // bits 0..2
    private static let dirBit: UInt8        = 1 << 3
    private static let rootBit: UInt8       = 1 << 4
    private static let scannedBit: UInt8    = 1 << 5
    private static let deletedBit: UInt8    = 1 << 6

    public var diskSize: UInt64 = 0
    public var logicalSize: UInt64 = 0
    public var inode: UInt64 = 0

    public var parent: NodeID = .invalid
    public var firstChild: NodeID = .invalid
    public var nextSibling: NodeID = .invalid

    public var nameOffset: UInt32 = 0
    public var nameLength: UInt16 = 0
    public var extId: UInt16 = 0

    public var createdAt: UInt32 = 0
    public var modifiedAt: UInt32 = 0
    public var accessedAt: UInt32 = 0

    public var dirIndex: UInt32 = NodeRecord.noDirMeta
    public var attributesRaw: UInt16 = 0
    public var flagsAndTag: UInt8 = 0
    public var deviceIndex: UInt8 = 0

    @inline(__always)
    public var isDirectory: Bool {
        get { (flagsAndTag & Self.dirBit) != 0 }
        set {
            if newValue { flagsAndTag |= Self.dirBit }
            else { flagsAndTag &= ~Self.dirBit }
        }
    }

    @inline(__always)
    public var isRoot: Bool {
        get { (flagsAndTag & Self.rootBit) != 0 }
        set {
            if newValue { flagsAndTag |= Self.rootBit }
            else { flagsAndTag &= ~Self.rootBit }
        }
    }

    @inline(__always)
    public var isScanned: Bool {
        get { (flagsAndTag & Self.scannedBit) != 0 }
        set {
            if newValue { flagsAndTag |= Self.scannedBit }
            else { flagsAndTag &= ~Self.scannedBit }
        }
    }

    @inline(__always)
    public var isDeleted: Bool {
        get { (flagsAndTag & Self.deletedBit) != 0 }
        set {
            if newValue { flagsAndTag |= Self.deletedBit }
            else { flagsAndTag &= ~Self.deletedBit }
        }
    }

    @inline(__always)
    public var tag: TagColor {
        get { TagColor(rawValue: flagsAndTag & Self.tagMask) ?? .none }
        set { flagsAndTag = (flagsAndTag & ~Self.tagMask) | (newValue.rawValue & Self.tagMask) }
    }

    @inline(__always)
    public var attributes: FileAttributes {
        get { FileAttributes(rawValue: UInt32(attributesRaw)) }
        set { attributesRaw = UInt16(truncatingIfNeeded: newValue.rawValue) }
    }

    @inline(__always)
    public func size(useDiskSize: Bool) -> UInt64 {
        useDiskSize ? diskSize : logicalSize
    }

    @inline(__always)
    public static func packTimestamp(_ ts: TimeInterval) -> UInt32 {
        if ts <= 0 { return 0 }
        if ts >= Double(UInt32.max) { return UInt32.max }
        return UInt32(ts)
    }

    public init() {}
}

/// Directory-only metadata stored in a compact side array (only ~10% of nodes are directories).
public struct DirMeta: Sendable {
    public var directFileCount: UInt32 = 0
    public var directFolderCount: UInt32 = 0
    public var totalFileCount: UInt32 = 0
    public var totalFolderCount: UInt32 = 0
    public var lastChild: NodeID = .invalid

    public init() {}
}
