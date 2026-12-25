import Foundation

/// Evaluation result of a `CompiledFilter` over a subtree.
/// Stores filtered size per node ID and tracks folders that directly matched a folder mask
/// (so they render with **BOLD** headers, per SpaceSniffer Manual §6.2).
public struct FilterEvaluation: Sendable {
    public let filter: CompiledFilter
    public let useDiskSize: Bool
    /// Filtered byte size for each visible node ID (only populated when `!filter.isEmpty`).
    public let filteredSizes: [UInt64: UInt64]
    /// Folder IDs whose names matched a positive folder mask (rendered bold).
    public let boldFolderIds: Set<UInt64>
    /// Leaf file IDs that matched the filter (used in Gray-Out mode).
    public let matchedNodeIds: Set<UInt64>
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

    public func effectiveSize(for node: FileNode) -> UInt64 {
        if filter.isEmpty {
            return node.size(useDiskSize: useDiskSize)
        }
        return filteredSizes[node.id] ?? 0
    }

    public func isMatched(_ node: FileNode) -> Bool {
        if filter.isEmpty { return true }
        return matchedNodeIds.contains(node.id)
    }
}

public enum FilterEngine {
    /// Evaluates `filter` starting from `focusNode`. Caller should hold `tree.withReadLock`.
    public static func evaluate(
        filter: CompiledFilter,
        root focusNode: FileNode,
        useDiskSize: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> FilterEvaluation {
        let unfilteredTotal = focusNode.size(useDiskSize: useDiskSize)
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

        var sizes: [UInt64: UInt64] = [:]
        var boldFolders: Set<UInt64> = []
        var matchedIds: Set<UInt64> = []

        // Precompute ancestor folder match state above focusNode
        var ancestorPosFolderMatched = false
        var ancestorNegFolderMatched = false
        var ancestorTag: TagColor = .none

        let ancestors = focusNode.pathNodes()
        for anc in ancestors.dropLast() {
            if anc.tag != .none { ancestorTag = anc.tag }
            if !anc.isRoot {
                if !ancestorPosFolderMatched && matchesAny(filter.positiveFolderMasks, name: anc.lowercaseName) {
                    ancestorPosFolderMatched = true
                }
                if !ancestorNegFolderMatched && matchesAny(filter.negativeFolderMasks, name: anc.lowercaseName) {
                    ancestorNegFolderMatched = true
                }
            }
        }

        let hasPosFolderMasks = !filter.positiveFolderMasks.isEmpty

        @discardableResult
        func walk(
            _ node: FileNode,
            inheritedTag: TagColor,
            posFolderHit: Bool,
            negFolderHit: Bool
        ) -> UInt64 {
            let effTag = node.tag != .none ? node.tag : inheritedTag

            if node.isDirectory {
                var nextPosHit = posFolderHit
                var nextNegHit = negFolderHit

                if !node.isRoot {
                    if !nextNegHit && matchesAny(filter.negativeFolderMasks, name: node.lowercaseName) {
                        nextNegHit = true
                    }
                    if nextNegHit {
                        return 0
                    }
                    if matchesAny(filter.positiveFolderMasks, name: node.lowercaseName) {
                        nextPosHit = true
                        boldFolders.insert(node.id)
                    }
                }

                // Short-circuit if folder itself is excluded by a negative tag filter (e.g. `|:red`)
                // and none of its children can override an inherited tag? Wait: children CAN override
                // with another own tag, so we still check children unless no children exist.
                var sum: UInt64 = 0
                for child in node.children {
                    sum &+= walk(
                        child,
                        inheritedTag: effTag,
                        posFolderHit: nextPosHit,
                        negFolderHit: nextNegHit
                    )
                }
                if sum > 0 {
                    sizes[node.id] = sum
                    matchedIds.insert(node.id)
                }
                return sum
            } else {
                // File evaluation
                if negFolderHit { return 0 }
                if hasPosFolderMasks && !posFolderHit { return 0 }

                if matchesFile(node: node, effectiveTag: effTag, filter: filter, now: now) {
                    let sz = node.size(useDiskSize: useDiskSize)
                    sizes[node.id] = sz
                    matchedIds.insert(node.id)
                    return sz
                }
                return 0
            }
        }

        let totalVisible = walk(
            focusNode,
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

    private static func matchesAny(_ masks: [WildcardMask], name: String) -> Bool {
        for m in masks {
            if m.matchesLowercase(name) { return true }
        }
        return false
    }

    private static func matchesFile(
        node: FileNode,
        effectiveTag: TagColor,
        filter: CompiledFilter,
        now: TimeInterval
    ) -> Bool {
        // 1. Negative file masks, tags, classes are AND-ed (any hit rejects the file)
        for nm in filter.negativeFileMasks {
            if nm.matchesLowercase(node.lowercaseName) { return false }
        }
        for nt in filter.negativeTags {
            if !nt.matches(effectiveTag) { return false }
        }
        for nc in filter.negativeClasses {
            if !nc.matches(node: node) { return false }
        }

        // 2. Positive file masks, positive tags, positive classes are OR-ed together (SpaceSniffer Manual §6.8)
        let hasPositiveGroup = !filter.positiveFileMasks.isEmpty
            || !filter.positiveTags.isEmpty
            || !filter.positiveClasses.isEmpty
        if hasPositiveGroup {
            var anyPositiveMatched = false
            for pm in filter.positiveFileMasks {
                if pm.matchesLowercase(node.lowercaseName) {
                    anyPositiveMatched = true
                    break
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
                for pc in filter.positiveClasses {
                    if pc.matches(node: node) {
                        anyPositiveMatched = true
                        break
                    }
                }
            }
            if !anyPositiveMatched { return false }
        }

        // 3. Size, Age, and Attribute conditions are AND-ed
        for sc in filter.sizeConditions {
            if !sc.matches(node: node) { return false }
        }
        for ac in filter.ageConditions {
            if !ac.matches(node: node, now: now) { return false }
        }
        for at in filter.attributeConditions {
            if !at.matches(node.attributes) { return false }
        }

        return true
    }
}
