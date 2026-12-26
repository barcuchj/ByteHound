import AppKit
import SwiftUI
import ByteHoundCore

/// Drives the right-hand Smart Cleanup Advisor sidebar in `MainWindowController`.
@MainActor
final class CleanupViewModel: ObservableObject {
    enum FilterMode: String, CaseIterable, Identifiable {
        case all
        case safe
        case review
        case aiAgents
        case devTools
        case macos

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return L10n.tr("cleanup.filter.all")
            case .safe: return L10n.tr("cleanup.filter.safe")
            case .review: return L10n.tr("cleanup.filter.review")
            case .aiAgents: return L10n.tr("cleanup.filter.ai")
            case .devTools: return L10n.tr("cleanup.filter.dev")
            case .macos: return L10n.tr("cleanup.filter.macos")
            }
        }
    }

    let session: ScanSession

    @Published var result: CleanupAnalysisResult?
    @Published var isAnalyzing: Bool = false
    @Published var filterMode: FilterMode = .all
    @Published var showInactiveRules: Bool = true
    @Published var showOnlyCallable: Bool = false
    @Published var expandedRuleIds: Set<String> = []
    @Published var activeRuleId: String?
    @Published var secondaryHighlightedRuleIds: Set<String> = []
    @Published var scrollTargetRuleId: String?
    @Published var scrollNonce: Int = 0
    @Published var statusMessage: String?

    var currentFocusNodeId: (() -> NodeID)?
    var onClose: (() -> Void)?
    var onHighlightNodes: ((Set<NodeID>, Set<NodeID>) -> Void)?
    var onZoomToFolderPath: ((String) -> Void)?
    var onAutoStretchSidebar: ((CGFloat, Bool) -> Void)?
    var onFilesystemModified: (() -> Void)?

    private var didInitialAutoStretch = false

    init(session: ScanSession) {
        self.session = session
    }

    var filteredActiveItems: [CleanupRuleReport] {
        guard let result else { return [] }
        return result.actionableItems.filter { matchesFilter($0) }
    }

    var filteredInactiveItems: [CleanupRuleReport] {
        guard let result, showInactiveRules else { return [] }
        return result.inactiveItems.filter { matchesFilter($0) }
    }

    private func matchesFilter(_ item: CleanupRuleReport) -> Bool {
        if showOnlyCallable && item.commands.isEmpty { return false }
        switch filterMode {
        case .all: return true
        case .safe: return item.safety == .safeToClean
        case .review: return item.safety == .reviewFirst
        case .aiAgents: return item.category == .aiAgents
        case .devTools: return item.category == .devTools
        case .macos: return item.category == .macos || item.category == .apps
        }
    }

    func refresh(autoExpandTop: Bool = false, reconcileDisk: Bool = false) {
        guard !isAnalyzing else { return }
        isAnalyzing = true
        let previousSafe = result?.safeReclaimableBytes
        let previousTotal = result?.totalReclaimableBytes
        let focusId = currentFocusNodeId?() ?? DiskTree.rootId
        let useDisk = ConfigStore.shared.config.useDiskSize
        let tree = session.tree
        let scanner = session.scanner
        let matchedNodeIds: [NodeID] = reconcileDisk
            ? (result?.actionableItems.flatMap { $0.matchedPaths.map(\.nodeId) } ?? [])
            : []

        if reconcileDisk {
            statusMessage = L10n.tr("cleanup.refreshing")
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var changed = false
            if reconcileDisk && !tree.isSnapshot {
                if !matchedNodeIds.isEmpty {
                    changed = CleanupAnalyzer.reconcileMatchedSubtrees(matchedNodeIds, in: tree)
                }
                scanner?.refreshVolumeMetrics()
            }
            let analysis = CleanupAnalyzer.analyze(tree: tree, focusNodeId: focusId, useDiskSize: useDisk)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isAnalyzing = false
                self.result = analysis
                if autoExpandTop || self.expandedRuleIds.isEmpty {
                    self.expandedRuleIds = Set(analysis.actionableItems.prefix(3).map(\.id))
                }
                if !self.didInitialAutoStretch && !analysis.actionableItems.isEmpty {
                    self.didInitialAutoStretch = true
                    self.requestAutoStretch(allowToggleBack: false)
                }
                if reconcileDisk {
                    let df = DateFormatter()
                    df.dateFormat = "HH:mm:ss"
                    let nowStr = df.string(from: Date())
                    if let prevSafe = previousSafe, prevSafe > analysis.safeReclaimableBytes {
                        let freed = prevSafe - analysis.safeReclaimableBytes
                        self.statusMessage = L10n.tr("cleanup.refreshed.freed", nowStr, L10n.formatBytes(freed))
                    } else if let prevTot = previousTotal, prevTot > analysis.totalReclaimableBytes {
                        let freed = prevTot - analysis.totalReclaimableBytes
                        self.statusMessage = L10n.tr("cleanup.refreshed.freed", nowStr, L10n.formatBytes(freed))
                    } else if changed {
                        self.statusMessage = L10n.tr("cleanup.refreshed.updated", nowStr, analysis.actionableItems.count)
                    } else {
                        self.statusMessage = L10n.tr("cleanup.refreshed.unchanged", nowStr, analysis.actionableItems.count)
                    }
                    self.onFilesystemModified?()
                }
                self.syncMapHighlight()
            }
        }
    }

    func toggleExpanded(_ ruleId: String) {
        if expandedRuleIds.contains(ruleId) {
            expandedRuleIds.remove(ruleId)
        } else {
            expandedRuleIds.insert(ruleId)
        }
        focusRule(ruleId)
    }

    func focusRule(_ ruleId: String) {
        activeRuleId = ruleId
        secondaryHighlightedRuleIds.removeAll()
        syncMapHighlight()
    }

    /// Highlights the Time Machine Local Snapshots (Unknown Space) rule in blue when the user clicks Unknown Space on the treemap.
    func highlightUnknownSpaceRule() {
        guard let result,
              let rule = result.items.first(where: { $0.isUnknownSpaceRule }) else {
            activeRuleId = nil
            secondaryHighlightedRuleIds.removeAll()
            return
        }
        activeRuleId = rule.id
        secondaryHighlightedRuleIds.removeAll()
        scrollTargetRuleId = rule.id
        scrollNonce &+= 1
    }

    /// Highlights all Cleanup rules affecting a clicked folder on the treemap:
    /// - Largest matching rule -> blue primary highlight (`activeRuleId`) + smooth scroll into view
    /// - Additional matching rules -> yellow secondary highlight (`secondaryHighlightedRuleIds`)
    func highlightRules(forFolderPath folderPath: String?) {
        guard result != nil, let folderPath, !folderPath.isEmpty else {
            activeRuleId = nil
            secondaryHighlightedRuleIds.removeAll()
            return
        }

        let prefix = folderPath == "/" ? "/" : folderPath + "/"
        var matched: [(ruleId: String, bytesInFolder: UInt64)] = []

        for rule in filteredActiveItems {
            var bytesInside: UInt64 = 0
            for m in rule.matchedPaths {
                if m.path == folderPath || m.path.hasPrefix(prefix) || folderPath.hasPrefix(m.path + "/") {
                    bytesInside &+= m.sizeBytes
                }
            }
            if bytesInside > 0 {
                matched.append((rule.id, bytesInside))
            }
        }

        guard !matched.isEmpty else {
            activeRuleId = nil
            secondaryHighlightedRuleIds.removeAll()
            return
        }

        matched.sort { $0.bytesInFolder > $1.bytesInFolder }
        let primary = matched[0].ruleId
        let secondary = Set(matched.dropFirst().map(\.ruleId))

        activeRuleId = primary
        secondaryHighlightedRuleIds = secondary
        scrollTargetRuleId = primary
        scrollNonce &+= 1
    }

    func expandAll() {
        var ids = Set(filteredActiveItems.map(\.id))
        if showInactiveRules {
            ids.formUnion(filteredInactiveItems.map(\.id))
        }
        expandedRuleIds.formUnion(ids)
    }

    func collapseAll() {
        expandedRuleIds.removeAll()
    }

    func syncMapHighlight() {
        guard let result, let activeRuleId,
              let rule = result.items.first(where: { $0.id == activeRuleId }),
              !rule.matchedPaths.isEmpty else {
            onHighlightNodes?([], [])
            return
        }
        let ids = Set(rule.matchedPaths.map(\.nodeId))
        if rule.safety == .safeToClean {
            onHighlightNodes?(ids, [])
        } else {
            onHighlightNodes?([], ids)
        }
    }

    func copyCommand(_ cmd: PathCleanupCommand) {
        TerminalLauncher.copyCommand(cmd.command)
        statusMessage = L10n.tr("cleanup.copied_command", cmd.title)
    }

    func runCommand(_ cmd: PathCleanupCommand) {
        TerminalLauncher.openInTerminal(cmd)
        statusMessage = L10n.tr("cleanup.opened_terminal", cmd.title)
    }

    func requestAutoStretch(allowToggleBack: Bool = true) {
        let cmdFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        var maxWidth: CGFloat = 410

        for item in filteredActiveItems.prefix(20) {
            let tW = (item.title as NSString).size(withAttributes: [.font: titleFont]).width + 165
            maxWidth = max(maxWidth, tW)
            for cmd in item.commands {
                let cW = (cmd.command as NSString).size(withAttributes: [.font: cmdFont]).width + 115
                maxWidth = max(maxWidth, cW)
            }
        }
        onAutoStretchSidebar?(ceil(min(680, max(410, maxWidth))), allowToggleBack)
    }
}

// MARK: - SwiftUI Sidebar View (macOS 12+ compatible)

struct CleanupSidebarView: View {
    @ObservedObject var vm: CleanupViewModel

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let res = vm.result {
                summaryHeader(res)
                Divider()
                filterBar
                Divider()

                if let msg = vm.statusMessage {
                    statusBanner(msg)
                    Divider()
                }

                resultsList
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView()
                    Text(L10n.tr("cleanup.analyzing"))
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(20)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .contextMenu {
            panelContextMenuItems
        }
    }

    // MARK: - Header & Summary

    private var headerBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .foregroundColor(.orange)
            Text(L10n.tr("cleanup.title"))
                .font(.headline)

            Spacer()

            Button {
                vm.requestAutoStretch()
            } label: {
                Image(systemName: "arrow.left.and.right")
            }
            .buttonStyle(.borderless)
            .help(L10n.tr("dup.tooltip.autostretch"))

            if vm.isAnalyzing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 16, height: 16)
                    .help(L10n.tr("cleanup.refreshing"))
            } else {
                Button {
                    vm.refresh(autoExpandTop: false, reconcileDisk: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("cleanup.refresh"))
            }

            Button {
                vm.onClose?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help(L10n.tr("cleanup.close"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func summaryHeader(_ res: CleanupAnalysisResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.tr("cleanup.summary.total", L10n.formatBytes(res.totalReclaimableBytes)))
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(res.totalReclaimableBytes > 0 ? .orange : .secondary)
                Spacer()
                Text(L10n.tr("cleanup.summary.counts", res.actionableItems.count, res.inactiveItems.count))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                    Text(L10n.tr("cleanup.summary.safe", L10n.formatBytes(res.safeReclaimableBytes)))
                        .font(.caption.weight(.medium))
                        .foregroundColor(.green)
                }
                HStack(spacing: 4) {
                    Circle().fill(Color.orange).frame(width: 7, height: 7)
                    Text(L10n.tr("cleanup.summary.review", L10n.formatBytes(res.reviewReclaimableBytes)))
                        .font(.caption.weight(.medium))
                        .foregroundColor(.orange)
                }
                Spacer()
            }

            HStack(spacing: 12) {
                Toggle(L10n.tr("cleanup.toggle.show_zero"), isOn: $vm.showInactiveRules)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption2)

                Toggle(L10n.tr("cleanup.toggle.only_cli"), isOn: $vm.showOnlyCallable)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption2)
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(CleanupViewModel.FilterMode.allCases) { mode in
                    let isSelected = vm.filterMode == mode
                    Button {
                        vm.filterMode = mode
                    } label: {
                        Text(mode.title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(isSelected ? Color.accentColor.opacity(0.22) : Color(nsColor: .controlBackgroundColor))
                            .foregroundColor(isSelected ? .accentColor : .secondary)
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isSelected ? Color.accentColor.opacity(0.7) : Color.gray.opacity(0.25), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    private func statusBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            if vm.isAnalyzing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 12, height: 12)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.caption)
            }
            Text(message)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            if !vm.isAnalyzing {
                Button {
                    vm.statusMessage = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background((vm.isAnalyzing ? Color.accentColor : Color.green).opacity(0.12))
    }

    // MARK: - Results List (Active First, Grayed-Out 0 B Below)

    private var resultsList: some View {
        let active = vm.filteredActiveItems
        let inactive = vm.filteredInactiveItems

        return Group {
            if active.isEmpty && inactive.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 30))
                        .foregroundColor(.green)
                    Text(L10n.tr("cleanup.empty"))
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Spacer()
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(active) { item in
                                ruleCard(item, isInactive: false)
                                    .id(item.id)
                            }

                            if !inactive.isEmpty {
                                HStack(spacing: 6) {
                                    Text(L10n.tr("cleanup.section.nothing_to_clean", inactive.count))
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.secondary)
                                    Rectangle()
                                        .fill(Color.gray.opacity(0.25))
                                        .frame(height: 1)
                                }
                                .padding(.top, active.isEmpty ? 2 : 10)
                                .padding(.bottom, 2)
                                .padding(.horizontal, 2)

                                ForEach(inactive) { item in
                                    ruleCard(item, isInactive: true)
                                        .id(item.id)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: vm.scrollNonce) { _ in
                        if let target = vm.scrollTargetRuleId {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                proxy.scrollTo(target, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private func ruleCard(_ item: CleanupRuleReport, isInactive: Bool) -> some View {
        let isExpanded = vm.expandedRuleIds.contains(item.id)
        let isPrimary = vm.activeRuleId == item.id
        let isSecondary = !isPrimary && vm.secondaryHighlightedRuleIds.contains(item.id)
        let tint: Color = item.safety == .safeToClean ? .green : .orange

        return VStack(alignment: .leading, spacing: 0) {
            // Header: chevron click or double-click toggles expand; single-click highlights on treemap
            HStack(alignment: .top, spacing: 4) {
                Button {
                    vm.toggleExpanded(item.id)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.system(size: 12, weight: isInactive ? .medium : .semibold))
                            .foregroundColor(isInactive ? .secondary : .primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 5) {
                            safetyPill(item.safety, muted: isInactive)
                            if !item.commands.isEmpty {
                                Text(L10n.tr("cleanup.badge.cmd_count", item.commands.count))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.gray.opacity(0.15))
                                    .cornerRadius(4)
                            }
                            if item.matchedPaths.count > 1 {
                                Text(L10n.tr("cleanup.badge.locations", item.matchedPaths.count))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    Text(isInactive ? "0 B" : L10n.formatBytes(item.estimatedBytes))
                        .font(.system(size: 11.5, weight: isInactive ? .regular : .bold, design: .monospaced))
                        .foregroundColor(isInactive ? .secondary : (item.safety == .safeToClean ? .green : .orange))
                        .fixedSize()
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    vm.toggleExpanded(item.id)
                }
                .onTapGesture(count: 1) {
                    vm.focusRule(item.id)
                }

                if let topMatch = item.matchedPaths.first {
                    Button {
                        vm.focusRule(item.id)
                        vm.onZoomToFolderPath?(topMatch.path)
                    } label: {
                        Image(systemName: "scope")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.tr("dup.tooltip.zoom"))
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 5) {
                        Text(item.safety == .safeToClean ? "🟢" : "🟡")
                            .font(.caption2)
                        Text(item.summary)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !item.commands.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(item.commands) { cmd in
                                HStack(spacing: 5) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(cmd.title)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundColor(.secondary)
                                        Text(cmd.command)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundColor(isInactive ? .secondary : .primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help("\(cmd.title)\n\(cmd.command)")
                                    }
                                    Spacer(minLength: 4)
                                    Button {
                                        vm.copyCommand(cmd)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.borderless)
                                    .help(L10n.tr("dup.tooltip.copy_cmd"))

                                    Button {
                                        vm.runCommand(cmd)
                                    } label: {
                                        Image(systemName: "terminal")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.borderless)
                                    .help(L10n.tr("dup.tooltip.run_terminal"))
                                    .disabled(isInactive && !cmd.isReadOnly)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                                .cornerRadius(4)
                                .contentShape(Rectangle())
                                .contextMenu {
                                    Button("\(L10n.tr("dup.tooltip.copy_cmd")): \(cmd.title)") {
                                        vm.copyCommand(cmd)
                                    }
                                    if !isInactive || cmd.isReadOnly {
                                        Button("\(L10n.tr("dup.tooltip.run_terminal")): \(cmd.title)") {
                                            vm.runCommand(cmd)
                                        }
                                    }
                                    Divider()
                                    panelContextMenuItems
                                }
                            }
                        }
                    }

                    if let settingsURL = item.systemSettingsURL {
                        Button {
                            TerminalLauncher.openSystemSettings(settingsURL)
                        } label: {
                            Label(L10n.tr("dup.open_storage_settings"), systemImage: "gearshape")
                                .font(.caption2)
                        }
                        .buttonStyle(.link)
                    }

                    if !item.matchedPaths.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(item.matchedPaths.prefix(6)) { match in
                                HStack(spacing: 6) {
                                    Text(DuplicatesViewModel.shortenedPath(match.path))
                                        .font(.system(size: 10.5))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(match.path)
                                    Spacer(minLength: 4)
                                    Text(L10n.formatBytes(match.sizeBytes))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .fixedSize()
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: match.path)])
                                    } label: {
                                        Image(systemName: "folder")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                    .help(L10n.tr("dup.tooltip.reveal"))

                                    Button {
                                        vm.focusRule(item.id)
                                        vm.onZoomToFolderPath?(match.path)
                                    } label: {
                                        Image(systemName: "scope")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                    .help(L10n.tr("dup.tooltip.zoom"))
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((isInactive ? Color.gray : tint).opacity(0.07))
            }
        }
        .background(
            isPrimary
                ? Color.accentColor.opacity(0.10)
                : (isSecondary ? Color.yellow.opacity(0.09) : Color(nsColor: .controlBackgroundColor))
        )
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(
                    isPrimary
                        ? Color.accentColor
                        : (isSecondary ? Color.yellow.opacity(0.85) : Color.gray.opacity(isInactive ? 0.16 : 0.28)),
                    lineWidth: (isPrimary || isSecondary) ? 1.6 : 0.75
                )
        )
        .opacity(isInactive ? 0.50 : 1.0)
        .contextMenu {
            Button(isExpanded ? L10n.tr("dup.menu.collapse_group") : L10n.tr("dup.menu.expand_group")) {
                vm.toggleExpanded(item.id)
            }
            if item.commands.count == 1, let onlyCmd = item.commands.first {
                Button("\(L10n.tr("dup.tooltip.copy_cmd")): \(onlyCmd.title)") {
                    vm.copyCommand(onlyCmd)
                }
                if !isInactive || onlyCmd.isReadOnly {
                    Button("\(L10n.tr("dup.tooltip.run_terminal")): \(onlyCmd.title)") {
                        vm.runCommand(onlyCmd)
                    }
                }
            } else if item.commands.count > 1 {
                Menu(L10n.tr("dup.tooltip.copy_cmd")) {
                    ForEach(item.commands) { cmd in
                        Button(cmd.title) { vm.copyCommand(cmd) }
                    }
                }
                let runnable = item.commands.filter { !isInactive || $0.isReadOnly }
                if !runnable.isEmpty {
                    Menu(L10n.tr("dup.tooltip.run_terminal")) {
                        ForEach(runnable) { cmd in
                            Button(cmd.title) { vm.runCommand(cmd) }
                        }
                    }
                }
            }
            if let topMatch = item.matchedPaths.first {
                Button(L10n.tr("dup.tooltip.reveal")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: topMatch.path)])
                }
                Button(L10n.tr("dup.tooltip.zoom")) {
                    vm.focusRule(item.id)
                    vm.onZoomToFolderPath?(topMatch.path)
                }
            }
            Divider()
            panelContextMenuItems
        }
    }

    private func safetyPill(_ level: PathSafetyLevel, muted: Bool) -> some View {
        let label = level == .safeToClean ? "● \(L10n.tr("dup.safety.safe"))" : "● \(L10n.tr("dup.safety.review"))"
        let tint: Color = muted ? .secondary : (level == .safeToClean ? .green : .orange)
        return Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundColor(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14))
            .cornerRadius(4)
            .fixedSize()
    }

    @ViewBuilder
    private var panelContextMenuItems: some View {
        Button(L10n.tr("dup.menu.expand_all")) {
            vm.expandAll()
        }
        Button(L10n.tr("dup.menu.collapse_all")) {
            vm.collapseAll()
        }
        .disabled(vm.expandedRuleIds.isEmpty)

        Divider()

        Button(vm.showInactiveRules ? L10n.tr("cleanup.menu.hide_zero") : L10n.tr("cleanup.menu.show_zero")) {
            vm.showInactiveRules.toggle()
        }
        Button(L10n.tr("cleanup.refresh")) {
            vm.refresh(autoExpandTop: false, reconcileDisk: true)
        }
        Button(L10n.tr("dup.menu.autostretch")) {
            vm.requestAutoStretch()
        }
    }
}
