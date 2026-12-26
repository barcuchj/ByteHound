import Foundation

/// Evaluation result of a `CompiledFilter` over a subtree.
/// Stores filtered size per `NodeID` and tracks folders that directly matched a folder mask
/// (so they render with **BOLD** headers, per SpaceSniffer Manual §6.2).
public struct FilterEvaluation: Sendable {
    public let filter: CompiledFilter
    public let useDiskSize: Bool
    /// Filtered byte size for each visible node ID (only populated when `!filter.isEmpty`).
    public let filteredSizes: [NodeID: UInt64]
    /// Folder IDs whose names matched a positive folder mask (rendered bold).
    public let boldFolderIds: Set<NodeID>
    /// Matched node IDs (used in Gray-Out mode).
    public let matchedNodeIds: Set<NodeID>
    public let totalVisibleBytes: UInt64
    public let totalUnfilteredBytes: UInt64

    public static let unfiltered = FilterEvaluation(
        filter: .empty,
        useDiskSize: true,
        filteredSizes: [:],
        boldFolderIds: [],
        matchedNodeIds: [],
        totalVisibleBytes: 0,
        totalUnfilteredBytes: 0
    )

    @inline(__always)
    public func effectiveSize(for nodeId: NodeID, in tree: DiskTree) -> UInt64 {
        if filter.isEmpty {
            return tree.sizeUnlocked(of: nodeId, useDiskSize: useDiskSize)
        }
        return filteredSizes[nodeId] ?? 0
    }

    @inline(__always)
    public func isMatched(_ nodeId: NodeID) -> Bool {
        if filter.isEmpty { return true }
        return matchedNodeIds.contains(nodeId)
    }
}

public enum FilterEngine {
    /// Pre-resolved extension IDs for a `FileClassCondition` to allow O(1) integer checks per file.
    private struct ResolvedClassCondition {
        let matchingExtIds: Set<UInt16>
        let isNegated: Bool

        @inline(__always)
        func matches(extId: UInt16) -> Bool {
            let hasExt = extId != 0 && matchingExtIds.contains(extId)
            return isNegated ? !hasExt : hasExt
        }
    }

    /// Evaluates `filter` starting from `focusNodeId`. Caller must hold `tree.withReadLock`.
    public static func evaluate(
        filter: CompiledFilter,
        tree: DiskTree,
        root focusNodeId: NodeID,
        useDiskSize: Bool,
        duplicateNodeIds: Set<NodeID> = [],
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> FilterEvaluation {
        let unfilteredTotal = tree.sizeUnlocked(of: focusNodeId, useDiskSize: useDiskSize)
        if filter.isEmpty {
            return FilterEvaluation(
                filter: filter,
                useDiskSize: useDiskSize,
                filteredSizes: [:],
                boldFolderIds: [],
                matchedNodeIds: [],
                totalVisibleBytes: unfilteredTotal,
                totalUnfilteredBytes: unfilteredTotal
            )
        }

        // Resolve extension sets to compact UInt16 IDs once
        let resolvedPosClasses = resolveClasses(filter.positiveClasses, extensionTable: tree.extensionTable)
        let resolvedNegClasses = resolveClasses(filter.negativeClasses, extensionTable: tree.extensionTable)

        var sizes: [NodeID: UInt64] = [:]
        var boldFolders: Set<NodeID> = []
        var matchedIds: Set<NodeID> = []

        // Precompute ancestor folder match state above focusNodeId
        var ancestorPosFolderMatched = false
        var ancestorNegFolderMatched = false
        var ancestorTag: TagColor = .none

        let ancestors = tree.pathNodeIdsUnlocked(of: focusNodeId)
        for ancId in ancestors.dropLast() {
            let rec = tree.nodes[Int(ancId)]
            if rec.tag != .none { ancestorTag = rec.tag }
            if !rec.isRoot {
                if !ancestorPosFolderMatched && matchesAny(filter.positiveFolderMasks, nodeId: ancId, tree: tree) {
                    ancestorPosFolderMatched = true
                }
                if !ancestorNegFolderMatched && matchesAny(filter.negativeFolderMasks, nodeId: ancId, tree: tree) {
                    ancestorNegFolderMatched = true
                }
            }
        }

        let hasPosFolderMasks = !filter.positiveFolderMasks.isEmpty
        let hasPosGroup = !filter.positiveFileMasks.isEmpty
            || !filter.positiveTags.isEmpty
            || !resolvedPosClasses.isEmpty

        @discardableResult
        func walk(
            _ nodeId: NodeID,
            inheritedTag: TagColor,
            posFolderHit: Bool,
            negFolderHit: Bool
        ) -> UInt64 {
            let rec = tree.nodes[Int(nodeId)]
            let effTag = rec.tag != .none ? rec.tag : inheritedTag

            if rec.isDirectory {
                var nextPosHit = posFolderHit
                var nextNegHit = negFolderHit

                if !rec.isRoot {
                    if !nextNegHit && matchesAny(filter.negativeFolderMasks, nodeId: nodeId, tree: tree) {
                        nextNegHit = true
                    }
                    if nextNegHit {
                        return 0
                    }
                    if matchesAny(filter.positiveFolderMasks, nodeId: nodeId, tree: tree) {
                        nextPosHit = true
                        boldFolders.insert(nodeId)
                    }
                }

                var sum: UInt64 = 0
                var child = rec.firstChild
                while child != .invalid {
                    sum &+= walk(
                        child,
                        inheritedTag: effTag,
                        posFolderHit: nextPosHit,
                        negFolderHit: nextNegHit
                    )
                    child = tree.nodes[Int(child)].nextSibling
                }
                if sum > 0 {
                    sizes[nodeId] = sum
                    matchedIds.insert(nodeId)
                }
                return sum
            } else {
                // File evaluation
                if negFolderHit { return 0 }
                if hasPosFolderMasks && !posFolderHit { return 0 }

                if matchesFile(
                    nodeId: nodeId,
                    rec: rec,
                    effectiveTag: effTag,
                    filter: filter,
                    hasPositiveGroup: hasPosGroup,
                    posClasses: resolvedPosClasses,
                    negClasses: resolvedNegClasses,
                    duplicateNodeIds: duplicateNodeIds,
                    tree: tree,
                    now: now
                ) {
                    let sz = rec.size(useDiskSize: useDiskSize)
                    sizes[nodeId] = sz
                    matchedIds.insert(nodeId)
                    return sz
                }
                return 0
            }
        }

        let totalVisible = walk(
            focusNodeId,
            inheritedTag: ancestorTag,
            posFolderHit: ancestorPosFolderMatched,
            negFolderHit: ancestorNegFolderMatched
        )

        return FilterEvaluation(
            filter: filter,
            useDiskSize: useDiskSize,
            filteredSizes: sizes,
            boldFolderIds: boldFolders,
            matchedNodeIds: matchedIds,
            totalVisibleBytes: totalVisible,
            totalUnfilteredBytes: unfilteredTotal
        )
    }

    private static func resolveClasses(
        _ classes: [FileClassCondition],
        extensionTable: [String]
    ) -> [ResolvedClassCondition] {
        guard !classes.isEmpty else { return [] }
        return classes.map { cond in
            var ids: Set<UInt16> = []
            for (idx, ext) in extensionTable.enumerated() where idx > 0 {
                if cond.extensions.contains(ext) {
                    ids.insert(UInt16(idx))
                }
            }
            return ResolvedClassCondition(matchingExtIds: ids, isNegated: cond.isNegated)
        }
    }

    @inline(__always)
    private static func matchesAny(_ masks: [WildcardMask], nodeId: NodeID, tree: DiskTree) -> Bool {
        guard !masks.isEmpty else { return false }
        return tree.withNameUTF8Unlocked(of: nodeId) { bytes in
            for m in masks {
                if m.matchesUTF8CaseInsensitive(bytes) { return true }
            }
            return false
        }
    }

    @inline(__always)
    private static func matchesFile(
        nodeId: NodeID,
        rec: NodeRecord,
        effectiveTag: TagColor,
        filter: CompiledFilter,
        hasPositiveGroup: Bool,
        posClasses: [ResolvedClassCondition],
        negClasses: [ResolvedClassCondition],
        duplicateNodeIds: Set<NodeID>,
        tree: DiskTree,
        now: TimeInterval
    ) -> Bool {
        // 0. Duplicate filter (:dup / |:dup)
        switch filter.duplicateMode {
        case .none:
            break
        case .includeOnly:
            if !duplicateNodeIds.contains(nodeId) { return false }
        case .exclude:
            if duplicateNodeIds.contains(nodeId) { return false }
        }

        // 1. Negative file masks, tags, classes are AND-ed (any hit rejects the file)
        if !filter.negativeFileMasks.isEmpty {
            let rejected = tree.withNameUTF8Unlocked(of: nodeId) { bytes -> Bool in
                for nm in filter.negativeFileMasks {
                    if nm.matchesUTF8CaseInsensitive(bytes) { return true }
                }
                return false
            }
            if rejected { return false }
        }
        for nt in filter.negativeTags {
            if !nt.matches(effectiveTag) { return false }
        }
        for nc in negClasses {
            if !nc.matches(extId: rec.extId) { return false }
        }

        // 2. Positive file masks, positive tags, positive classes are OR-ed together (SpaceSniffer Manual §6.8)
        if hasPositiveGroup {
            var anyPositiveMatched = false
            if !filter.positiveFileMasks.isEmpty {
                anyPositiveMatched = tree.withNameUTF8Unlocked(of: nodeId) { bytes -> Bool in
                    for pm in filter.positiveFileMasks {
                        if pm.matchesUTF8CaseInsensitive(bytes) { return true }
                    }
                    return false
                }
            }
            if !anyPositiveMatched {
                for pt in filter.positiveTags {
                    if pt.matches(effectiveTag) {
                        anyPositiveMatched = true
                        break
                    }
                }
            }
            if !anyPositiveMatched {
                for pc in posClasses {
                    if pc.matches(extId: rec.extId) {
                        anyPositiveMatched = true
                        break
                    }
                }
            }
            if !anyPositiveMatched { return false }
        }

        // 3. Size, Age, and Attribute conditions are AND-ed
        for sc in filter.sizeConditions {
            if !sc.matches(record: rec) { return false }
        }
        for ac in filter.ageConditions {
            if !ac.matches(record: rec, now: now) { return false }
        }
        for at in filter.attributeConditions {
            if !at.matches(rec.attributes) { return false }
        }

        return true
    }
}
