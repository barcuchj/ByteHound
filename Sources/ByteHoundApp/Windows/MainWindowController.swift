import AppKit
import SwiftUI
import ByteHoundCore

/// Main SpaceSniffer-style window displaying a single interactive treemap view
/// backed by a shared `ScanSession`, with browser-like navigation, detail depth,
/// single-line filter, progress bar, status bar, async off-main-thread filtering/layout,
/// DynaSmooth FPS, and zero-CPU pause while occluded, miniaturized, locked, or asleep.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, NSTextFieldDelegate, TreemapViewDelegate {
    let session: ScanSession
    private let viewerId = UUID()

    private var focusNodeId: NodeID
    private var history: [NodeID] = []
    private var historyIndex: Int = 0

    private var detailLevel: Int
    private var useFileClasses: Bool
    private var showFreeSpace: Bool
    private var showUnknownSpace: Bool
    private var filterGrayOut: Bool
    private var selectedNodeId: NodeID?

    private var compiledFilter: CompiledFilter = .empty
    private var currentEvaluation: FilterEvaluation = .unfiltered
    private var lastRenderedRevision: UInt64 = 0
    private var lastLayoutBounds: CGRect = .zero
    private var forceRelayout = true

    // Async filtering & layout pipeline (keeps typing & UI 100% responsive on multi-million-file trees)
    private final class FilterCacheBox: @unchecked Sendable {
        var filter: CompiledFilter = .empty
        var focusNodeId: NodeID = .invalid
        var revision: UInt64 = UInt64.max
        var duplicateRevision: UInt64 = UInt64.max
        var useDiskSize: Bool = true
        var evaluation: FilterEvaluation = .unfiltered
    }
    private let layoutQueue = DispatchQueue(label: "com.bytehound.layout", qos: .userInitiated)
    private let filterCache = FilterCacheBox()
    private var layoutGeneration: UInt64 = 0
    private var layoutInFlight: Bool = false
    private var pendingRelayout: Bool = false

    // UI Elements
    private enum RightSidebarMode {
        case none
        case duplicates
        case cleanup
    }

    private let splitView = NSSplitView()
    private let treemapView = TreemapNSView()
    private let rightSidebarContainer = NSView()
    private let duplicatesViewModel: DuplicatesViewModel
    private let cleanupViewModel: CleanupViewModel
    private var duplicatesHostingView: NSHostingView<DuplicatesSidebarView>!
    private var cleanupHostingView: NSHostingView<CleanupSidebarView>!
    private var rightSidebarMode: RightSidebarMode = .none

    private var isDuplicatesSidebarVisible: Bool { rightSidebarMode == .duplicates }
    private var isAnySidebarVisible: Bool { rightSidebarMode != .none }

    private let filterField = NSTextField()
    private let filterButton = NSButton()
    private let clearFilterButton = NSButton()
    private let progressBar = NSProgressIndicator()
    private let progressLabel = NSTextField(labelWithString: "")
    private let statusLeftLabel = NSTextField(labelWithString: "")
    private let statusRightLabel = NSTextField(labelWithString: "")

    // Toolbar buttons for dynamic enable/toggle states
    private var btnBack: NSButton!
    private var btnForward: NSButton!
    private var btnUp: NSButton!
    private var btnHome: NSButton!
    private var btnScan: NSButton!
    private var btnSubScan: NSButton!
    private var btnClasses: NSButton!
    private var btnFree: NSButton!
    private var btnUnknown: NSButton!
    private var btnGrayOut: NSButton!
    private var btnDuplicates: NSButton!
    private var btnCleanup: NSButton!

    nonisolated(unsafe) private var refreshTimer: Timer?
    private var isWindowOccluded = false
    private var isWindowMiniaturized = false
    private var isSystemPaused = false
    private var pendingCLIAutoJobs: CLIViewJob?
    private var onCLIAutoJobsFinished: (() -> Void)?

    private var isEffectivelyPaused: Bool {
        isWindowOccluded || isWindowMiniaturized || isSystemPaused
    }

    init(
        session: ScanSession,
        initialFocusPath: String? = nil,
        initialFilter: String? = nil,
        cliJob: CLIViewJob? = nil,
        onCLIAutoJobsFinished: (() -> Void)? = nil
    ) {
        self.session = session
        self.duplicatesViewModel = DuplicatesViewModel(session: session)
        self.cleanupViewModel = CleanupViewModel(session: session)
        let cfg = ConfigStore.shared.config
        self.detailLevel = cfg.initialDetailLevel
        self.useFileClasses = (cfg.defaultStyle == .fileClasses)
        self.showFreeSpace = cfg.showFreeSpace
        self.showUnknownSpace = cfg.showUnknownSpace
        self.filterGrayOut = cfg.defaultFilterGrayOut
        self.pendingCLIAutoJobs = cliJob
        self.onCLIAutoJobsFinished = onCLIAutoJobsFinished

        if let initialFocusPath, let foundId = session.tree.findNodeId(atPath: initialFocusPath) {
            self.focusNodeId = foundId
        } else {
            self.focusNodeId = DiskTree.rootId
        }
        self.history = [self.focusNodeId]
        self.historyIndex = 0

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1140, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 720, height: 460)
        window.center()

        super.init(window: window)
        window.delegate = self
        wireDuplicatesCallbacks()
        wireCleanupCallbacks()
        buildUI()
        subscribeNotifications()

        if let initialFilter, !initialFilter.isEmpty {
            filterField.stringValue = initialFilter
            applyFilterText(initialFilter)
        }

        session.setViewerVisible(true, viewerId: viewerId)
        scheduleLayout(force: true)
        startRefreshTimer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        refreshTimer?.invalidate()
    }

    // MARK: - Pause / Resume (Zero CPU while locked, asleep, minimized, or hidden)

    func setSystemPaused(_ paused: Bool) {
        guard isSystemPaused != paused else { return }
        isSystemPaused = paused
        updatePauseState()
    }

    private func updatePauseState() {
        let paused = isEffectivelyPaused
        treemapView.isPaused = paused
        session.setViewerVisible(!paused, viewerId: viewerId)

        if paused {
            refreshTimer?.invalidate()
            refreshTimer = nil
        } else {
            if refreshTimer == nil {
                startRefreshTimer()
            }
            forceRelayout = true
            scheduleLayout(force: true)
        }
    }

    // MARK: - UI Construction

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.wantsLayer = true
        topBar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        let buttonStack = NSStackView()
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 4
        buttonStack.alignment = .centerY
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        let btnNew = makeToolButton(symbol: "plus.square", tooltip: L10n.tr("toolbar.new"), action: #selector(actionNewView))
        btnBack = makeToolButton(symbol: "arrow.left", tooltip: L10n.tr("toolbar.back"), action: #selector(actionBack))
        btnForward = makeToolButton(symbol: "arrow.right", tooltip: L10n.tr("toolbar.forward"), action: #selector(actionForward))
        btnUp = makeToolButton(symbol: "arrow.up", tooltip: L10n.tr("toolbar.up"), action: #selector(actionUp))
        btnHome = makeToolButton(symbol: "house", tooltip: L10n.tr("toolbar.home"), action: #selector(actionHome))

        btnScan = makeToolButton(symbol: "play.fill", tooltip: L10n.tr("toolbar.scan"), action: #selector(actionToggleMasterScan))
        btnSubScan = makeToolButton(symbol: "scope", tooltip: L10n.tr("toolbar.subscan"), action: #selector(actionToggleSubScan))

        let btnLess = makeToolButton(symbol: "minus.magnifyingglass", tooltip: L10n.tr("toolbar.less_detail"), action: #selector(actionLessDetail))
        let btnMore = makeToolButton(symbol: "plus.magnifyingglass", tooltip: L10n.tr("toolbar.more_detail"), action: #selector(actionMoreDetail))

        btnClasses = makeToggleButton(symbol: "paintpalette", tooltip: L10n.tr("toolbar.file_classes"), state: useFileClasses, action: #selector(actionToggleFileClasses))
        btnFree = makeToggleButton(symbol: "internaldrive", tooltip: L10n.tr("toolbar.free_space"), state: showFreeSpace, action: #selector(actionToggleFreeSpace))
        btnUnknown = makeToggleButton(symbol: "questionmark.square.dashed", tooltip: L10n.tr("toolbar.unknown_space"), state: showUnknownSpace, action: #selector(actionToggleUnknownSpace))
        btnGrayOut = makeToggleButton(symbol: "circle.lefthalf.filled", tooltip: L10n.tr("toolbar.grayout"), state: filterGrayOut, action: #selector(actionToggleGrayOut))
        btnDuplicates = makeToggleButton(symbol: "doc.on.doc", tooltip: L10n.tr("toolbar.duplicates"), state: false, action: #selector(actionToggleDuplicates))
        btnCleanup = makeToggleButton(symbol: "sparkles", tooltip: L10n.tr("toolbar.cleanup"), state: false, action: #selector(actionToggleCleanup))

        for v: NSView in [
            btnNew, makeDivider(),
            btnBack, btnForward, btnUp, btnHome, makeDivider(),
            btnScan, btnSubScan, makeDivider(),
            btnLess, btnMore, makeDivider(),
            btnClasses, btnFree, btnUnknown, btnGrayOut, makeDivider(),
            btnDuplicates, btnCleanup
        ] {
            buttonStack.addArrangedSubview(v)
        }

        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.placeholderString = L10n.tr("toolbar.filter.placeholder")
        filterField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        filterField.delegate = self
        filterField.target = self
        filterField.action = #selector(actionApplyFilter)
        filterField.bezelStyle = .roundedBezel

        filterButton.title = L10n.tr("toolbar.filter.button")
        filterButton.bezelStyle = .rounded
        filterButton.target = self
        filterButton.action = #selector(actionApplyFilter)
        filterButton.translatesAutoresizingMaskIntoConstraints = false

        clearFilterButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        clearFilterButton.bezelStyle = .inline
        clearFilterButton.isBordered = false
        clearFilterButton.toolTip = L10n.tr("toolbar.filter.clear")
        clearFilterButton.target = self
        clearFilterButton.action = #selector(actionClearFilter)
        clearFilterButton.translatesAutoresizingMaskIntoConstraints = false
        clearFilterButton.isHidden = true

        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.controlSize = .small
        progressBar.style = .bar
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        progressLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        progressLabel.alignment = .center
        progressLabel.textColor = .secondaryLabelColor
        progressLabel.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(buttonStack)
        topBar.addSubview(filterField)
        topBar.addSubview(clearFilterButton)
        topBar.addSubview(filterButton)
        topBar.addSubview(progressBar)
        topBar.addSubview(progressLabel)

        treemapView.translatesAutoresizingMaskIntoConstraints = false
        treemapView.delegate = self

        duplicatesHostingView = NSHostingView(rootView: DuplicatesSidebarView(vm: duplicatesViewModel))
        duplicatesHostingView.translatesAutoresizingMaskIntoConstraints = false
        duplicatesHostingView.isHidden = true

        cleanupHostingView = NSHostingView(rootView: CleanupSidebarView(vm: cleanupViewModel))
        cleanupHostingView.translatesAutoresizingMaskIntoConstraints = false
        cleanupHostingView.isHidden = true

        rightSidebarContainer.translatesAutoresizingMaskIntoConstraints = false
        rightSidebarContainer.isHidden = true
        rightSidebarContainer.addSubview(duplicatesHostingView)
        rightSidebarContainer.addSubview(cleanupHostingView)
        NSLayoutConstraint.activate([
            duplicatesHostingView.topAnchor.constraint(equalTo: rightSidebarContainer.topAnchor),
            duplicatesHostingView.bottomAnchor.constraint(equalTo: rightSidebarContainer.bottomAnchor),
            duplicatesHostingView.leadingAnchor.constraint(equalTo: rightSidebarContainer.leadingAnchor),
            duplicatesHostingView.trailingAnchor.constraint(equalTo: rightSidebarContainer.trailingAnchor),

            cleanupHostingView.topAnchor.constraint(equalTo: rightSidebarContainer.topAnchor),
            cleanupHostingView.bottomAnchor.constraint(equalTo: rightSidebarContainer.bottomAnchor),
            cleanupHostingView.leadingAnchor.constraint(equalTo: rightSidebarContainer.leadingAnchor),
            cleanupHostingView.trailingAnchor.constraint(equalTo: rightSidebarContainer.trailingAnchor)
        ])

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.addArrangedSubview(treemapView)
        splitView.addArrangedSubview(rightSidebarContainer)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        let statusBar = NSView()
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        statusBar.wantsLayer = true
        statusBar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        statusLeftLabel.font = NSFont.systemFont(ofSize: 11)
        statusLeftLabel.textColor = .secondaryLabelColor
        statusLeftLabel.lineBreakMode = .byTruncatingMiddle
        statusLeftLabel.translatesAutoresizingMaskIntoConstraints = false

        statusRightLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusRightLabel.textColor = .secondaryLabelColor
        statusRightLabel.alignment = .right
        statusRightLabel.translatesAutoresizingMaskIntoConstraints = false

        statusBar.addSubview(statusLeftLabel)
        statusBar.addSubview(statusRightLabel)

        content.addSubview(topBar)
        content.addSubview(splitView)
        content.addSubview(statusBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: content.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 40),

            buttonStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 8),
            buttonStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            filterField.leadingAnchor.constraint(equalTo: buttonStack.trailingAnchor, constant: 10),
            filterField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            filterField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),

            clearFilterButton.trailingAnchor.constraint(equalTo: filterField.trailingAnchor, constant: -4),
            clearFilterButton.centerYAnchor.constraint(equalTo: filterField.centerYAnchor),
            clearFilterButton.widthAnchor.constraint(equalToConstant: 16),

            filterButton.leadingAnchor.constraint(equalTo: filterField.trailingAnchor, constant: 4),
            filterButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            progressBar.leadingAnchor.constraint(equalTo: filterButton.trailingAnchor, constant: 8),
            progressBar.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -10),
            progressBar.topAnchor.constraint(equalTo: topBar.topAnchor, constant: 8),
            progressBar.widthAnchor.constraint(equalToConstant: 110),

            progressLabel.leadingAnchor.constraint(equalTo: progressBar.leadingAnchor),
            progressLabel.trailingAnchor.constraint(equalTo: progressBar.trailingAnchor),
            progressLabel.topAnchor.constraint(equalTo: progressBar.bottomAnchor, constant: 1),

            splitView.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            splitView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),

            statusLeftLabel.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            statusLeftLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLeftLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusRightLabel.leadingAnchor, constant: -12),

            statusRightLabel.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            statusRightLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor)
        ])

        filterField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filterField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func makeToolButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let b = NSButton()
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        b.bezelStyle = .texturedRounded
        b.toolTip = tooltip
        b.target = self
        b.action = action
        b.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            b.widthAnchor.constraint(equalToConstant: 28),
            b.heightAnchor.constraint(equalToConstant: 26)
        ])
        return b
    }

    private func makeToggleButton(symbol: String, tooltip: String, state: Bool, action: Selector) -> NSButton {
        let b = makeToolButton(symbol: symbol, tooltip: tooltip, action: action)
        b.setButtonType(.pushOnPushOff)
        b.state = state ? .on : .off
        return b
    }

    private func makeDivider() -> NSView {
        let v = NSBox()
        v.boxType = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 18)
        ])
        return v
    }

    // MARK: - Notifications & DynaSmooth Refresh Loop

    private func subscribeNotifications() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleSessionUpdate(_:)), name: ScanSession.didUpdateNotification, object: session.id)
        nc.addObserver(self, selector: #selector(handleSessionComplete(_:)), name: ScanSession.didCompleteNotification, object: session.id)
        nc.addObserver(self, selector: #selector(handleDuplicatesUpdated(_:)), name: ScanSession.didUpdateDuplicatesNotification, object: session.id)
        nc.addObserver(self, selector: #selector(handleConfigChange), name: ConfigStore.didChangeNotification, object: nil)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        guard !isEffectivelyPaused else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshTick()
            }
        }
    }

    private var lastRenderTimestamp: CFAbsoluteTime = 0

    private func refreshTick() {
        if isEffectivelyPaused || (window?.isMiniaturized ?? false) {
            return
        }

        let cfg = ConfigStore.shared.config
        let curBounds = treemapView.treemapBounds
        let boundsChanged = curBounds != lastLayoutBounds
        let treeRev = session.tree.revision
        let needsUpdate = forceRelayout || boundsChanged || (treeRev != lastRenderedRevision)
        guard needsUpdate else { return }

        let now = CFAbsoluteTimeGetCurrent()

        // Rate-limit background updates so neither scanning nor FSEvents ever thrash CPU/WindowServer
        if !forceRelayout && !boundsChanged {
            if session.scanner.isScanning {
                let idleSec = now - treemapView.lastMouseActivityTime
                let targetFPS: Double
                if cfg.dynaSmooth && idleSec > 1.5 {
                    targetFPS = max(2.0, min(cfg.animationFPS, 3.0))
                } else {
                    targetFPS = max(1.0, cfg.animationFPS)
                }
                if now - lastRenderTimestamp < (1.0 / targetFPS) {
                    return
                }
            } else {
                // Post-scan FSEvents updates: cap redraws to max 2 FPS
                if now - lastRenderTimestamp < 0.5 {
                    return
                }
            }
        }

        scheduleLayout(force: forceRelayout || boundsChanged)
    }

    @objc private func handleSessionUpdate(_ note: Notification) {
        // Picked up smoothly on the next refreshTick (or skipped completely when paused)
    }

    @objc private func handleSessionComplete(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.forceRelayout = true
            self.scheduleLayout(force: true)

            let completedNormally = (note.userInfo?["completed"] as? Bool) ?? true
            if completedNormally && ConfigStore.shared.config.bounceDockOnComplete && !NSApp.isActive && !self.isSystemPaused {
                NSApp.requestUserAttention(.informationalRequest)
            }
            if completedNormally {
                self.runPendingCLIAutoExportsIfReady()
            }
        }
    }

    @objc private func handleDuplicatesUpdated(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.forceRelayout = true
            self.scheduleLayout(force: true)
        }
    }

    @objc private func handleConfigChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.session.reconcileWatcherState()
            self.forceRelayout = true
            self.scheduleLayout(force: true)
        }
    }

    // MARK: - Async Off-Main-Thread Filtering & Layout

    private struct LayoutResult: Sendable {
        let generation: UInt64
        let resolvedFocusId: NodeID
        let rects: [TreemapRect]
        let evaluation: FilterEvaluation
        let focusPath: String
        let viewablePct: Double
        let state: ScanState
        let totalFiles: Int
        let totalFolders: Int
        let totalSize: UInt64
        let freeBytes: UInt64
        let revision: UInt64
        let bounds: CGRect
        let config: AppConfig
        let useFileClasses: Bool
        let selectedNodeId: NodeID?
    }

    func recomputeAndRender() {
        scheduleLayout(force: true)
    }

    private func scheduleLayout(force: Bool) {
        if isEffectivelyPaused {
            forceRelayout = true
            return
        }

        if layoutInFlight && !force {
            pendingRelayout = true
            return
        }

        let cfg = ConfigStore.shared.config
        let bounds = treemapView.treemapBounds
        lastLayoutBounds = bounds
        lastRenderTimestamp = CFAbsoluteTimeGetCurrent()
        forceRelayout = false
        pendingRelayout = false

        layoutGeneration &+= 1
        let gen = layoutGeneration
        layoutInFlight = true

        let tree = session.tree
        let requestedFocusId = focusNodeId
        let selId = selectedNodeId
        let filter = compiledFilter
        let depth = detailLevel
        let classes = useFileClasses
        let free = showFreeSpace
        let unknown = showUnknownSpace
        let grayOut = filterGrayOut
        let cache = filterCache
        let dupNodeIds = session.duplicateNodeIds
        let dupRev = session.duplicateRevision

        layoutQueue.async { [weak self] in
            let res: LayoutResult = tree.withReadLock {
                let effectiveFocusId = tree.isValidUnlocked(requestedFocusId) ? requestedFocusId : DiskTree.rootId
                let rev = tree.revision

                let eval: FilterEvaluation
                if cache.revision == rev
                    && cache.duplicateRevision == dupRev
                    && cache.focusNodeId == effectiveFocusId
                    && cache.useDiskSize == cfg.useDiskSize
                    && cache.filter == filter {
                    eval = cache.evaluation
                } else {
                    eval = FilterEngine.evaluate(
                        filter: filter,
                        tree: tree,
                        root: effectiveFocusId,
                        useDiskSize: cfg.useDiskSize,
                        duplicateNodeIds: dupNodeIds
                    )
                    cache.filter = filter
                    cache.focusNodeId = effectiveFocusId
                    cache.revision = rev
                    cache.duplicateRevision = dupRev
                    cache.useDiskSize = cfg.useDiskSize
                    cache.evaluation = eval
                }

                var selectedAncestors: Set<NodeID> = []
                if let s = selId, tree.isValidUnlocked(s) {
                    for ancId in tree.pathNodeIdsUnlocked(of: s) {
                        selectedAncestors.insert(ancId)
                    }
                }

                let opts = SquarifiedLayout.Options(
                    maxDetailDepth: depth,
                    minElementSizePx: CGFloat(cfg.minElementSizePx),
                    aspectRatioBias: CGFloat(cfg.elementProportions),
                    sortItemsBySize: cfg.sortItemsBySize,
                    showFreeSpace: free,
                    showUnknownSpace: unknown,
                    filterGrayOut: grayOut,
                    headerHeight: max(15, CGFloat(cfg.fontSize) + 6),
                    padding: 3,
                    selectedAncestorIds: selectedAncestors
                )

                let rects = SquarifiedLayout.compute(
                    tree: tree,
                    focusNodeId: effectiveFocusId,
                    bounds: bounds,
                    evaluation: eval,
                    options: opts
                )

                let rootSize = max(1, tree.sizeUnlocked(of: DiskTree.rootId, useDiskSize: cfg.useDiskSize))
                let focusSz = tree.sizeUnlocked(of: effectiveFocusId, useDiskSize: cfg.useDiskSize)
                let pct = min(1.0, Double(focusSz) / Double(rootSize))

                return LayoutResult(
                    generation: gen,
                    resolvedFocusId: effectiveFocusId,
                    rects: rects,
                    evaluation: eval,
                    focusPath: tree.fullPathUnlocked(of: effectiveFocusId),
                    viewablePct: pct,
                    state: tree.scanState,
                    totalFiles: tree.totalFileCountUnlocked(of: effectiveFocusId),
                    totalFolders: tree.totalFolderCountUnlocked(of: effectiveFocusId),
                    totalSize: focusSz,
                    freeBytes: tree.volumeAvailableBytes,
                    revision: rev,
                    bounds: bounds,
                    config: cfg,
                    useFileClasses: classes,
                    selectedNodeId: selId
                )
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.layoutInFlight = false
                // Discard superseded results if a newer user-initiated layout already ran
                if res.generation == self.layoutGeneration {
                    self.focusNodeId = res.resolvedFocusId
                    self.currentEvaluation = res.evaluation
                    self.lastRenderedRevision = res.revision

                    self.treemapView.update(
                        tree: self.session.tree,
                        rects: res.rects,
                        config: res.config,
                        useFileClasses: res.useFileClasses,
                        viewablePercent: res.viewablePct,
                        selectedNodeId: res.selectedNodeId
                    )

                    self.updateChrome(
                        focusPath: res.focusPath,
                        state: res.state,
                        totalFiles: res.totalFiles,
                        totalFolders: res.totalFolders,
                        totalSize: res.totalSize,
                        freeBytes: res.freeBytes,
                        viewablePct: res.viewablePct,
                        eval: res.evaluation,
                        cfg: res.config
                    )
                }

                if self.pendingRelayout && !self.isEffectivelyPaused {
                    self.pendingRelayout = false
                    self.scheduleLayout(force: false)
                }
            }
        }
    }

    private func updateChrome(
        focusPath: String,
        state: ScanState,
        totalFiles: Int,
        totalFolders: Int,
        totalSize: UInt64,
        freeBytes: UInt64,
        viewablePct: Double,
        eval: FilterEvaluation,
        cfg: AppConfig
    ) {
        var titleParts = [L10n.tr("app.name"), focusPath]
        if session.tree.isVolumeRoot && freeBytes > 0 {
            titleParts.append("\(L10n.formatBytes(freeBytes)) free")
        }
        if state == .scanning, let frac = session.tree.scanProgressFraction {
            titleParts.append(String(format: "%.0f%%", frac * 100))
        }
        window?.title = titleParts.joined(separator: " — ")

        btnBack.isEnabled = historyIndex > 0
        btnForward.isEnabled = historyIndex < history.count - 1
        btnUp.isEnabled = focusNodeId != DiskTree.rootId
        btnHome.isEnabled = focusNodeId != DiskTree.rootId

        let isSnap = session.tree.isSnapshot
        btnScan.isEnabled = !isSnap
        btnScan.image = NSImage(
            systemSymbolName: session.scanner.isScanning ? "stop.fill" : "play.fill",
            accessibilityDescription: nil
        )
        btnSubScan.isEnabled = !isSnap && focusNodeId != DiskTree.rootId
        btnSubScan.image = NSImage(
            systemSymbolName: session.scanner.isSubScanning ? "stop.circle.fill" : "scope",
            accessibilityDescription: nil
        )

        btnClasses.state = useFileClasses ? .on : .off
        btnFree.isEnabled = session.tree.isVolumeRoot && focusNodeId == DiskTree.rootId
        btnFree.state = showFreeSpace ? .on : .off
        btnUnknown.isEnabled = session.tree.isVolumeRoot && focusNodeId == DiskTree.rootId
        btnUnknown.state = showUnknownSpace ? .on : .off
        btnGrayOut.state = filterGrayOut ? .on : .off
        btnDuplicates.state = isDuplicatesSidebarVisible ? .on : .off
        btnDuplicates.isEnabled = !isSnap

        switch state {
        case .scanning:
            if let frac = session.tree.scanProgressFraction {
                progressBar.isIndeterminate = false
                progressBar.doubleValue = frac * 100
                progressLabel.stringValue = String(format: "%.0f%%", frac * 100)
            } else {
                progressBar.isIndeterminate = true
                progressBar.startAnimation(nil)
                progressLabel.stringValue = L10n.formatBytes(totalSize)
            }
        case .completed, .snapshot:
            progressBar.stopAnimation(nil)
            progressBar.isIndeterminate = false
            progressBar.doubleValue = 100
            progressLabel.stringValue = L10n.formatBytes(eval.filter.isEmpty ? totalSize : eval.totalVisibleBytes)
        case .stopped, .idle:
            progressBar.stopAnimation(nil)
            progressBar.isIndeterminate = false
            progressBar.doubleValue = 0
            progressLabel.stringValue = L10n.tr("status.ready")
        }

        if let subPath = session.tree.subScanPath {
            statusLeftLabel.stringValue = L10n.tr("status.subscanning", subPath)
        } else if !eval.filter.isEmpty {
            statusLeftLabel.stringValue = L10n.tr(
                "status.filter_active",
                L10n.formatBytes(eval.totalVisibleBytes),
                L10n.formatBytes(eval.totalUnfilteredBytes)
            )
        } else {
            switch state {
            case .scanning:
                statusLeftLabel.stringValue = L10n.tr("status.scanning", totalFiles + totalFolders, L10n.formatBytes(totalSize))
            case .completed:
                statusLeftLabel.stringValue = L10n.tr("status.scan_complete", totalFiles, totalFolders, L10n.formatBytes(totalSize))
            case .stopped:
                statusLeftLabel.stringValue = L10n.tr("status.scan_stopped", totalFiles, totalFolders, L10n.formatBytes(totalSize))
            case .snapshot:
                statusLeftLabel.stringValue = L10n.tr("status.snapshot_loaded", session.tree.snapshotName ?? "", totalFiles, totalFolders, L10n.formatBytes(totalSize))
            case .idle:
                statusLeftLabel.stringValue = L10n.tr("status.ready")
            }
        }

        var badges: [String] = []
        if focusNodeId != DiskTree.rootId {
            badges.append(L10n.tr("status.viewable_percent", viewablePct * 100))
        }
        if cfg.scanExtendedAttributes {
            badges.append(L10n.tr("status.xattr_active"))
        }
        if !isSnap && cfg.enableFSEvents && (session.watcher?.isRunning ?? false) {
            badges.append("● \(L10n.tr("status.live_watching"))")
        }
        statusRightLabel.stringValue = badges.joined(separator: "  |  ")
    }

    // MARK: - Actions (Toolbar & Menu)

    @objc func actionNewView() {
        (NSApp.delegate as? AppDelegate)?.showStartDialog()
    }

    @objc func actionBack() {
        guard historyIndex > 0 else { return }
        let oldFocus = focusNodeId
        historyIndex -= 1
        focusNodeId = history[historyIndex]
        forceRelayout = true
        scheduleLayout(force: true)
        if let r = treemapView.rectForNode(oldFocus) {
            treemapView.triggerZoomAnimation(fromRect: r, zoomingIn: false, durationMs: ConfigStore.shared.config.zoomAnimationDurationMs)
        }
    }

    @objc func actionForward() {
        guard historyIndex < history.count - 1 else { return }
        historyIndex += 1
        let targetId = history[historyIndex]
        let srcRect = treemapView.rectForNode(targetId)
        focusNodeId = targetId
        forceRelayout = true
        treemapView.triggerZoomAnimation(fromRect: srcRect, zoomingIn: true, durationMs: ConfigStore.shared.config.zoomAnimationDurationMs)
        scheduleLayout(force: true)
    }

    @objc func actionUp() {
        let parentId: NodeID = session.tree.withReadLock {
            guard session.tree.isValidUnlocked(focusNodeId) else { return .invalid }
            return session.tree.parentUnlocked(of: focusNodeId)
        }
        guard parentId != .invalid else { return }
        navigate(to: parentId, zoomingIn: false)
    }

    @objc func actionHome() {
        guard focusNodeId != DiskTree.rootId else { return }
        navigate(to: DiskTree.rootId, zoomingIn: false)
    }

    @objc func actionToggleMasterScan() {
        pendingCLIAutoJobs = nil
        session.restartMasterScan()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionToggleSubScan() {
        guard session.tree.isValid(focusNodeId) else { return }
        session.toggleSubScan(on: focusNodeId)
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionLessDetail() {
        detailLevel = max(0, detailLevel - 1)
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionMoreDetail() {
        detailLevel = min(10, detailLevel + 1)
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionToggleFileClasses() {
        useFileClasses.toggle()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionToggleFreeSpace() {
        showFreeSpace.toggle()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionToggleUnknownSpace() {
        showUnknownSpace.toggle()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionToggleGrayOut() {
        filterGrayOut.toggle()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionToggleDuplicates() {
        let show = rightSidebarMode != .duplicates
        setRightSidebarMode(show ? .duplicates : .none)
        if show && duplicatesViewModel.result == nil && !duplicatesViewModel.isScanning && !session.tree.isSnapshot {
            duplicatesViewModel.startScan()
        }
    }

    @objc func actionToggleCleanup() {
        let show = rightSidebarMode != .cleanup
        setRightSidebarMode(show ? .cleanup : .none)
        if show {
            cleanupViewModel.refresh(autoExpandTop: cleanupViewModel.result == nil)
        }
    }

    private func setRightSidebarMode(_ mode: RightSidebarMode) {
        guard rightSidebarMode != mode else { return }
        let wasVisible = rightSidebarMode != .none
        rightSidebarMode = mode
        let nowVisible = mode != .none

        rightSidebarContainer.isHidden = !nowVisible
        duplicatesHostingView.isHidden = (mode != .duplicates)
        cleanupHostingView.isHidden = (mode != .cleanup)
        btnDuplicates.state = (mode == .duplicates) ? .on : .off
        btnCleanup.state = (mode == .cleanup) ? .on : .off

        if nowVisible {
            if !wasVisible {
                let totalWidth = splitView.bounds.width
                let desiredSidebar: CGFloat = min(460, max(380, totalWidth * 0.36))
                if totalWidth > desiredSidebar + 240 {
                    splitView.setPosition(totalWidth - desiredSidebar, ofDividerAt: 0)
                }
            }
            switch mode {
            case .duplicates:
                duplicatesViewModel.syncMapHighlightForActiveGroup()
            case .cleanup:
                cleanupViewModel.syncMapHighlight()
            case .none:
                break
            }
        } else {
            treemapView.setDuplicateHighlight(keepNodeIds: [], removeNodeIds: [])
        }
        splitView.adjustSubviews()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    private func setDuplicatesSidebarVisible(_ visible: Bool) {
        setRightSidebarMode(visible ? .duplicates : .none)
    }

    private func autoStretchRightSidebar(idealWidth: CGFloat, allowToggleBack: Bool) {
        guard isAnySidebarVisible else { return }
        let totalWidth = splitView.bounds.width
        let minMapWidth: CGFloat = allowToggleBack ? 240 : max(280, totalWidth * 0.42)
        let maxSidebarWidth = max(340, totalWidth - minMapWidth)
        let targetWidth = min(maxSidebarWidth, max(360, idealWidth))
        let currentWidth = rightSidebarContainer.frame.width

        let finalWidth: CGFloat
        if allowToggleBack && abs(currentWidth - targetWidth) < 18 && currentWidth > 400 {
            finalWidth = min(maxSidebarWidth, 380)
        } else if !allowToggleBack && currentWidth >= targetWidth {
            return
        } else {
            finalWidth = targetWidth
        }

        let dividerPos = max(220, totalWidth - finalWidth)
        splitView.setPosition(dividerPos, ofDividerAt: 0)
        forceRelayout = true
        scheduleLayout(force: true)
    }

    // MARK: - NSSplitViewDelegate (Free Dragging & Smooth Reflow)

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        220
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(220, splitView.bounds.width - 320)
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        false
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard isAnySidebarVisible else { return }
        forceRelayout = true
        scheduleLayout(force: false)
    }

    private func wireDuplicatesCallbacks() {
        duplicatesViewModel.currentScanContext = { [weak self] in
            guard let self else { return (DiskTree.rootId, .unfiltered) }
            return (self.focusNodeId, self.currentEvaluation)
        }
        duplicatesViewModel.onClose = { [weak self] in
            self?.setRightSidebarMode(.none)
        }
        duplicatesViewModel.onToggleMapHighlight = { [weak self] enabled in
            self?.setDuplicateMapHighlight(enabled)
        }
        duplicatesViewModel.onHighlightNodes = { [weak self] keepIds, removeIds in
            self?.treemapView.setDuplicateHighlight(keepNodeIds: keepIds, removeNodeIds: removeIds)
        }
        duplicatesViewModel.onZoomToFolderPath = { [weak self] folderPath in
            guard let self else { return }
            if let targetId = self.session.tree.findNodeId(atPath: folderPath) {
                self.navigate(to: targetId, zoomingIn: true)
            }
        }
        duplicatesViewModel.onQuickLookPath = { [weak self] path in
            self?.treemapView.openQuickLook(atPath: path)
        }
        duplicatesViewModel.onAutoStretchSidebar = { [weak self] idealWidth, allowToggleBack in
            self?.autoStretchRightSidebar(idealWidth: idealWidth, allowToggleBack: allowToggleBack)
        }
        duplicatesViewModel.onFilesystemModified = { [weak self] in
            guard let self else { return }
            self.session.scanner.refreshVolumeMetrics()
            self.forceRelayout = true
            self.scheduleLayout(force: true)
        }
    }

    private func wireCleanupCallbacks() {
        cleanupViewModel.currentFocusNodeId = { [weak self] in
            self?.focusNodeId ?? DiskTree.rootId
        }
        cleanupViewModel.onClose = { [weak self] in
            self?.setRightSidebarMode(.none)
        }
        cleanupViewModel.onHighlightNodes = { [weak self] keepIds, removeIds in
            self?.treemapView.setDuplicateHighlight(keepNodeIds: keepIds, removeNodeIds: removeIds)
        }
        cleanupViewModel.onZoomToFolderPath = { [weak self] folderPath in
            guard let self else { return }
            if let targetId = self.session.tree.findNodeId(atPath: folderPath) {
                self.navigate(to: targetId, zoomingIn: true)
            }
        }
        cleanupViewModel.onAutoStretchSidebar = { [weak self] idealWidth, allowToggleBack in
            self?.autoStretchRightSidebar(idealWidth: idealWidth, allowToggleBack: allowToggleBack)
        }
        cleanupViewModel.onFilesystemModified = { [weak self] in
            guard let self else { return }
            self.session.scanner.refreshVolumeMetrics()
            self.forceRelayout = true
            self.scheduleLayout(force: true)
        }
    }

    private func setDuplicateMapHighlight(_ enabled: Bool) {
        let rawParts = filterField.stringValue
            .split(separator: ";")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let withoutDup = rawParts.filter { token in
            let t = token.lowercased()
            return t != ":dup" && t != ":dups" && t != ":duplicate" && t != ":duplicates" && t != "|:dup"
        }
        if enabled {
            filterGrayOut = true
            btnGrayOut.state = .on
            let updated = (withoutDup + [":dup"]).joined(separator: ";")
            filterField.stringValue = updated
            applyFilterText(updated)
        } else {
            let updated = withoutDup.joined(separator: ";")
            filterField.stringValue = updated
            applyFilterText(updated)
        }
    }

    @objc func actionFocusFilter() {
        window?.makeFirstResponder(filterField)
    }

    @objc func actionApplyFilter() {
        pendingCLIAutoJobs = nil
        applyFilterText(filterField.stringValue)
        window?.makeFirstResponder(treemapView)
    }

    @objc func actionClearFilter() {
        filterField.stringValue = ""
        applyFilterText("")
        window?.makeFirstResponder(treemapView)
    }

    @objc func actionClearTagsInView() {
        session.tree.clearTags(under: focusNodeId)
        forceRelayout = true
        scheduleLayout(force: true)
    }

    @objc func actionExport() {
        let validFocus = session.tree.isValid(focusNodeId) ? focusNodeId : DiskTree.rootId
        let exp = ExportWindowController(tree: session.tree, focusNodeId: validFocus, evaluation: currentEvaluation)
        (NSApp.delegate as? AppDelegate)?.presentAuxiliaryWindow(exp)
    }

    @objc func actionSaveSnapshot() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.data]
        panel.nameFieldStringValue = "\(session.tree.rootDisplayName).\(SnapshotCodec.fileExtension)"
        panel.beginSheetModal(for: window!) { [weak self] resp in
            guard resp == .OK, let url = panel.url, let self else { return }
            let validFocus = self.session.tree.isValid(self.focusNodeId) ? self.focusNodeId : DiskTree.rootId
            do {
                try SnapshotCodec.save(
                    tree: self.session.tree,
                    focusNodeId: validFocus,
                    evaluation: self.currentEvaluation,
                    to: url
                )
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    private func applyFilterText(_ raw: String) {
        clearFilterButton.isHidden = raw.trimmingCharacters(in: .whitespaces).isEmpty
        do {
            compiledFilter = try FilterParser.parse(raw, config: ConfigStore.shared.config)
            filterField.textColor = .labelColor
            forceRelayout = true
            scheduleLayout(force: true)
        } catch {
            filterField.textColor = .systemRed
            statusLeftLabel.stringValue = L10n.tr("status.filter_error", error.localizedDescription)
        }
    }

    private func navigate(to nodeId: NodeID, zoomingIn: Bool) {
        guard nodeId != focusNodeId else { return }
        let srcRect = zoomingIn ? treemapView.rectForNode(nodeId) : nil
        let oldFocus = focusNodeId

        if historyIndex < history.count - 1 {
            history.removeSubrange((historyIndex + 1)...)
        }
        history.append(nodeId)
        historyIndex = history.count - 1
        focusNodeId = nodeId
        selectedNodeId = nil
        forceRelayout = true

        if zoomingIn {
            treemapView.triggerZoomAnimation(fromRect: srcRect, zoomingIn: true, durationMs: ConfigStore.shared.config.zoomAnimationDurationMs)
        }
        scheduleLayout(force: true)
        if !zoomingIn, let targetRect = treemapView.rectForNode(oldFocus) {
            treemapView.triggerZoomAnimation(fromRect: targetRect, zoomingIn: false, durationMs: ConfigStore.shared.config.zoomAnimationDurationMs)
        }
    }

    // MARK: - TreemapViewDelegate

    func treemapViewDidSelectUnknownSpace(_ view: TreemapNSView) {
        selectedNodeId = nil
        forceRelayout = true
        scheduleLayout(force: true)

        if rightSidebarMode == .cleanup {
            cleanupViewModel.highlightUnknownSpaceRule()
        }
    }

    func treemapView(_ view: TreemapNSView, didSelectNode nodeId: NodeID?) {
        selectedNodeId = nodeId
        forceRelayout = true
        scheduleLayout(force: true)

        // When Smart Cleanup sidebar is open, highlight all cleanup rules inside the clicked folder
        // (largest in blue + smooth scroll, additional related rules in yellow)!
        if rightSidebarMode == .cleanup {
            if let nodeId, nodeId != DiskTree.rootId {
                let clickedPath: String? = session.tree.withReadLock {
                    guard session.tree.isValidUnlocked(nodeId) else { return nil }
                    return session.tree.fullPathUnlocked(of: nodeId)
                }
                cleanupViewModel.highlightRules(forFolderPath: clickedPath)
            } else {
                cleanupViewModel.highlightRules(forFolderPath: nil)
            }
        }

        // When duplicates are available and the user clicks a folder containing duplicates,
        // automatically open the right sidebar filtered to that folder!
        if let nodeId, session.duplicateResult != nil, rightSidebarMode != .cleanup {
            let folderInfo: (path: String, name: String, isDir: Bool)? = session.tree.withReadLock {
                guard session.tree.isValidUnlocked(nodeId) else { return nil }
                return (
                    session.tree.fullPathUnlocked(of: nodeId),
                    session.tree.nameUnlocked(of: nodeId),
                    session.tree.isDirectoryUnlocked(nodeId)
                )
            }
            if let info = folderInfo, info.isDir {
                if nodeId == DiskTree.rootId {
                    if isDuplicatesSidebarVisible {
                        duplicatesViewModel.setContextFolder(path: nil, name: nil)
                    }
                } else if duplicatesViewModel.hasDuplicates(underFolderPath: info.path) {
                    duplicatesViewModel.setContextFolder(path: info.path, name: info.name)
                    if !isDuplicatesSidebarVisible {
                        setDuplicatesSidebarVisible(true)
                    }
                }
            }
        }
    }

    func treemapView(_ view: TreemapNSView, didHoverNode nodeId: NodeID?, rect: TreemapRect?) {
        if let nodeId, let path = session.tree.withReadLock({
            session.tree.isValidUnlocked(nodeId) ? session.tree.fullPathUnlocked(of: nodeId) : nil
        }) {
            statusLeftLabel.stringValue = path
        }
    }

    func treemapView(_ view: TreemapNSView, didRequestZoomInto nodeId: NodeID) {
        navigate(to: nodeId, zoomingIn: true)
    }

    func treemapViewDidRequestBack(_ view: TreemapNSView) { actionBack() }
    func treemapViewDidRequestForward(_ view: TreemapNSView) { actionForward() }
    func treemapViewDidRequestUp(_ view: TreemapNSView) { actionUp() }
    func treemapViewDidRequestHome(_ view: TreemapNSView) { actionHome() }

    func treemapView(_ view: TreemapNSView, didRequestDetailDelta delta: Int) {
        detailLevel = max(0, min(10, detailLevel + delta))
        forceRelayout = true
        scheduleLayout(force: true)
    }

    func treemapView(_ view: TreemapNSView, didRequestTag color: TagColor, on nodeId: NodeID) {
        if color == .none {
            session.tree.setTag(.none, on: nodeId)
        } else {
            session.tree.toggleTag(color, on: nodeId)
        }
        forceRelayout = true
        scheduleLayout(force: true)
    }

    func treemapViewDidRequestClearTags(_ view: TreemapNSView) {
        actionClearTagsInView()
    }

    func treemapView(_ view: TreemapNSView, didRequestHideWithRedTag nodeId: NodeID) {
        session.tree.setTag(.red, on: nodeId)
        let current = filterField.stringValue.trimmingCharacters(in: .whitespaces)
        if !current.lowercased().contains("|:r") && !current.lowercased().contains("|:red") {
            let updated = current.isEmpty ? "|:red" : "\(current);|:red"
            filterField.stringValue = updated
            applyFilterText(updated)
        } else {
            forceRelayout = true
            scheduleLayout(force: true)
        }
    }

    func treemapView(_ view: TreemapNSView, didDropPaths paths: [String]) {
        (NSApp.delegate as? AppDelegate)?.openPaths(paths)
    }

    func treemapViewDidModifyFilesystem(_ view: TreemapNSView) {
        session.scanner.refreshVolumeMetrics()
        forceRelayout = true
        scheduleLayout(force: true)
    }

    func treemapViewIsFilterActive(_ view: TreemapNSView) -> Bool {
        !compiledFilter.isEmpty
    }

    // MARK: - CLI Auto-Export Execution

    func runPendingCLIAutoExportsIfReady() {
        guard let job = pendingCLIAutoJobs else { return }
        pendingCLIAutoJobs = nil
        let targetFocusId = session.tree.isValid(focusNodeId) ? focusNodeId : DiskTree.rootId
        let eval = session.tree.withReadLock {
            FilterEngine.evaluate(
                filter: compiledFilter,
                tree: session.tree,
                root: targetFocusId,
                useDiskSize: ConfigStore.shared.config.useDiskSize,
                duplicateNodeIds: session.duplicateNodeIds
            )
        }

        for snapPath in job.saveSnapshotPaths {
            try? SnapshotCodec.save(tree: session.tree, focusNodeId: targetFocusId, evaluation: eval, to: URL(fileURLWithPath: snapPath))
        }
        for exp in job.exports {
            if let profile = ConfigStore.shared.config.exportProfiles.first(where: { $0.name == exp.profileName }) {
                let text = ExportEngine.render(profile: profile, tree: session.tree, focusNodeId: targetFocusId, evaluation: eval)
                try? text.write(toFile: exp.outputPath, atomically: true, encoding: .utf8)
            }
        }
        onCLIAutoJobsFinished?()
    }

    // MARK: - NSWindowDelegate

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let win = window else { return }
        isWindowOccluded = !win.occlusionState.contains(.visible)
        updatePauseState()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        isWindowMiniaturized = true
        updatePauseState()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        isWindowMiniaturized = false
        updatePauseState()
    }

    func windowWillClose(_ notification: Notification) {
        duplicatesViewModel.cancelScan()
        refreshTimer?.invalidate()
        refreshTimer = nil
        treemapView.isPaused = true
        ScanSessionManager.shared.releaseSession(session, viewerId: viewerId)
        (NSApp.delegate as? AppDelegate)?.mainWindowDidClose(self)
    }
}
