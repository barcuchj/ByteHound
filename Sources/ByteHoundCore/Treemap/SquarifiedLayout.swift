import Foundation
import CoreGraphics

public enum TreemapItemKind: Equatable, Sendable {
    case drive
    case folder
    case file
    case freeSpace
    case unknownSpace
    case snapshotFrame
}

/// A single rendered rectangle produced by `SquarifiedLayout`.
public struct TreemapRect: Sendable {
    public let nodeId: NodeID? // nil for synthetic Free/Unknown/SnapshotFrame
    public let name: String
    public let lowercaseExtension: String
    public let sizeBytes: UInt64
    public let kind: TreemapItemKind
    public let frame: CGRect
    public let headerHeight: CGFloat
    public let depth: Int
    public let isExpanded: Bool
    public let isBoldTitle: Bool
    public let isGrayedOut: Bool
    public let isOfflineCloud: Bool
    public let tag: TagColor
    public let blinkUntil: TimeInterval
    public let parentIds: [NodeID] // ancestor IDs for Hover Halo
}

/// Nested Squarified Treemap layout engine faithful to SpaceSniffer's geometry,
/// header nesting, detail depth, aspect bias, Free/Unknown space, and Filter Gray-Out mode.
public enum SquarifiedLayout {
    public struct Options: Sendable {
        public var maxDetailDepth: Int
        public var minElementSizePx: CGFloat
        public var aspectRatioBias: CGFloat // >1 prefers wider, <1 prefers taller
        public var sortItemsBySize: Bool
        public var showFreeSpace: Bool
        public var showUnknownSpace: Bool
        public var filterGrayOut: Bool
        public var headerHeight: CGFloat
        public var padding: CGFloat
        public var selectedAncestorIds: Set<NodeID>

        public init(
            maxDetailDepth: Int = 2,
            minElementSizePx: CGFloat = 10,
            aspectRatioBias: CGFloat = 1.15,
            sortItemsBySize: Bool = true,
            showFreeSpace: Bool = false,
            showUnknownSpace: Bool = false,
            filterGrayOut: Bool = false,
            headerHeight: CGFloat = 17,
            padding: CGFloat = 3,
            selectedAncestorIds: Set<NodeID> = []
        ) {
            self.maxDetailDepth = max(0, maxDetailDepth)
            self.minElementSizePx = max(4, minElementSizePx)
            self.aspectRatioBias = max(0.3, min(3.0, aspectRatioBias))
            self.sortItemsBySize = sortItemsBySize
            self.showFreeSpace = showFreeSpace
            self.showUnknownSpace = showUnknownSpace
            self.filterGrayOut = filterGrayOut
            self.headerHeight = headerHeight
            self.padding = padding
            self.selectedAncestorIds = selectedAncestorIds
        }
    }

    private struct WeightedItem {
        let nodeId: NodeID // `.invalid` for synthetic items
        let syntheticKind: TreemapItemKind?
        let syntheticName: String?
        let weight: Double
        let displaySize: UInt64
        let isGrayedOut: Bool
    }

    /// Computes flat ordered list of nested `TreemapRect`s (parents before children for painter's algorithm).
    /// Caller must hold `tree.withReadLock`.
    public static func compute(
        tree: DiskTree,
        focusNodeId: NodeID,
        bounds: CGRect,
        evaluation: FilterEvaluation,
        options: Options
    ) -> [TreemapRect] {
        guard bounds.width > 4, bounds.height > 4, tree.isValidUnlocked(focusNodeId) else { return [] }

        var output: [TreemapRect] = []
        output.reserveCapacity(512)

        var workingBounds = bounds
        var startDepth = 0

        // Loaded snapshot frame (SpaceSniffer Manual §3.2)
        if tree.isSnapshot, let snapName = tree.snapshotName {
            let frameHeader = options.headerHeight + 2
            output.append(TreemapRect(
                nodeId: nil,
                name: L10n.tr("status.snapshot_frame", snapName),
                lowercaseExtension: "",
                sizeBytes: evaluation.totalVisibleBytes,
                kind: .snapshotFrame,
                frame: workingBounds,
                headerHeight: frameHeader,
                depth: 0,
                isExpanded: true,
                isBoldTitle: false,
                isGrayedOut: false,
                isOfflineCloud: false,
                tag: .none,
                blinkUntil: 0,
                parentIds: []
            ))
            workingBounds = CGRect(
                x: workingBounds.minX + options.padding,
                y: workingBounds.minY + frameHeader,
                width: max(0, workingBounds.width - options.padding * 2),
                height: max(0, workingBounds.height - frameHeader - options.padding)
            )
            startDepth = 1
        }

        // Root / Focus header box
        let isRootFocus = (focusNodeId == DiskTree.rootId)
        let focusRec = tree.nodes[Int(focusNodeId)]
        let focusSize = options.filterGrayOut && !evaluation.filter.isEmpty
            ? focusRec.size(useDiskSize: evaluation.useDiskSize)
            : evaluation.effectiveSize(for: focusNodeId, in: tree)

        let rootHeader = options.headerHeight + 2
        let rootKind: TreemapItemKind = (isRootFocus && tree.isVolumeRoot) ? .drive : .folder
        output.append(TreemapRect(
            nodeId: focusNodeId,
            name: tree.nameUnlocked(of: focusNodeId),
            lowercaseExtension: "",
            sizeBytes: focusSize,
            kind: rootKind,
            frame: workingBounds,
            headerHeight: rootHeader,
            depth: startDepth,
            isExpanded: true,
            isBoldTitle: evaluation.boldFolderIds.contains(focusNodeId),
            isGrayedOut: false,
            isOfflineCloud: false,
            tag: focusRec.tag,
            blinkUntil: tree.blinkUntilUnlocked(of: focusNodeId),
            parentIds: []
        ))

        let innerRect = CGRect(
            x: workingBounds.minX + options.padding,
            y: workingBounds.minY + rootHeader,
            width: max(0, workingBounds.width - options.padding * 2),
            height: max(0, workingBounds.height - rootHeader - options.padding)
        )
        guard innerRect.width > 4, innerRect.height > 4 else { return output }

        layoutChildren(
            of: focusNodeId,
            in: innerRect,
            depth: startDepth + 1,
            parentIds: [focusNodeId],
            tree: tree,
            isRootFocus: isRootFocus,
            evaluation: evaluation,
            options: options,
            output: &output
        )

        return output
    }

    private static func layoutChildren(
        of parentId: NodeID,
        in rect: CGRect,
        depth: Int,
        parentIds: [NodeID],
        tree: DiskTree,
        isRootFocus: Bool,
        evaluation: FilterEvaluation,
        options: Options,
        output: inout [TreemapRect]
    ) {
        let grayOutMode = options.filterGrayOut && !evaluation.filter.isEmpty
        var items: [WeightedItem] = []
        let expectedCount = tree.directFileCountUnlocked(of: parentId) + tree.directFolderCountUnlocked(of: parentId)
        items.reserveCapacity(expectedCount + 2)

        var child = tree.nodes[Int(parentId)].firstChild
        while child != .invalid {
            let rec = tree.nodes[Int(child)]
            let sz: UInt64
            let grayed: Bool
            if grayOutMode {
                sz = rec.size(useDiskSize: evaluation.useDiskSize)
                grayed = !evaluation.isMatched(child)
            } else {
                sz = evaluation.effectiveSize(for: child, in: tree)
                grayed = false
            }
            if sz > 0 {
                items.append(WeightedItem(
                    nodeId: child,
                    syntheticKind: nil,
                    syntheticName: nil,
                    weight: Double(sz),
                    displaySize: sz,
                    isGrayedOut: grayed
                ))
            }
            child = rec.nextSibling
        }

        // Synthetic Free Space & Unknown Space (only at root of a volume, per SpaceSniffer Manual §5.9-5.10)
        if isRootFocus && tree.isVolumeRoot {
            if options.showFreeSpace && tree.volumeAvailableBytes > 0 {
                items.append(WeightedItem(
                    nodeId: .invalid,
                    syntheticKind: .freeSpace,
                    syntheticName: L10n.tr("status.free_space"),
                    weight: Double(tree.volumeAvailableBytes),
                    displaySize: tree.volumeAvailableBytes,
                    isGrayedOut: false
                ))
            }
            if options.showUnknownSpace {
                let rootDisk = tree.nodes[Int(DiskTree.rootId)].diskSize
                let unknown = tree.volumeUsedBytes > rootDisk ? (tree.volumeUsedBytes - rootDisk) : 0
                if unknown > 0 {
                    items.append(WeightedItem(
                        nodeId: .invalid,
                        syntheticKind: .unknownSpace,
                        syntheticName: L10n.tr("status.unknown_space"),
                        weight: Double(unknown),
                        displaySize: unknown,
                        isGrayedOut: false
                    ))
                }
            }
        }

        guard !items.isEmpty else { return }

        if options.sortItemsBySize {
            items.sort { $0.weight > $1.weight }
        }

        let rects = squarify(
            items: items,
            bounds: rect,
            aspectBias: options.aspectRatioBias
        )

        let minPx = options.minElementSizePx
        let expandHeader = options.headerHeight
        let pad = options.padding

        for (item, itemRect) in rects {
            let isSelectedPath = (item.nodeId != .invalid) && options.selectedAncestorIds.contains(item.nodeId)
            if !isSelectedPath && (itemRect.width < minPx || itemRect.height < minPx) {
                continue
            }

            if let synthKind = item.syntheticKind {
                output.append(TreemapRect(
                    nodeId: nil,
                    name: item.syntheticName ?? "",
                    lowercaseExtension: "",
                    sizeBytes: item.displaySize,
                    kind: synthKind,
                    frame: itemRect,
                    headerHeight: 0,
                    depth: depth,
                    isExpanded: false,
                    isBoldTitle: false,
                    isGrayedOut: false,
                    isOfflineCloud: false,
                    tag: .none,
                    blinkUntil: 0,
                    parentIds: parentIds
                ))
                continue
            }

            let nodeId = item.nodeId
            guard nodeId != .invalid else { continue }
            let rec = tree.nodes[Int(nodeId)]

            // Decide if this folder should be expanded (drilled) to show its children
            let canExpandDepth = (depth <= options.maxDetailDepth) || isSelectedPath
            let hasRoomToExpand = itemRect.width >= max(36, minPx * 2.5)
                && itemRect.height >= (expandHeader + pad * 2 + minPx)
            let shouldExpand = rec.isDirectory
                && rec.firstChild != .invalid
                && canExpandDepth
                && hasRoomToExpand

            output.append(TreemapRect(
                nodeId: nodeId,
                name: tree.nameUnlocked(of: nodeId),
                lowercaseExtension: tree.lowercaseExtensionUnlocked(of: nodeId),
                sizeBytes: item.displaySize,
                kind: rec.isDirectory ? .folder : .file,
                frame: itemRect,
                headerHeight: shouldExpand ? expandHeader : 0,
                depth: depth,
                isExpanded: shouldExpand,
                isBoldTitle: evaluation.boldFolderIds.contains(nodeId),
                isGrayedOut: item.isGrayedOut,
                isOfflineCloud: rec.attributes.contains(.offline),
                tag: rec.tag,
                blinkUntil: tree.blinkUntilUnlocked(of: nodeId),
                parentIds: parentIds
            ))

            if shouldExpand {
                let childBounds = CGRect(
                    x: itemRect.minX + pad,
                    y: itemRect.minY + expandHeader,
                    width: max(0, itemRect.width - pad * 2),
                    height: max(0, itemRect.height - expandHeader - pad)
                )
                if childBounds.width >= minPx && childBounds.height >= minPx {
                    var nextParents = parentIds
                    nextParents.append(nodeId)
                    layoutChildren(
                        of: nodeId,
                        in: childBounds,
                        depth: depth + 1,
                        parentIds: nextParents,
                        tree: tree,
                        isRootFocus: false,
                        evaluation: evaluation,
                        options: options,
                        output: &output
                    )
                }
            }
        }
    }

    // MARK: - Squarified Treemap Algorithm

    private static func squarify(
        items: [WeightedItem],
        bounds: CGRect,
        aspectBias: CGFloat
    ) -> [(WeightedItem, CGRect)] {
        let totalWeight = items.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0, bounds.width > 0, bounds.height > 0 else { return [] }

        let totalArea = Double(bounds.width * bounds.height)
        let areas = items.map { ($0.weight / totalWeight) * totalArea }

        var results: [(WeightedItem, CGRect)] = []
        results.reserveCapacity(items.count)

        var remaining = bounds
        var idx = 0

        while idx < items.count && remaining.width > 0.5 && remaining.height > 0.5 {
            // Decide strip orientation using aspectBias (higher bias prefers horizontal tiles)
            let horizontalStrip = (remaining.width / aspectBias) < remaining.height
            let shortSide = Double(horizontalStrip ? remaining.width : remaining.height)
            guard shortSide > 0 else { break }

            var rowEnd = idx + 1
            var rowSum = areas[idx]
            var rowMin = areas[idx]
            var rowMax = areas[idx]
            var currentWorst = worstAspect(sum: rowSum, minA: rowMin, maxA: rowMax, side: shortSide, bias: Double(aspectBias))

            while rowEnd < items.count {
                let nextA = areas[rowEnd]
                let candidateSum = rowSum + nextA
                let candidateMin = min(rowMin, nextA)
                let candidateMax = max(rowMax, nextA)
                let candidateWorst = worstAspect(
                    sum: candidateSum,
                    minA: candidateMin,
                    maxA: candidateMax,
                    side: shortSide,
                    bias: Double(aspectBias)
                )
                if candidateWorst <= currentWorst {
                    rowSum = candidateSum
                    rowMin = candidateMin
                    rowMax = candidateMax
                    currentWorst = candidateWorst
                    rowEnd += 1
                } else {
                    break
                }
            }

            // Lay out items[idx..<rowEnd] along the strip
            if horizontalStrip {
                let stripHeight = min(remaining.height, CGFloat(rowSum / Double(remaining.width)))
                var cursorX = remaining.minX
                for i in idx..<rowEnd {
                    let w: CGFloat
                    if i == rowEnd - 1 {
                        w = max(0, remaining.maxX - cursorX)
                    } else {
                        w = stripHeight > 0 ? CGFloat(areas[i]) / stripHeight : 0
                    }
                    let r = CGRect(x: cursorX, y: remaining.minY, width: w, height: stripHeight)
                    results.append((items[i], r))
                    cursorX += w
                }
                remaining = CGRect(
                    x: remaining.minX,
                    y: remaining.minY + stripHeight,
                    width: remaining.width,
                    height: max(0, remaining.height - stripHeight)
                )
            } else {
                let stripWidth = min(remaining.width, CGFloat(rowSum / Double(remaining.height)))
                var cursorY = remaining.minY
                for i in idx..<rowEnd {
                    let h: CGFloat
                    if i == rowEnd - 1 {
                        h = max(0, remaining.maxY - cursorY)
                    } else {
                        h = stripWidth > 0 ? CGFloat(areas[i]) / stripWidth : 0
                    }
                    let r = CGRect(x: remaining.minX, y: cursorY, width: stripWidth, height: h)
                    results.append((items[i], r))
                    cursorY += h
                }
                remaining = CGRect(
                    x: remaining.minX + stripWidth,
                    y: remaining.minY,
                    width: max(0, remaining.width - stripWidth),
                    height: remaining.height
                )
            }

            idx = rowEnd
        }

        return results
    }

    private static func worstAspect(sum: Double, minA: Double, maxA: Double, side: Double, bias: Double) -> Double {
        guard minA > 0, sum > 0, side > 0 else { return .greatestFiniteMagnitude }
        let s2 = side * side
        let sum2 = sum * sum
        let r1 = (s2 * maxA) / (sum2 * bias)
        let r2 = (sum2 * bias) / (s2 * minA)
        return max(r1, r2)
    }
}
