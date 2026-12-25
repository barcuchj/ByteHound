import AppKit
import ByteHoundCore

/// Main SpaceSniffer-style window displaying a single interactive treemap view
/// backed by a shared `ScanSession`, with browser-like navigation, detail depth,
/// single-line filter, progress bar, status bar, DynaSmooth FPS, and occlusion throttling.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, TreemapViewDelegate {
    let session: ScanSession
    private var focusNodeId: UInt64
    private var history: [UInt64] = []
    private var historyIndex: Int = 0

    private var detailLevel: Int
    private var useFileClasses: Bool
    private var showFreeSpace: Bool
    private var showUnknownSpace: Bool
    private var filterGrayOut: Bool
    private var selectedNodeId: UInt64?

    private var compiledFilter: CompiledFilter = .empty
    private var currentEvaluation: FilterEvaluation = .unfiltered
    private var lastRenderedRevision: UInt64 = 0
    private var lastLayoutBounds: CGRect = .zero
    private var forceRelayout = true

    // UI Elements
    private let treemapView = TreemapNSView()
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

    nonisolated(unsafe) private var refreshTimer: Timer?
    private var isWindowOccluded = false
    private var pendingCLIAutoJobs: CLIViewJob?
    private var onCLIAutoJobsFinished: (() -> Void)?

    init(
        session: ScanSession,
        initialFocusPath: String? = nil,
        initialFilter: String? = nil,
        cliJob: CLIViewJob? = nil,
        onCLIAutoJobsFinished: (() -> Void)? = nil
    ) {
        self.session = session
        let cfg = ConfigStore.shared.config
        self.detailLevel = cfg.initialDetailLevel
        self.useFileClasses = (cfg.defaultStyle == .fileClasses)
        self.showFreeSpace = cfg.showFreeSpace
        self.showUnknownSpace = cfg.showUnknownSpace
        self.filterGrayOut = cfg.defaultFilterGrayOut
        self.pendingCLIAutoJobs = cliJob
        self.onCLIAutoJobsFinished = onCLIAutoJobsFinished

        if let initialFocusPath, let found = session.tree.findNode(atPath: initialFocusPath) {
            self.focusNodeId = found.id
        } else {
            self.focusNodeId = session.tree.root.id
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
        buildUI()
        subscribeNotifications()

        if let initialFilter, !initialFilter.isEmpty {
            filterField.stringValue = initialFilter
            applyFilterText(initialFilter)
        }

        recomputeAndRender()
        startRefreshTimer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        refreshTimer?.invalidate()
    }

    // MARK: - UI Construction

    private func buildUI() {
        guard let content = window?.contentView else { return }

        // Top classic SpaceSniffer compact toolbar bar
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

        for v: NSView in [
            btnNew, makeDivider(),
            btnBack, btnForward, btnUp, btnHome, makeDivider(),
            btnScan, btnSubScan, makeDivider(),
            btnLess, btnMore, makeDivider(),
            btnClasses, btnFree, btnUnknown, btnGrayOut
        ] {
            buttonStack.addArrangedSubview(v)
        }

        // Filter input + buttons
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

        // Progress bar (upper right, just like SpaceSniffer)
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

        // Treemap canvas
        treemapView.translatesAutoresizingMaskIntoConstraints = false
        treemapView.delegate = self

        // Bottom status bar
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
        content.addSubview(treemapView)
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
            filterField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),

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

            treemapView.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            treemapView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            treemapView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            treemapView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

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
        nc.addObserver(self, selector: #selector(handleConfigChange), name: ConfigStore.didChangeNotification, object: nil)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshTick()
            }
        }
    }

    private var lastRenderTimestamp: CFAbsoluteTime = 0

    private func refreshTick() {
        // Automatic occlusion throttling: skip rendering while minimized/hidden so scan uses 100% CPU!
        if isWindowOccluded || (window?.isMiniaturized ?? false) {
            return
        }

        let cfg = ConfigStore.shared.config
        let curBounds = treemapView.treemapBounds
        let boundsChanged = curBounds != lastLayoutBounds
        let treeRev = session.tree.revision
        let needsUpdate = forceRelayout || boundsChanged || (treeRev != lastRenderedRevision)
        guard needsUpdate else { return }

        // DynaSmooth: full smoothness while user interacts; ramp down to 2.5 FPS during idle background scan
        if !forceRelayout && !boundsChanged && session.scanner.isScanning {
            let idleSec = CFAbsoluteTimeGetCurrent() - treemapView.lastMouseActivityTime
            let targetFPS: Double
            if cfg.dynaSmooth && idleSec > 1.5 {
                targetFPS = max(2.0, min(cfg.animationFPS, 3.0))
            } else {
                targetFPS = max(1.0, cfg.animationFPS)
            }
            if CFAbsoluteTimeGetCurrent() - lastRenderTimestamp < (1.0 / targetFPS) {
                return
            }
        }

        recomputeAndRender()
    }

    @objc private func handleSessionUpdate(_ note: Notification) {
        // Refresh tick picks up revision deltas smoothly via DynaSmooth
    }

    @objc private func handleSessionComplete(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.forceRelayout = true
            self.recomputeAndRender()

            let completedNormally = (note.userInfo?["completed"] as? Bool) ?? true
            if completedNormally && ConfigStore.shared.config.bounceDockOnComplete && !NSApp.isActive {
                NSApp.requestUserAttention(.informationalRequest)
            }
            if completedNormally {
                self.runPendingCLIAutoExportsIfReady()
            }
        }
    }

    @objc private func handleConfigChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.forceRelayout = true
            self.recomputeAndRender()
        }
    }

    // MARK: - Core Layout & Render

    func recomputeAndRender() {
        let cfg = ConfigStore.shared.config
        let bounds = treemapView.treemapBounds
        lastLayoutBounds = bounds
        lastRenderTimestamp = CFAbsoluteTimeGetCurrent()

        let (rects, eval, focusPath, viewablePct, state, totalFiles, totalFolders, totalSize, freeBytes, rev) =
            session.tree.withReadLock { () -> ([TreemapRect], FilterEvaluation, String, Double, ScanState, Int, Int, UInt64, UInt64, UInt64) in
                let focusNode = session.tree.node(for: focusNodeId) ?? session.tree.root
                if focusNode.id != focusNodeId {
                    focusNodeId = focusNode.id
                }
                let eval = FilterEngine.evaluate(
                    filter: compiledFilter,
                    root: focusNode,
                    useDiskSize: cfg.useDiskSize
                )

                // Build selected ancestor path so single-click digging always expands the selected branch
                var selectedAncestors: Set<UInt64> = []
                if let selId = selectedNodeId, let selNode = session.tree.node(for: selId) {
                    for anc in selNode.pathNodes() {
                        selectedAncestors.insert(anc.id)
                    }
                }

                let opts = SquarifiedLayout.Options(
                    maxDetailDepth: detailLevel,
                    minElementSizePx: CGFloat(cfg.minElementSizePx),
                    aspectRatioBias: CGFloat(cfg.elementProportions),
                    sortItemsBySize: cfg.sortItemsBySize,
                    showFreeSpace: showFreeSpace,
                    showUnknownSpace: showUnknownSpace,
                    filterGrayOut: filterGrayOut,
                    headerHeight: max(15, CGFloat(cfg.fontSize) + 6),
                    padding: 3,
                    selectedAncestorIds: selectedAncestors
                )

                let rects = SquarifiedLayout.compute(
                    tree: session.tree,
                    focusNode: focusNode,
                    bounds: bounds,
                    evaluation: eval,
                    options: opts
                )

                let rootSize = max(1, session.tree.root.size(useDiskSize: cfg.useDiskSize))
                let focusSz = focusNode.size(useDiskSize: cfg.useDiskSize)
                let pct = min(1.0, Double(focusSz) / Double(rootSize))

                return (
                    rects,
                    eval,
                    focusNode.fullPath,
                    pct,
                    session.tree.scanState,
                    focusNode.totalFileCount,
                    focusNode.totalFolderCount,
                    focusSz,
                    session.tree.volumeAvailableBytes,
                    session.tree.revision
                )
            }

        currentEvaluation = eval
        lastRenderedRevision = rev
        forceRelayout = false

        treemapView.update(
            tree: session.tree,
            rects: rects,
            config: cfg,
            useFileClasses: useFileClasses,
            viewablePercent: viewablePct,
            selectedNodeId: selectedNodeId
        )

        updateChrome(
            focusPath: focusPath,
            state: state,
            totalFiles: totalFiles,
            totalFolders: totalFolders,
            totalSize: totalSize,
            freeBytes: freeBytes,
            viewablePct: viewablePct,
            eval: eval,
            cfg: cfg
        )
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
        // Window title (includes drive free space & scan progress per SpaceSniffer v1.3.0.0!)
        var titleParts = [L10n.tr("app.name"), focusPath]
        if session.tree.isVolumeRoot && freeBytes > 0 {
            titleParts.append("\(L10n.formatBytes(freeBytes)) free")
        }
        if state == .scanning, let frac = session.tree.scanProgressFraction {
            titleParts.append(String(format: "%.0f%%", frac * 100))
        }
        window?.title = titleParts.joined(separator: " — ")

        // Navigation buttons
        btnBack.isEnabled = historyIndex > 0
        btnForward.isEnabled = historyIndex < history.count - 1
        btnUp.isEnabled = focusNodeId != session.tree.root.id
        btnHome.isEnabled = focusNodeId != session.tree.root.id

        // Scan buttons
        let isSnap = session.tree.isSnapshot
        btnScan.isEnabled = !isSnap
        btnScan.image = NSImage(
            systemSymbolName: session.scanner.isScanning ? "stop.fill" : "play.fill",
            accessibilityDescription: nil
        )
        btnSubScan.isEnabled = !isSnap && focusNodeId != session.tree.root.id
        btnSubScan.image = NSImage(
            systemSymbolName: session.scanner.isSubScanning ? "stop.circle.fill" : "scope",
            accessibilityDescription: nil
        )

        btnClasses.state = useFileClasses ? .on : .off
        btnFree.isEnabled = session.tree.isVolumeRoot && focusNodeId == session.tree.root.id
        btnFree.state = showFreeSpace ? .on : .off
        btnUnknown.isEnabled = session.tree.isVolumeRoot && focusNodeId == session.tree.root.id
        btnUnknown.state = showUnknownSpace ? .on : .off
        btnGrayOut.state = filterGrayOut ? .on : .off

        // Progress bar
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

        // Status bar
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
        if focusNodeId != session.tree.root.id {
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
        recomputeAndRender()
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
        recomputeAndRender()
    }

    @objc func actionUp() {
        let parentId: UInt64? = session.tree.withReadLock {
            session.tree.node(for: focusNodeId)?.parent?.id
        }
        guard let parentId else { return }
        navigate(to: parentId, zoomingIn: false)
    }

    @objc func actionHome() {
        guard focusNodeId != session.tree.root.id else { return }
        navigate(to: session.tree.root.id, zoomingIn: false)
    }

    @objc func actionToggleMasterScan() {
        pendingCLIAutoJobs = nil
        session.restartMasterScan()
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionToggleSubScan() {
        guard let node = session.tree.node(for: focusNodeId) else { return }
        session.toggleSubScan(on: node)
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionLessDetail() {
        detailLevel = max(0, detailLevel - 1)
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionMoreDetail() {
        detailLevel = min(10, detailLevel + 1)
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionToggleFileClasses() {
        useFileClasses.toggle()
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionToggleFreeSpace() {
        showFreeSpace.toggle()
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionToggleUnknownSpace() {
        showUnknownSpace.toggle()
        forceRelayout = true
        recomputeAndRender()
    }

    @objc func actionToggleGrayOut() {
        filterGrayOut.toggle()
        forceRelayout = true
        recomputeAndRender()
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
        recomputeAndRender()
    }

    @objc func actionExport() {
        guard let focusNode = session.tree.node(for: focusNodeId) else { return }
        let exp = ExportWindowController(tree: session.tree, focusNode: focusNode, evaluation: currentEvaluation)
        (NSApp.delegate as? AppDelegate)?.presentAuxiliaryWindow(exp)
    }

    @objc func actionSaveSnapshot() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.data]
        panel.nameFieldStringValue = "\(session.tree.root.name).\(SnapshotCodec.fileExtension)"
        panel.beginSheetModal(for: window!) { [weak self] resp in
            guard resp == .OK, let url = panel.url, let self else { return }
            let focusNode = self.session.tree.node(for: self.focusNodeId) ?? self.session.tree.root
            do {
                try SnapshotCodec.save(
                    tree: self.session.tree,
                    focusNode: focusNode,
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
            recomputeAndRender()
        } catch {
            filterField.textColor = .systemRed
            statusLeftLabel.stringValue = L10n.tr("status.filter_error", error.localizedDescription)
        }
    }

    private func navigate(to nodeId: UInt64, zoomingIn: Bool) {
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
        recomputeAndRender()
        if !zoomingIn, let targetRect = treemapView.rectForNode(oldFocus) {
            treemapView.triggerZoomAnimation(fromRect: targetRect, zoomingIn: false, durationMs: ConfigStore.shared.config.zoomAnimationDurationMs)
        }
    }

    // MARK: - TreemapViewDelegate

    func treemapView(_ view: TreemapNSView, didSelectNode nodeId: UInt64?) {
        selectedNodeId = nodeId
        // Single click on a folder drills into it by refreshing layout with selectedAncestorIds!
        forceRelayout = true
        recomputeAndRender()
    }

    func treemapView(_ view: TreemapNSView, didHoverNode nodeId: UInt64?, rect: TreemapRect?) {
        if let nodeId, let path = session.tree.withReadLock({ session.tree.node(for: nodeId)?.fullPath }) {
            statusLeftLabel.stringValue = path
        }
    }

    func treemapView(_ view: TreemapNSView, didRequestZoomInto nodeId: UInt64) {
        navigate(to: nodeId, zoomingIn: true)
    }

    func treemapViewDidRequestBack(_ view: TreemapNSView) { actionBack() }
    func treemapViewDidRequestForward(_ view: TreemapNSView) { actionForward() }
    func treemapViewDidRequestUp(_ view: TreemapNSView) { actionUp() }
    func treemapViewDidRequestHome(_ view: TreemapNSView) { actionHome() }

    func treemapView(_ view: TreemapNSView, didRequestDetailDelta delta: Int) {
        detailLevel = max(0, min(10, detailLevel + delta))
        forceRelayout = true
        recomputeAndRender()
    }

    func treemapView(_ view: TreemapNSView, didRequestTag color: TagColor, on nodeId: UInt64) {
        if color == .none {
            session.tree.setTag(.none, on: nodeId)
        } else {
            session.tree.toggleTag(color, on: nodeId)
        }
        forceRelayout = true
        recomputeAndRender()
    }

    func treemapViewDidRequestClearTags(_ view: TreemapNSView) {
        actionClearTagsInView()
    }

    func treemapView(_ view: TreemapNSView, didRequestHideWithRedTag nodeId: UInt64) {
        session.tree.setTag(.red, on: nodeId)
        let current = filterField.stringValue.trimmingCharacters(in: .whitespaces)
        if !current.lowercased().contains("|:r") && !current.lowercased().contains("|:red") {
            let updated = current.isEmpty ? "|:red" : "\(current);|:red"
            filterField.stringValue = updated
            applyFilterText(updated)
        } else {
            forceRelayout = true
            recomputeAndRender()
        }
    }

    func treemapView(_ view: TreemapNSView, didDropPaths paths: [String]) {
        (NSApp.delegate as? AppDelegate)?.openPaths(paths)
    }

    func treemapViewDidModifyFilesystem(_ view: TreemapNSView) {
        session.scanner.refreshVolumeMetrics()
        forceRelayout = true
        recomputeAndRender()
    }

    func treemapViewIsFilterActive(_ view: TreemapNSView) -> Bool {
        !compiledFilter.isEmpty
    }

    // MARK: - CLI Auto-Export Execution

    func runPendingCLIAutoExportsIfReady() {
        guard let job = pendingCLIAutoJobs else { return }
        pendingCLIAutoJobs = nil
        let focusNode = session.tree.node(for: focusNodeId) ?? session.tree.root
        let eval = session.tree.withReadLock {
            FilterEngine.evaluate(filter: compiledFilter, root: focusNode, useDiskSize: ConfigStore.shared.config.useDiskSize)
        }

        for snapPath in job.saveSnapshotPaths {
            try? SnapshotCodec.save(tree: session.tree, focusNode: focusNode, evaluation: eval, to: URL(fileURLWithPath: snapPath))
        }
        for exp in job.exports {
            if let profile = ConfigStore.shared.config.exportProfiles.first(where: { $0.name == exp.profileName }) {
                let text = ExportEngine.render(profile: profile, tree: session.tree, focusNode: focusNode, evaluation: eval)
                try? text.write(toFile: exp.outputPath, atomically: true, encoding: .utf8)
            }
        }
        onCLIAutoJobsFinished?()
    }

    // MARK: - NSWindowDelegate

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let win = window else { return }
        isWindowOccluded = !win.occlusionState.contains(.visible)
        if !isWindowOccluded {
            forceRelayout = true
            recomputeAndRender()
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        ScanSessionManager.shared.releaseSession(session)
        (NSApp.delegate as? AppDelegate)?.mainWindowDidClose(self)
    }
}
