import Foundation

/// Compact tree node representing a file, directory, or synthetic root/volume.
/// Mutation is synchronized through the owning `DiskTree`'s lock.
public final class FileNode: @unchecked Sendable {
    public let id: UInt64
    public var name: String
    public var lowercaseName: String
    public var lowercaseExtension: String
    public let isDirectory: Bool
    public let isRoot: Bool
    public weak var parent: FileNode?

    /// Root path override (only set on root node).
    public var rootPath: String?

    /// Allocated disk occupation in bytes (blocks * 512 + optional xattr).
    public var diskSize: UInt64 = 0
    /// Logical file size in bytes (st_size).
    public var logicalSize: UInt64 = 0
    /// Extra bytes occupied by extended attributes / resource forks (if enabled).
    public var xattrSize: UInt64 = 0

    public var directFileCount: Int = 0
    public var directFolderCount: Int = 0
    public var totalFileCount: Int = 0
    public var totalFolderCount: Int = 0

    public var createdAt: TimeInterval = 0
    public var modifiedAt: TimeInterval = 0
    public var accessedAt: TimeInterval = 0

    public var attributes: FileAttributes = []
    public var inode: UInt64 = 0
    public var deviceId: UInt64 = 0

    /// Temporary user tag (only own tag is stored; inheritance is computed via `effectiveTag`).
    public var tag: TagColor = .none

    /// Monotonic/wall timestamp until which this element should visually blink.
    public var blinkUntil: TimeInterval = 0

    /// True if this directory has completed scanning at least once.
    public var isScanned: Bool = false

    public var children: [FileNode] = []

    public init(
        id: UInt64,
        name: String,
        isDirectory: Bool,
        isRoot: Bool = false,
        rootPath: String? = nil,
        parent: FileNode? = nil
    ) {
        self.id = id
        self.name = name
        self.lowercaseName = name.lowercased()
        if !isDirectory, let dotIdx = name.lastIndex(of: "."), dotIdx != name.startIndex {
            let extStart = name.index(after: dotIdx)
            self.lowercaseExtension = String(name[extStart...]).lowercased()
        } else {
            self.lowercaseExtension = ""
        }
        self.isDirectory = isDirectory
        self.isRoot = isRoot
        self.rootPath = rootPath
        self.parent = parent
    }

    /// Computes full POSIX path without duplicating path strings across hundreds of thousands of nodes.
    public var fullPath: String {
        if let rootPath { return rootPath }
        var components: [String] = []
        var cursor: FileNode? = self
        var base = "/"
        while let node = cursor {
            if let rp = node.rootPath {
                base = rp
                break
            }
            components.append(node.name)
            cursor = node.parent
        }
        components.reverse()
        if components.isEmpty { return base }
        if base == "/" {
            return "/" + components.joined(separator: "/")
        }
        return base.hasSuffix("/")
            ? base + components.joined(separator: "/")
            : base + "/" + components.joined(separator: "/")
    }

    /// Inherits tag from parent folders when own tag is `.none`.
    public var effectiveTag: TagColor {
        var cursor: FileNode? = self
        while let node = cursor {
            if node.tag != .none {
                return node.tag
            }
            cursor = node.parent
        }
        return .none
    }

    public func size(useDiskSize: Bool) -> UInt64 {
        useDiskSize ? diskSize : logicalSize
    }

    /// Ancestor chain from root down to self.
    public func pathNodes() -> [FileNode] {
        var result: [FileNode] = []
        var cursor: FileNode? = self
        while let node = cursor {
            result.append(node)
            cursor = node.parent
        }
        result.reverse()
        return result
    }

    /// Checks whether `ancestor` is self or an ancestor of self.
    public func isDescendant(of ancestor: FileNode) -> Bool {
        var cursor: FileNode? = self
        while let node = cursor {
            if node.id == ancestor.id { return true }
            cursor = node.parent
        }
        return false
    }
}
