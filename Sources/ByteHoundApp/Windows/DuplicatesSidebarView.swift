import AppKit
import SwiftUI
import ByteHoundCore

/// Drives the collapsible right-hand Duplicates sidebar in `MainWindowController`.
@MainActor
final class DuplicatesViewModel: ObservableObject {
    enum Tab: Int, CaseIterable {
        case files = 0
        case folders = 1
    }

    enum MinSizePreset: UInt64, CaseIterable, Identifiable {
        case all = 1
        case hundredKB = 102_400
        case oneMB = 1_048_576
        case tenMB = 10_485_760
        case hundredMB = 104_857_600

        var id: UInt64 { rawValue }

        var title: String {
            switch self {
            case .all: return L10n.tr("dup.min_size.all")
            case .hundredKB: return "≥ 100 KB"
            case .oneMB: return "≥ 1 MB"
            case .tenMB: return "≥ 10 MB"
            case .hundredMB: return "≥ 100 MB"
            }
        }
    }

    let session: ScanSession

    @Published var isScanning: Bool = false
    @Published var progress: DuplicateScanProgress?
    @Published var result: DuplicateScanResult?
    @Published var pendingResult: DuplicateScanResult?
    @Published var isPointerOverList: Bool = false
    @Published var hasUserInteractedDuringScan: Bool = false
    @Published var activeTab: Tab = .files

    // Scan options
    @Published var minSizePreset: MinSizePreset = .oneMB
    @Published var skipCloud: Bool = true
    @Published var skipAPFSClones: Bool = true
    @Published var respectActiveFilter: Bool = true
    @Published var showOptions: Bool = false

    // Selection & UI state
    @Published var selectedFilePaths: Set<String> = []
    @Published var selectedFolderPaths: Set<String> = []
    @Published var expandedGroupIds: Set<String> = []
    @Published var activeGroupId: String?
    @Published var contextFolderPath: String?
    @Published var contextFolderName: String?
    @Published var highlightOnMap: Bool = false
    @Published var statusMessage: String?
    @Published var statusIsError: Bool = false
    @Published var isExecutingAction: Bool = false

    // Callbacks wired by MainWindowController
    var currentScanContext: (() -> (focusNodeId: NodeID, evaluation: FilterEvaluation))?
    var onClose: (() -> Void)?
    var onToggleMapHighlight: ((Bool) -> Void)?
    var onHighlightNodes: ((Set<NodeID>, Set<NodeID>) -> Void)?
    var onZoomToFolderPath: ((String) -> Void)?
    var onQuickLookPath: ((String) -> Void)?
    var onAutoStretchSidebar: ((CGFloat, Bool) -> Void)?
    var onFilesystemModified: (() -> Void)?

    private var activeFinder: DuplicateFinder?
    private var didInitialAutoStretch: Bool = false

    var isDetectingFolders: Bool {
        isScanning && progress?.phase == .folders
    }

    /// True whenever mutating/reordering the visible list could shift rows under the user's cursor.
    var isListFrozen: Bool {
        guard result != nil else { return false }
        return isPointerOverList
            || hasUserInteractedDuringScan
            || !selectedFilePaths.isEmpty
            || !selectedFolderPaths.isEmpty
    }

    var pendingNewFileGroupCount: Int {
        guard let pendingResult, let result else { return 0 }
        return max(0, pendingResult.fileGroups.count - result.fileGroups.count)
    }

    var pendingAddedBytes: UInt64 {
        guard let pendingResult, let result else { return 0 }
        let cur = result.totalReclaimableBytes
        let pend = pendingResult.totalReclaimableBytes
        return pend > cur ? pend - cur : 0
    }

    var hasPendingListUpdate: Bool {
        guard let pendingResult, let result else { return false }
        if pendingResult.fileGroups.count != result.fileGroups.count { return true }
        if pendingResult.fileGroups.map(\.id) != result.fileGroups.map(\.id) { return true }
        if !isScanning && pendingResult.folderGroups.count != result.folderGroups.count { return true }
        return false
    }

    init(session: ScanSession) {
        self.session = session
        if let existing = session.duplicateResult {
            self.result = existing
            self.expandedGroupIds = Set(existing.fileGroups.prefix(3).map(\.id))
        }
    }

    var isSnapshot: Bool {
        session.tree.isSnapshot
    }

    // MARK: - Filtered Views (Context Folder)

    var visibleFileGroups: [DuplicateGroup] {
        guard let result else { return [] }
        guard let ctx = contextFolderPath else { return result.fileGroups }
        let prefix = ctx == "/" ? "/" : ctx + "/"
        return result.fileGroups.filter { group in
            group.items.contains { $0.path == ctx || $0.path.hasPrefix(prefix) }
        }
    }

    var visibleFolderGroups: [DuplicateFolderGroup] {
        guard let result else { return [] }
        guard let ctx = contextFolderPath else { return result.folderGroups }
        let prefix = ctx == "/" ? "/" : ctx + "/"
        return result.folderGroups.filter { group in
            group.items.contains { $0.path == ctx || $0.path.hasPrefix(prefix) }
        }
    }

    var selectedFileCount: Int { selectedFilePaths.count }
    var selectedFolderCount: Int { selectedFolderPaths.count }

    var selectedFileBytes: UInt64 {
        guard let result else { return 0 }
        var total: UInt64 = 0
        for g in result.fileGroups {
            for item in g.items where selectedFilePaths.contains(item.path) {
                total &+= item.diskSize > 0 ? item.diskSize : item.logicalSize
            }
        }
        return total
    }

    var selectedFolderBytes: UInt64 {
        guard let result else { return 0 }
        var total: UInt64 = 0
        for g in result.folderGroups {
            for item in g.items where selectedFolderPaths.contains(item.path) {
                total &+= item.totalSize
            }
        }
        return total
    }

    // MARK: - Scan Lifecycle

    func startScan() {
        guard !isSnapshot else { return }
        cancelScan()

        let ctx = currentScanContext?() ?? (DiskTree.rootId, .unfiltered)
        let opts = DuplicateScanOptions(
            minFileSizeBytes: minSizePreset.rawValue,
            skipCloudOffline: skipCloud,
            skipHardlinks: true,
            skipAPFSClones: skipAPFSClones,
            detectDuplicateFolders: true,
            respectActiveFilter: respectActiveFilter
        )

        let finder = DuplicateFinder()
        activeFinder = finder
        isScanning = true
        progress = nil
        result = nil
        pendingResult = nil
        hasUserInteractedDuringScan = false
        didInitialAutoStretch = false
        statusMessage = nil
        statusIsError = false
        selectedFilePaths.removeAll()
        selectedFolderPaths.removeAll()
        expandedGroupIds.removeAll()
        activeGroupId = nil
        onHighlightNodes?([], [])

        let tree = session.tree
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scanResult = finder.scan(
                tree: tree,
                focusNodeId: ctx.focusNodeId,
                evaluation: ctx.evaluation,
                options: opts,
                onProgress: { prog in
                    DispatchQueue.main.async {
                        guard let self, self.activeFinder === finder else { return }
                        self.progress = prog
                    }
                },
                onPartialResult: { partial in
                    DispatchQueue.main.async {
                        guard let self, self.activeFinder === finder, !finder.isCancelled else { return }
                        self.handlePartialResult(partial)
                    }
                }
            )

            DispatchQueue.main.async {
                guard let self, self.activeFinder === finder else { return }
                self.isScanning = false
                self.activeFinder = nil
                if finder.isCancelled { return }
                self.handleFinalResult(scanResult)
            }
        }
    }

    /// Stops Phase 4 (folder detection) early while keeping all already-verified file duplicates.
    func skipFolders() {
        activeFinder?.skipFolders()
    }

    func setPointerOverList(_ hovering: Bool) {
        isPointerOverList = hovering
        // If scan already finished and user hasn't interacted/selected anything, apply smoothly once cursor leaves
        if !hovering && !isScanning && !hasUserInteractedDuringScan && selectedFilePaths.isEmpty && selectedFolderPaths.isEmpty,
           pendingResult != nil {
            applyPendingUpdate()
        }
    }

    /// Merges a buffered `pendingResult` into the displayed `result` when the user clicks Refresh.
    func applyPendingUpdate() {
        guard let pending = pendingResult else { return }
        self.result = pending
        self.pendingResult = nil
        self.hasUserInteractedDuringScan = false
        self.session.setDuplicateResult(pending)
        self.syncMapHighlightForActiveGroup()
    }

    private func handlePartialResult(_ partial: DuplicateScanResult) {
        // Keep treemap `:dup` overlay up to date in the background without shifting sidebar rows
        self.session.setDuplicateResult(partial)

        guard let existing = self.result else {
            // First batch of verified groups: display immediately!
            self.result = partial
            self.pendingResult = nil
            self.expandedGroupIds = Set(partial.fileGroups.prefix(2).map(\.id))
            if !partial.fileGroups.isEmpty {
                self.highlightOnMap = true
                self.onToggleMapHighlight?(true)
                if !self.didInitialAutoStretch {
                    self.didInitialAutoStretch = true
                    self.requestAutoStretch(allowToggleBack: false)
                }
            }
            return
        }

        if isListFrozen {
            // Never mutate/reorder rows under the user's cursor; buffer for the floating pill banner!
            self.pendingResult = partial
        } else {
            // Append-only merge while scanning so existing visible rows above NEVER shift position!
            let merged = Self.appendOnlyMerge(existing: existing, incoming: partial)
            self.result = merged
            // If final sorted order differs from append-only order, keep `partial` as pending for end-of-scan polish
            self.pendingResult = (merged.fileGroups.map(\.id) == partial.fileGroups.map(\.id)) ? nil : partial
        }
    }

    private func handleFinalResult(_ finalResult: DuplicateScanResult) {
        self.session.setDuplicateResult(finalResult)

        if !finalResult.fileGroups.isEmpty && !self.highlightOnMap {
            self.highlightOnMap = true
            self.onToggleMapHighlight?(true)
        }

        guard let existing = self.result else {
            self.result = finalResult
            self.pendingResult = nil
            self.expandedGroupIds = Set(finalResult.fileGroups.prefix(3).map(\.id))
            if !finalResult.fileGroups.isEmpty && !self.didInitialAutoStretch {
                self.didInitialAutoStretch = true
                self.requestAutoStretch(allowToggleBack: false)
            }
            return
        }

        if !isListFrozen {
            // Safe to present the final globally sorted list right away
            self.result = finalResult
            self.pendingResult = nil
            if self.expandedGroupIds.isEmpty {
                self.expandedGroupIds = Set(finalResult.fileGroups.prefix(3).map(\.id))
            }
            if !finalResult.fileGroups.isEmpty && !self.didInitialAutoStretch {
                self.didInitialAutoStretch = true
                self.requestAutoStretch(allowToggleBack: false)
            }
            return
        }

        // User is currently hovering/interacting with the list!
        // If File groups are already identical (only Phase 4 folders finished) and user is on the Files tab,
        // attach the finished folders silently without disturbing a single pixel of the Files list!
        if activeTab == .files && existing.fileGroups.map(\.id) == finalResult.fileGroups.map(\.id) {
            self.result = DuplicateScanResult(
                rootPath: finalResult.rootPath,
                focusNodeId: finalResult.focusNodeId,
                fileGroups: existing.fileGroups,
                folderGroups: finalResult.folderGroups,
                duplicateNodeIds: finalResult.duplicateNodeIds,
                skippedCloudCount: finalResult.skippedCloudCount,
                skippedHardlinkCount: finalResult.skippedHardlinkCount,
                skippedAPFSCloneCount: finalResult.skippedAPFSCloneCount,
                skippedSmallCount: finalResult.skippedSmallCount,
                elapsedSeconds: finalResult.elapsedSeconds
            )
            self.pendingResult = nil
        } else {
            self.pendingResult = finalResult
        }
    }

    /// Preserves the exact order of already-shown groups and appends newly discovered groups at the bottom
    /// so top rows never jump while a scan streams in.
    private static func appendOnlyMerge(existing: DuplicateScanResult, incoming: DuplicateScanResult) -> DuplicateScanResult {
        let incomingById = Dictionary(uniqueKeysWithValues: incoming.fileGroups.map { ($0.id, $0) })
        var ordered: [DuplicateGroup] = []
        ordered.reserveCapacity(incoming.fileGroups.count)
        var seen: Set<String> = []

        for g in existing.fileGroups {
            if let updated = incomingById[g.id] {
                ordered.append(updated)
                seen.insert(g.id)
            }
        }
        for g in incoming.fileGroups where !seen.contains(g.id) {
            ordered.append(g)
        }

        return DuplicateScanResult(
            rootPath: incoming.rootPath,
            focusNodeId: incoming.focusNodeId,
            fileGroups: ordered,
            folderGroups: incoming.folderGroups.isEmpty ? existing.folderGroups : incoming.folderGroups,
            duplicateNodeIds: incoming.duplicateNodeIds,
            skippedCloudCount: incoming.skippedCloudCount,
            skippedHardlinkCount: incoming.skippedHardlinkCount,
            skippedAPFSCloneCount: incoming.skippedAPFSCloneCount,
            skippedSmallCount: incoming.skippedSmallCount,
            elapsedSeconds: incoming.elapsedSeconds
        )
    }

    /// Computes an ideal sidebar width to show full filenames & paths cleanly, then asks the split view to resize.
    func requestAutoStretch(allowToggleBack: Bool = true) {
        let ideal = computeIdealSidebarWidth()
        onAutoStretchSidebar?(ideal, allowToggleBack)
    }

    func computeIdealSidebarWidth() -> CGFloat {
        let nameFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let pathFont = NSFont.systemFont(ofSize: 11, weight: .regular)
        var maxWidth: CGFloat = 380

        if activeTab == .files {
            for g in visibleFileGroups.prefix(40) {
                if let first = g.items.first {
                    let nameW = (first.name as NSString).size(withAttributes: [.font: nameFont]).width + 165
                    maxWidth = max(maxWidth, nameW)
                }
                for item in g.items.prefix(4) {
                    let short = Self.shortenedPath(item.parentPath)
                    let pathW = (short as NSString).size(withAttributes: [.font: pathFont]).width + 150
                    maxWidth = max(maxWidth, pathW)
                }
            }
        } else {
            for g in visibleFolderGroups.prefix(40) {
                if let first = g.items.first {
                    let nameW = (first.name as NSString).size(withAttributes: [.font: nameFont]).width + 165
                    maxWidth = max(maxWidth, nameW)
                }
                for item in g.items.prefix(4) {
                    let short = Self.shortenedPath(item.path)
                    let pathW = (short as NSString).size(withAttributes: [.font: pathFont]).width + 135
                    maxWidth = max(maxWidth, pathW)
                }
            }
        }
        return ceil(min(760, max(380, maxWidth)))
    }

    static func shortenedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    func searchGoogle(forPath path: String, name: String) {
        if let url = KnownPathAdvisor.googleSearchURL(forPath: path, name: name) {
            NSWorkspace.shared.open(url)
        }
    }

    func cancelScan() {
        activeFinder?.cancel()
        activeFinder = nil
        isScanning = false
    }

    // MARK: - Context Folder Filtering (Driven by Clicking Folders on the Treemap)

    func setContextFolder(path: String?, name: String?) {
        contextFolderPath = path
        contextFolderName = name
        if let path {
            let firstMatching = visibleFileGroups.first
            if let firstMatching {
                expandedGroupIds.insert(firstMatching.id)
                focusGroup(firstMatching.id)
            }
            _ = path
        }
    }

    func hasDuplicates(underFolderPath folderPath: String) -> Bool {
        guard let result else { return false }
        let prefix = folderPath == "/" ? "/" : folderPath + "/"
        if result.fileGroups.contains(where: { g in g.items.contains { $0.path.hasPrefix(prefix) } }) {
            return true
        }
        return result.folderGroups.contains(where: { g in g.items.contains { $0.path == folderPath || $0.path.hasPrefix(prefix) } })
    }

    // MARK: - Group Focus & Selection

    func toggleExpanded(_ groupId: String) {
        if isScanning { hasUserInteractedDuringScan = true }
        if expandedGroupIds.contains(groupId) {
            expandedGroupIds.remove(groupId)
        } else {
            expandedGroupIds.insert(groupId)
        }
        focusGroup(groupId)
    }

    func expandAll() {
        if isScanning { hasUserInteractedDuringScan = true }
        switch activeTab {
        case .files:
            expandedGroupIds.formUnion(visibleFileGroups.map(\.id))
        case .folders:
            expandedGroupIds.formUnion(visibleFolderGroups.map(\.id))
        }
    }

    func collapseAll() {
        if isScanning { hasUserInteractedDuringScan = true }
        switch activeTab {
        case .files:
            expandedGroupIds.subtract(visibleFileGroups.map(\.id))
        case .folders:
            expandedGroupIds.subtract(visibleFolderGroups.map(\.id))
        }
    }

    func focusGroup(_ groupId: String) {
        if isScanning { hasUserInteractedDuringScan = true }
        activeGroupId = groupId
        syncMapHighlightForActiveGroup()
    }

    func toggleFileSelection(_ path: String, in group: DuplicateGroup) {
        if isScanning { hasUserInteractedDuringScan = true }
        if selectedFilePaths.contains(path) {
            selectedFilePaths.remove(path)
        } else if DuplicateSmartSelector.canSelect(path: path, in: group, currentSelection: selectedFilePaths) {
            selectedFilePaths.insert(path)
        }
        activeGroupId = group.id
        syncMapHighlightForActiveGroup()
    }

    func toggleFolderSelection(_ path: String, in group: DuplicateFolderGroup) {
        if isScanning { hasUserInteractedDuringScan = true }
        if selectedFolderPaths.contains(path) {
            selectedFolderPaths.remove(path)
        } else if DuplicateSmartSelector.canSelectFolder(path: path, in: group, currentSelection: selectedFolderPaths) {
            selectedFolderPaths.insert(path)
        }
        activeGroupId = group.id
        syncMapHighlightForActiveGroup()
    }

    func applySmartSelect(_ rule: SmartSelectRule) {
        if isScanning { hasUserInteractedDuringScan = true }
        switch activeTab {
        case .files:
            selectedFilePaths = DuplicateSmartSelector.selectFiles(in: visibleFileGroups, rule: rule)
        case .folders:
            selectedFolderPaths = DuplicateSmartSelector.selectFolders(in: visibleFolderGroups, rule: rule)
        }
        syncMapHighlightForActiveGroup()
    }

    func clearSelection() {
        switch activeTab {
        case .files: selectedFilePaths.removeAll()
        case .folders: selectedFolderPaths.removeAll()
        }
        syncMapHighlightForActiveGroup()
    }

    func setMapHighlight(_ enabled: Bool) {
        highlightOnMap = enabled
        onToggleMapHighlight?(enabled)
    }

    func syncMapHighlightForActiveGroup() {
        guard let result, let activeId = activeGroupId else {
            onHighlightNodes?([], [])
            return
        }
        if activeTab == .files, let g = result.fileGroups.first(where: { $0.id == activeId }) {
            var keep: Set<NodeID> = []
            var remove: Set<NodeID> = []
            for item in g.items {
                if selectedFilePaths.contains(item.path) {
                    remove.insert(item.nodeId)
                } else {
                    keep.insert(item.nodeId)
                }
            }
            onHighlightNodes?(keep, remove)
        } else if activeTab == .folders, let g = result.folderGroups.first(where: { $0.id == activeId }) {
            var keep: Set<NodeID> = []
            var remove: Set<NodeID> = []
            for item in g.items {
                if selectedFolderPaths.contains(item.path) {
                    remove.insert(item.nodeId)
                } else {
                    keep.insert(item.nodeId)
                }
            }
            onHighlightNodes?(keep, remove)
        } else {
            onHighlightNodes?([], [])
        }
    }

    // MARK: - Safe Actions (Trash, APFS Clone, Tag Red)

    func performMoveToTrash() {
        guard let currentResult = result, !isExecutingAction else { return }

        let count = activeTab == .files ? selectedFileCount : selectedFolderCount
        let bytes = activeTab == .files ? selectedFileBytes : selectedFolderBytes
        guard count > 0 else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("dup.confirm.trash_title")
        alert.informativeText = L10n.tr("dup.confirm.trash_message", count, L10n.formatBytes(bytes))
        alert.addButton(withTitle: L10n.tr("dup.action.trash"))
        alert.addButton(withTitle: L10n.tr("start.cancel_button"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isExecutingAction = true
        let tree = session.tree
        let tab = activeTab
        let selFiles = selectedFilePaths
        let selFolders = selectedFolderPaths

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let actionRes: DuplicateActionResult
            if tab == .files {
                actionRes = DuplicateActions.moveSelectedFilesToTrash(
                    groups: currentResult.fileGroups,
                    selectedPaths: selFiles,
                    tree: tree
                )
            } else {
                actionRes = DuplicateActions.moveSelectedFoldersToTrash(
                    groups: currentResult.folderGroups,
                    selectedPaths: selFolders,
                    tree: tree
                )
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isExecutingAction = false
                self.applyProcessedResult(
                    actionRes,
                    removedPaths: Set(actionRes.succeededPaths),
                    clonedPaths: [],
                    successFormatKey: "dup.result.trashed"
                )
            }
        }
    }

    func performAPFSCloneDeduplication() {
        guard activeTab == .files, let currentResult = result, !isExecutingAction else { return }
        let count = selectedFileCount
        let bytes = selectedFileBytes
        guard count > 0 else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.tr("dup.confirm.clone_title")
        alert.informativeText = L10n.tr("dup.confirm.clone_message", count, L10n.formatBytes(bytes))
        alert.addButton(withTitle: L10n.tr("dup.confirm.proceed"))
        alert.addButton(withTitle: L10n.tr("start.cancel_button"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isExecutingAction = true
        let tree = session.tree
        let selFiles = selectedFilePaths

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let actionRes = DuplicateActions.deduplicateWithAPFSClones(
                groups: currentResult.fileGroups,
                selectedPaths: selFiles,
                tree: tree
            )

            DispatchQueue.main.async {
                guard let self else { return }
                self.isExecutingAction = false
                self.applyProcessedResult(
                    actionRes,
                    removedPaths: [],
                    clonedPaths: Set(actionRes.succeededPaths),
                    successFormatKey: "dup.result.cloned"
                )
            }
        }
    }

    func performTagRed() {
        guard let currentResult = result else { return }
        var map: [String: NodeID] = [:]
        let paths: Set<String>
        if activeTab == .files {
            paths = selectedFilePaths
            for g in currentResult.fileGroups {
                for item in g.items where paths.contains(item.path) {
                    map[item.path] = item.nodeId
                }
            }
        } else {
            paths = selectedFolderPaths
            for g in currentResult.folderGroups {
                for item in g.items where paths.contains(item.path) {
                    map[item.path] = item.nodeId
                }
            }
        }
        guard !paths.isEmpty else { return }

        DuplicateActions.tagSelected(paths: paths, nodeIdsByPath: map, color: .red, tree: session.tree)
        statusIsError = false
        statusMessage = L10n.tr("dup.result.tagged", paths.count)
        onFilesystemModified?()
    }

    private func applyProcessedResult(
        _ actionRes: DuplicateActionResult,
        removedPaths: Set<String>,
        clonedPaths: Set<String>,
        successFormatKey: String
    ) {
        if let cur = result {
            let updatedFileGroups: [DuplicateGroup] = cur.fileGroups.compactMap { g in
                let remaining: [DuplicateFileItem] = g.items.compactMap { item in
                    if removedPaths.contains(item.path) { return nil }
                    // Also remove files whose parent folder was trashed
                    if removedPaths.contains(where: { item.path.hasPrefix($0 + "/") }) { return nil }
                    if clonedPaths.contains(item.path) {
                        if skipAPFSClones { return nil }
                        return DuplicateFileItem(
                            nodeId: item.nodeId,
                            path: item.path,
                            name: item.name,
                            parentPath: item.parentPath,
                            logicalSize: item.logicalSize,
                            diskSize: 0,
                            modifiedAt: item.modifiedAt,
                            inode: item.inode,
                            deviceId: item.deviceId,
                            isAPFSClone: true,
                            isProtectedPath: item.isProtectedPath
                        )
                    }
                    return item
                }
                guard remaining.count >= 2 else { return nil }
                return DuplicateGroup(sha256: g.sha256, fileSize: g.fileSize, items: remaining)
            }

            let updatedFolderGroups: [DuplicateFolderGroup] = cur.folderGroups.compactMap { g in
                let remaining = g.items.filter { !removedPaths.contains($0.path) }
                guard remaining.count >= 2 else { return nil }
                return DuplicateFolderGroup(
                    signature: g.signature,
                    totalSize: g.totalSize,
                    fileCount: g.fileCount,
                    items: remaining
                )
            }

            var updatedIds: Set<NodeID> = []
            for g in updatedFileGroups {
                for item in g.items { updatedIds.insert(item.nodeId) }
            }

            let refreshed = DuplicateScanResult(
                rootPath: cur.rootPath,
                focusNodeId: cur.focusNodeId,
                fileGroups: updatedFileGroups,
                folderGroups: updatedFolderGroups,
                duplicateNodeIds: updatedIds,
                skippedCloudCount: cur.skippedCloudCount,
                skippedHardlinkCount: cur.skippedHardlinkCount,
                skippedAPFSCloneCount: cur.skippedAPFSCloneCount + clonedPaths.count,
                skippedSmallCount: cur.skippedSmallCount,
                elapsedSeconds: cur.elapsedSeconds
            )
            self.result = refreshed
            self.session.setDuplicateResult(refreshed)
        }

        selectedFilePaths.subtract(removedPaths)
        selectedFilePaths.subtract(clonedPaths)
        selectedFolderPaths.subtract(removedPaths)

        if !actionRes.succeededPaths.isEmpty {
            statusIsError = false
            var msg = L10n.tr(successFormatKey, actionRes.succeededPaths.count, L10n.formatBytes(actionRes.reclaimedBytes))
            if let firstFail = actionRes.failures.first {
                msg += " " + L10n.tr("dup.result.errors", actionRes.failures.count, firstFail.reason)
            }
            statusMessage = msg
        } else if let firstFail = actionRes.failures.first {
            statusIsError = true
            statusMessage = L10n.tr("dup.result.errors", actionRes.failures.count, firstFail.reason)
        }

        syncMapHighlightForActiveGroup()
        onFilesystemModified?()
    }
}

// MARK: - SwiftUI Sidebar View (macOS 12+ compatible)

struct DuplicatesSidebarView: View {
    @ObservedObject var vm: DuplicatesViewModel

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if vm.showOptions {
                optionsPanel
                Divider()
            }

            if vm.isSnapshot {
                emptyState(text: L10n.tr("dup.empty.snapshot"), icon: "archivebox")
            } else if let res = vm.result {
                summaryHeader(res)
                Divider()

                if vm.isScanning {
                    liveProgressStrip
                    Divider()
                }

                if let ctxName = vm.contextFolderName {
                    contextFolderChip(name: ctxName)
                    Divider()
                }

                tabsAndSmartSelectBar(res)
                Divider()

                if let msg = vm.statusMessage {
                    statusBanner(msg, isError: vm.statusIsError)
                    Divider()
                }

                ZStack(alignment: .top) {
                    resultsList
                        .onHover { hovering in
                            vm.setPointerOverList(hovering)
                        }
                        .contextMenu {
                            panelContextMenuItems
                        }

                    if vm.hasPendingListUpdate {
                        pendingUpdatePill
                            .padding(.top, 8)
                            .padding(.horizontal, 12)
                            .transition(.opacity)
                    }
                }

                if (vm.activeTab == .files && vm.selectedFileCount > 0)
                    || (vm.activeTab == .folders && vm.selectedFolderCount > 0) {
                    Divider()
                    actionFooter
                }
            } else if vm.isScanning {
                scanningView
            } else {
                emptyState(text: L10n.tr("dup.empty.initial"), icon: "doc.on.doc")
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .contextMenu {
            panelContextMenuItems
        }
    }

    // MARK: - Header & Options

    private var headerBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.on.doc.fill")
                .foregroundColor(.accentColor)
            Text(L10n.tr("dup.title"))
                .font(.headline)

            Spacer()

            Button {
                vm.requestAutoStretch()
            } label: {
                Image(systemName: "arrow.left.and.right")
            }
            .buttonStyle(.borderless)
            .help(L10n.tr("dup.tooltip.autostretch"))

            Button {
                vm.showOptions.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .help(L10n.tr("dup.min_size"))

            if vm.isScanning {
                Button(L10n.tr("dup.stop_button")) {
                    vm.cancelScan()
                }
                .controlSize(.small)
            } else {
                Button(vm.result == nil ? L10n.tr("dup.scan_button") : L10n.tr("dup.rescan_button")) {
                    vm.startScan()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(vm.isSnapshot)
            }

            Button {
                vm.onClose?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help(L10n.tr("dup.close"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contextMenu {
            panelContextMenuItems
        }
    }

    @ViewBuilder
    private var panelContextMenuItems: some View {
        let hasGroups = vm.activeTab == .files ? !vm.visibleFileGroups.isEmpty : !vm.visibleFolderGroups.isEmpty
        Button(L10n.tr("dup.menu.expand_all")) {
            vm.expandAll()
        }
        .disabled(!hasGroups)

        Button(L10n.tr("dup.menu.collapse_all")) {
            vm.collapseAll()
        }
        .disabled(vm.expandedGroupIds.isEmpty)

        Divider()

        Menu(L10n.tr("dup.smart_select")) {
            Button(L10n.tr("dup.smart.keep_oldest")) { vm.applySmartSelect(.keepOldest) }
            Button(L10n.tr("dup.smart.keep_newest")) { vm.applySmartSelect(.keepNewest) }
            Button(L10n.tr("dup.smart.keep_shortest")) { vm.applySmartSelect(.keepShortestPath) }
            Button(L10n.tr("dup.smart.outside_downloads")) { vm.applySmartSelect(.preferOutsideDownloads) }
            Divider()
            Button(L10n.tr("dup.clear_selection")) { vm.clearSelection() }
        }
        .disabled(!hasGroups)

        Button(L10n.tr("dup.clear_selection")) {
            vm.clearSelection()
        }
        .disabled(vm.activeTab == .files ? vm.selectedFileCount == 0 : vm.selectedFolderCount == 0)

        Divider()

        Button(L10n.tr("dup.menu.autostretch")) {
            vm.requestAutoStretch()
        }
    }

    private var optionsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.tr("dup.min_size"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("", selection: $vm.minSizePreset) {
                    ForEach(DuplicatesViewModel.MinSizePreset.allCases) { p in
                        Text(p.title).tag(p)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 140)
                Spacer()
            }
            Toggle(L10n.tr("dup.skip_cloud"), isOn: $vm.skipCloud)
                .font(.caption)
                .controlSize(.small)
            Toggle(L10n.tr("dup.skip_clones"), isOn: $vm.skipAPFSClones)
                .font(.caption)
                .controlSize(.small)
            Toggle(L10n.tr("dup.respect_filter"), isOn: $vm.respectActiveFilter)
                .font(.caption)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // MARK: - Progress & Empty States

    private var scanningView: some View {
        VStack(spacing: 12) {
            Spacer()
            if let p = vm.progress {
                if p.phase == .collecting || (p.phase == .folders && p.total <= 1) {
                    ProgressView()
                        .controlSize(.regular)
                } else {
                    ProgressView(value: p.fraction)
                        .frame(maxWidth: 220)
                }
                Text(phaseDescription(p))
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                if p.phase == .folders {
                    Button(L10n.tr("dup.skip_folders")) {
                        vm.skipFolders()
                    }
                    .controlSize(.small)
                }
            } else {
                ProgressView()
                Text(L10n.tr("dup.phase.collecting"))
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(20)
    }

    private var liveProgressStrip: some View {
        HStack(spacing: 8) {
            if let p = vm.progress {
                if p.phase == .collecting || (p.phase == .folders && p.total <= 1) {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    ProgressView(value: p.fraction)
                        .frame(width: 68)
                }
                Text(phaseDescription(p))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if p.phase == .folders {
                    Button(L10n.tr("dup.skip_folders")) {
                        vm.skipFolders()
                    }
                    .controlSize(.mini)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.tr("dup.phase.collecting"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08))
    }

    private var pendingUpdatePill: some View {
        let addedCount = vm.pendingNewFileGroupCount
        let addedBytes = vm.pendingAddedBytes
        let labelText: String
        if addedCount > 0 {
            labelText = L10n.tr("dup.pending.new_groups", addedCount, L10n.formatBytes(addedBytes))
        } else {
            labelText = L10n.tr("dup.pending.updated_order")
        }

        return HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundColor(.accentColor)
                .font(.caption)
            Text(labelText)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Button(L10n.tr("dup.pending.refresh")) {
                vm.applyPendingUpdate()
            }
            .controlSize(.mini)
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.accentColor.opacity(0.6), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 6, x: 0, y: 2)
    }

    private func phaseDescription(_ p: DuplicateScanProgress) -> String {
        switch p.phase {
        case .collecting: return L10n.tr("dup.phase.collecting")
        case .partialHash: return L10n.tr("dup.phase.partialHash", p.completed, p.total)
        case .fullHash: return L10n.tr("dup.phase.fullHash", p.completed, p.total)
        case .folders:
            if p.total > 1 {
                return L10n.tr("dup.phase.folders_progress", p.completed, p.total)
            }
            return L10n.tr("dup.phase.folders")
        case .done: return L10n.tr("status.ready")
        }
    }

    private func emptyState(text: String, icon: String) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text(text)
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer()
        }
    }

    // MARK: - Summary Card & Context Chip

    private func summaryHeader(_ res: DuplicateScanResult) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L10n.tr("dup.summary.savings", L10n.formatBytes(res.totalReclaimableBytes)))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(res.totalReclaimableBytes > 0 ? .orange : .secondary)
                Spacer()
                Toggle(L10n.tr("dup.highlight_map"), isOn: Binding(
                    get: { vm.highlightOnMap },
                    set: { vm.setMapHighlight($0) }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
            }
            Text(L10n.tr("dup.summary.groups", res.fileGroups.count, res.elapsedSeconds))
                .font(.caption)
                .foregroundColor(.secondary)
            if res.skippedCloudCount > 0 || res.skippedHardlinkCount > 0 || res.skippedAPFSCloneCount > 0 {
                Text(L10n.tr("dup.summary.skipped", res.skippedCloudCount, res.skippedHardlinkCount, res.skippedAPFSCloneCount))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func contextFolderChip(name: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .foregroundColor(.accentColor)
                .font(.caption)
            Text(L10n.tr("dup.context_folder", name))
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(L10n.tr("dup.show_all")) {
                vm.setContextFolder(path: nil, name: nil)
            }
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.12))
    }

    private func tabsAndSmartSelectBar(_ res: DuplicateScanResult) -> some View {
        HStack(spacing: 6) {
            Picker("", selection: $vm.activeTab) {
                Text(L10n.tr("dup.tab.files", vm.visibleFileGroups.count)).tag(DuplicatesViewModel.Tab.files)
                Text(vm.isDetectingFolders ? L10n.tr("dup.tab.folders_scanning") : L10n.tr("dup.tab.folders", vm.visibleFolderGroups.count))
                    .tag(DuplicatesViewModel.Tab.folders)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .onChange(of: vm.activeTab) { _ in
                vm.syncMapHighlightForActiveGroup()
            }

            Menu {
                Button(L10n.tr("dup.smart.keep_oldest")) { vm.applySmartSelect(.keepOldest) }
                Button(L10n.tr("dup.smart.keep_newest")) { vm.applySmartSelect(.keepNewest) }
                Button(L10n.tr("dup.smart.keep_shortest")) { vm.applySmartSelect(.keepShortestPath) }
                Button(L10n.tr("dup.smart.outside_downloads")) { vm.applySmartSelect(.preferOutsideDownloads) }
                Divider()
                Button(L10n.tr("dup.clear_selection")) { vm.clearSelection() }
            } label: {
                Label(L10n.tr("dup.smart_select"), systemImage: "wand.and.stars")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func statusBanner(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundColor(isError ? .orange : .green)
                .font(.caption)
            Text(message)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                vm.statusMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background((isError ? Color.orange : Color.green).opacity(0.12))
    }

    // MARK: - Results List

    @ViewBuilder
    private var resultsList: some View {
        if vm.activeTab == .files {
            let groups = vm.visibleFileGroups
            if groups.isEmpty {
                emptyState(text: L10n.tr("dup.empty.none"), icon: "checkmark.seal")
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(groups) { group in
                            fileGroupCard(group)
                        }
                    }
                    .padding(8)
                }
            }
        } else {
            let groups = vm.visibleFolderGroups
            if groups.isEmpty && vm.isScanning {
                scanningView
            } else if groups.isEmpty {
                emptyState(text: L10n.tr("dup.empty.none"), icon: "folder.badge.questionmark")
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(groups) { group in
                            folderGroupCard(group)
                        }
                    }
                    .padding(8)
                }
            }
        }
    }

    private func fileGroupCard(_ group: DuplicateGroup) -> some View {
        let isExpanded = vm.expandedGroupIds.contains(group.id)
        let isActive = vm.activeGroupId == group.id
        let primaryItem = group.items.first
        let groupAdvice = primaryItem.flatMap { KnownPathAdvisor.advice(forPath: $0.path) }

        return VStack(alignment: .leading, spacing: 0) {
            // Group Header:
            // - Single-click chevron (▸/▾) -> expand/collapse immediately
            // - Single-click header body   -> highlight group on treemap (no collapse/expand!)
            // - Double-click header body   -> expand/collapse + highlight on treemap
            HStack(alignment: .top, spacing: 4) {
                Button {
                    vm.toggleExpanded(group.id)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? L10n.tr("dup.menu.collapse_group") : L10n.tr("dup.menu.expand_group"))

                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(primaryItem?.name ?? group.sha256)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(primaryItem?.name ?? "")
                        HStack(spacing: 6) {
                            Text(L10n.tr("dup.copies_count", group.items.count, L10n.formatBytes(group.reclaimableBytes)))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let advice = groupAdvice {
                                safetyBadge(advice.safety, tooltip: advice.summary)
                            }
                        }
                    }
                    Spacer(minLength: 6)
                    Text(L10n.formatBytes(group.fileSize))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.primary)
                        .fixedSize()
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    vm.toggleExpanded(group.id)
                }
                .onTapGesture(count: 1) {
                    vm.focusGroup(group.id)
                }

                if let item = primaryItem {
                    Button {
                        vm.searchGoogle(forPath: item.path, name: item.name)
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.tr("dup.tooltip.google"))
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if isExpanded {
                if let advice = groupAdvice {
                    adviceStrip(advice)
                }
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(group.items) { item in
                        fileItemRow(item, in: group)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isActive ? Color.accentColor : Color.gray.opacity(0.25), lineWidth: isActive ? 1.5 : 0.75)
        )
        .contextMenu {
            Button(isExpanded ? L10n.tr("dup.menu.collapse_group") : L10n.tr("dup.menu.expand_group")) {
                vm.toggleExpanded(group.id)
            }
            Button(L10n.tr("dup.menu.highlight_group")) {
                vm.focusGroup(group.id)
            }
            if let item = primaryItem {
                Button(L10n.tr("dup.menu.copy_name")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.name, forType: .string)
                }
                Button(L10n.tr("dup.tooltip.google")) {
                    vm.searchGoogle(forPath: item.path, name: item.name)
                }
            }
            Divider()
            panelContextMenuItems
        }
    }

    private func safetyTint(_ level: PathSafetyLevel) -> Color {
        switch level {
        case .safeToClean: return .green
        case .reviewFirst: return .orange
        case .systemProtected: return .red
        }
    }

    private func adviceStrip(_ advice: PathAdvice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 5) {
                Text(advice.safety == .safeToClean ? "🟢" : (advice.safety == .reviewFirst ? "🟡" : "🔴"))
                    .font(.caption2)
                Text(advice.summary)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !advice.cleanupCommands.isEmpty || advice.systemSettingsURL != nil {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(advice.cleanupCommands) { cmd in
                        HStack(spacing: 5) {
                            Text(cmd.command)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help("\(cmd.title)\n\(cmd.command)")
                            Spacer(minLength: 4)
                            Button {
                                TerminalLauncher.copyCommand(cmd.command)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.tr("dup.tooltip.copy_cmd"))

                            Button {
                                TerminalLauncher.openInTerminal(cmd)
                            } label: {
                                Image(systemName: "terminal")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.tr("dup.tooltip.run_terminal"))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                        .cornerRadius(4)
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button("\(L10n.tr("dup.tooltip.copy_cmd")): \(cmd.title)") {
                                TerminalLauncher.copyCommand(cmd.command)
                            }
                            Button("\(L10n.tr("dup.tooltip.run_terminal")): \(cmd.title)") {
                                TerminalLauncher.openInTerminal(cmd)
                            }
                        }
                    }

                    if let settingsURL = advice.systemSettingsURL {
                        Button {
                            TerminalLauncher.openSystemSettings(settingsURL)
                        } label: {
                            Label(L10n.tr("dup.open_storage_settings"), systemImage: "gearshape")
                                .font(.caption2)
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(safetyTint(advice.safety).opacity(0.08))
    }

    private func safetyBadge(_ level: PathSafetyLevel, tooltip: String) -> some View {
        let label: String
        switch level {
        case .safeToClean: label = "● \(L10n.tr("dup.safety.safe"))"
        case .reviewFirst: label = "● \(L10n.tr("dup.safety.review"))"
        case .systemProtected: label = "● \(L10n.tr("dup.safety.protected"))"
        }
        let tint = safetyTint(level)
        return Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundColor(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14))
            .cornerRadius(4)
            .fixedSize()
            .help(tooltip)
    }

    private func fileItemRow(_ item: DuplicateFileItem, in group: DuplicateGroup) -> some View {
        let isSelected = vm.selectedFilePaths.contains(item.path)
        let canToggle = isSelected || DuplicateSmartSelector.canSelect(path: item.path, in: group, currentSelection: vm.selectedFilePaths)
        let advice = KnownPathAdvisor.advice(forPath: item.path)

        return HStack(alignment: .top, spacing: 6) {
            Button {
                vm.toggleFileSelection(item.path, in: group)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundColor(isSelected ? .red : (canToggle ? .secondary : .gray.opacity(0.4)))
                    .font(.system(size: 13))
            }
            .buttonStyle(.plain)
            .disabled(!canToggle)
            .help(canToggle ? "" : L10n.tr("dup.tooltip.keep_one"))
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(shortenedParent(item.parentPath))
                    .font(.system(size: 11))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(item.path)

                HStack(spacing: 5) {
                    if item.modifiedAt > 0 {
                        Text(L10n.formatDateOnly(item.modifiedAt))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if let advice {
                        safetyBadge(advice.safety, tooltip: advice.summary)
                    }
                    if item.isAPFSClone {
                        Text(L10n.tr("dup.badge.clone"))
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.18))
                            .cornerRadius(3)
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                Button {
                    vm.onQuickLookPath?(item.path)
                } label: {
                    Image(systemName: "eye")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("dup.tooltip.quick_look"))

                Button {
                    vm.searchGoogle(forPath: item.path, name: item.name)
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("dup.tooltip.google"))

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("dup.tooltip.reveal"))

                Button {
                    vm.focusGroup(group.id)
                    vm.onZoomToFolderPath?(item.parentPath)
                } label: {
                    Image(systemName: "scope")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("dup.tooltip.zoom"))
            }
        }
        .padding(.vertical, 2)
    }

    private func folderGroupCard(_ group: DuplicateFolderGroup) -> some View {
        let isExpanded = vm.expandedGroupIds.contains(group.id)
        let isActive = vm.activeGroupId == group.id
        let primaryItem = group.items.first
        let groupAdvice = primaryItem.flatMap { KnownPathAdvisor.advice(forPath: $0.path) }

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 4) {
                Button {
                    vm.toggleExpanded(group.id)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? L10n.tr("dup.menu.collapse_group") : L10n.tr("dup.menu.expand_group"))

                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "folder.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(primaryItem?.name ?? "Folder")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Text(L10n.tr("dup.folder_meta", group.fileCount, group.items.count, L10n.formatBytes(group.wastedBytes)))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let advice = groupAdvice {
                                safetyBadge(advice.safety, tooltip: advice.summary)
                            }
                        }
                    }
                    Spacer(minLength: 6)
                    Text(L10n.formatBytes(group.totalSize))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .fixedSize()
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    vm.toggleExpanded(group.id)
                }
                .onTapGesture(count: 1) {
                    vm.focusGroup(group.id)
                }

                if let item = primaryItem {
                    Button {
                        vm.searchGoogle(forPath: item.path, name: item.name)
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.tr("dup.tooltip.google"))
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if isExpanded {
                if let advice = groupAdvice {
                    adviceStrip(advice)
                }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(group.items) { item in
                        let isSelected = vm.selectedFolderPaths.contains(item.path)
                        let canToggle = isSelected || DuplicateSmartSelector.canSelectFolder(path: item.path, in: group, currentSelection: vm.selectedFolderPaths)
                        let itemAdvice = KnownPathAdvisor.advice(forPath: item.path)
                        HStack(alignment: .top, spacing: 6) {
                            Button {
                                vm.toggleFolderSelection(item.path, in: group)
                            } label: {
                                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                    .foregroundColor(isSelected ? .red : (canToggle ? .secondary : .gray.opacity(0.4)))
                                    .font(.system(size: 13))
                            }
                            .buttonStyle(.plain)
                            .disabled(!canToggle)
                            .help(canToggle ? "" : L10n.tr("dup.tooltip.keep_one"))
                            .padding(.top, 1)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(shortenedParent(item.path))
                                    .font(.system(size: 11))
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .help(item.path)
                                if let itemAdvice {
                                    safetyBadge(itemAdvice.safety, tooltip: itemAdvice.summary)
                                }
                            }

                            Spacer(minLength: 4)

                            HStack(spacing: 5) {
                                Button {
                                    vm.searchGoogle(forPath: item.path, name: item.name)
                                } label: {
                                    Image(systemName: "magnifyingglass")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help(L10n.tr("dup.tooltip.google"))

                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                                } label: {
                                    Image(systemName: "folder")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help(L10n.tr("dup.tooltip.reveal"))

                                Button {
                                    vm.focusGroup(group.id)
                                    vm.onZoomToFolderPath?(item.path)
                                } label: {
                                    Image(systemName: "scope")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help(L10n.tr("dup.tooltip.zoom"))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isActive ? Color.accentColor : Color.gray.opacity(0.25), lineWidth: isActive ? 1.5 : 0.75)
        )
        .contextMenu {
            Button(isExpanded ? L10n.tr("dup.menu.collapse_group") : L10n.tr("dup.menu.expand_group")) {
                vm.toggleExpanded(group.id)
            }
            Button(L10n.tr("dup.menu.highlight_group")) {
                vm.focusGroup(group.id)
            }
            if let item = primaryItem {
                Button(L10n.tr("dup.menu.copy_name")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.name, forType: .string)
                }
                Button(L10n.tr("dup.tooltip.google")) {
                    vm.searchGoogle(forPath: item.path, name: item.name)
                }
            }
            Divider()
            panelContextMenuItems
        }
    }

    // MARK: - Bottom Action Bar

    private var actionFooter: some View {
        let count = vm.activeTab == .files ? vm.selectedFileCount : vm.selectedFolderCount
        let bytes = vm.activeTab == .files ? vm.selectedFileBytes : vm.selectedFolderBytes

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.tr("dup.selected_summary", count, L10n.formatBytes(bytes)))
                    .font(.caption.weight(.semibold))
                Spacer()
                if vm.isExecutingAction {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            HStack(spacing: 6) {
                Button {
                    vm.performMoveToTrash()
                } label: {
                    Label(L10n.tr("dup.action.trash"), systemImage: "trash")
                        .lineLimit(1)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(vm.isExecutingAction || vm.isScanning)
                .help(vm.isScanning ? L10n.tr("dup.action.wait_scan") : "")

                if vm.activeTab == .files {
                    Button {
                        vm.performAPFSCloneDeduplication()
                    } label: {
                        Label(L10n.tr("dup.action.apfs_clone"), systemImage: "square.on.square.dashed")
                            .lineLimit(1)
                    }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(vm.isScanning ? L10n.tr("dup.action.wait_scan") : L10n.tr("dup.action.apfs_clone_help"))
                    .disabled(vm.isExecutingAction || vm.isScanning)
                }

                Button {
                    vm.performTagRed()
                } label: {
                    Label(L10n.tr("dup.action.tag_red"), systemImage: "tag.fill")
                        .lineLimit(1)
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(vm.isExecutingAction)

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func shortenedParent(_ path: String) -> String {
        DuplicatesViewModel.shortenedPath(path)
    }
}
