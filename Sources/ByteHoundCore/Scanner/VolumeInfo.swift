import Foundation

public struct VolumeInfo: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let totalBytes: UInt64
    public let availableBytes: UInt64
    public let isRemovable: Bool
    public let isLocal: Bool
    public let isRootVolume: Bool
    public let fileSystemType: String

    public var usedBytes: UInt64 {
        totalBytes >= availableBytes ? (totalBytes - availableBytes) : 0
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(usedBytes) / Double(totalBytes))
    }

    public static func mountedVolumes() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey,
            .volumeIsInternalKey,
            .volumeIsBrowsableKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }

        var result: [VolumeInfo] = []
        for url in urls {
            let path = url.path
            // Skip synthetic macOS system snapshots/preboot/recovery/VM if surfaced
            if path.hasPrefix("/System/Volumes/") { continue }
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let total = UInt64(max(0, vals.volumeTotalCapacity ?? 0))
            let availImportant = vals.volumeAvailableCapacityForImportantUsage
            let availRaw = vals.volumeAvailableCapacity
            let avail = UInt64(max(0, Int64(availImportant ?? Int64(availRaw ?? 0))))
            let name = vals.volumeName ?? (path == "/" ? "Macintosh HD" : url.lastPathComponent)
            let isRemovable = vals.volumeIsRemovable ?? false
            let isLocal = vals.volumeIsLocal ?? true

            var fsType = "APFS"
            var sfs = statfs()
            if statfs(path, &sfs) == 0 {
                let raw = withUnsafePointer(to: &sfs.f_fstypename) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                        String(cString: $0)
                    }
                }
                if !raw.isEmpty { fsType = raw.uppercased() }
            }

            result.append(VolumeInfo(
                id: path,
                name: name,
                path: path,
                totalBytes: total,
                availableBytes: avail,
                isRemovable: isRemovable,
                isLocal: isLocal,
                isRootVolume: path == "/",
                fileSystemType: fsType
            ))
        }

        return result.sorted { lhs, rhs in
            if lhs.isRootVolume != rhs.isRootVolume { return lhs.isRootVolume }
            if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func capacity(forPath path: String) -> (total: UInt64, available: UInt64, isVolumeRoot: Bool)? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeURLKey
        ]
        guard let vals = try? url.resourceValues(forKeys: keys) else { return nil }
        let total = UInt64(max(0, vals.volumeTotalCapacity ?? 0))
        let avail = UInt64(max(0, Int64(vals.volumeAvailableCapacityForImportantUsage ?? Int64(vals.volumeAvailableCapacity ?? 0))))
        let volPath = vals.volume?.path ?? ""
        let normPath = DiskTree.normalizePath(path)
        let isVolRoot = !volPath.isEmpty && DiskTree.normalizePath(volPath) == normPath
        return (total, avail, isVolRoot)
    }
}
