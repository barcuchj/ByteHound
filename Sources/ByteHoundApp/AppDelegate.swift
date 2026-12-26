import AppKit
import ByteHoundCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindows: [MainWindowController] = []
    private var auxiliaryWindows: [NSWindowController] = []
    private var startDialog: StartDialogController?
    private var configWindow: ConfigurationWindowController?
    private var logConsole: LogConsoleWindowController?
    private var pendingAutoCloseJobs = 0
    private var cliAutoCloseEnabled = false
    private var didFinishLaunching = false
    private var launchCLIPaths: Set<String> = []
    private var launchTimestamp: CFAbsoluteTime = 0

    // System sleep / lock / fast-user-switch tracking
    private var isScreenLocked = false
    private var isDisplayAsleep = false
    private var isSessionResigned = false
    private var isSystemPaused: Bool {
        isScreenLocked || isDisplayAsleep || isSessionResigned
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Initialize Config & Language
        _ = ConfigStore.shared
        rebuildMainMenu()

        // Register macOS Finder Service ("Scan with ByteHound")
        NSApp.servicesProvider = self

        // Observe screen lock, display sleep, system sleep, and session switch so ByteHound
        // uses 0% CPU and stops WindowServer/FSEvents traffic while the Mac is locked or asleep.
        subscribeSystemPowerNotifications()

        // Listen for log console auto-popup
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLogAppended(_:)),
            name: LogStore.didAppendNotification,
            object: nil
        )

        // Handle CLI arguments
        didFinishLaunching = true
        let cliPlan = CLIParser.parse(arguments: CommandLine.arguments)
        if cliPlan.showHelp {
            print(L10n.tr("help.cli.body"))
            NSApp.terminate(nil)
            return
        }

        if !cliPlan.jobs.isEmpty {
            launchTimestamp = CFAbsoluteTimeGetCurrent()
            for job in cliPlan.jobs {
                switch job.source {
                case .scan(let p), .loadSnapshot(let p):
                    launchCLIPaths.insert(DiskTree.normalizePath(p))
                }
            }
            let hasExportJobs = cliPlan.jobs.contains { !$0.exports.isEmpty || !$0.saveSnapshotPaths.isEmpty }
            cliAutoCloseEnabled = cliPlan.autoClose && hasExportJobs
            for job in cliPlan.jobs {
                if !job.exports.isEmpty || !job.saveSnapshotPaths.isEmpty {
                    pendingAutoCloseJobs += 1
                }
                launchCLIJob(job)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // If Finder Open-With already opened a window before applicationDidFinishLaunching, skip Start Dialog
        if !mainWindows.isEmpty {
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        showStartDialog()
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - System Lock / Sleep Lifecycle

    private func subscribeSystemPowerNotifications() {
        let wsNC = NSWorkspace.shared.notificationCenter
        wsNC.addObserver(self, selector: #selector(handleDisplaySleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleDisplayWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleSystemSleep), name: NSWorkspace.willSleepNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleSystemWake), name: NSWorkspace.didWakeNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleSessionResigned), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleSessionBecameActive), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        let distNC = DistributedNotificationCenter.default()
        distNC.addObserver(self, selector: #selector(handleScreenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distNC.addObserver(self, selector: #selector(handleScreenUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func handleScreenLocked() {
        isScreenLocked = true
        propagateSystemPauseState()
    }

    @objc private func handleScreenUnlocked() {
        isScreenLocked = false
        isDisplayAsleep = false
        propagateSystemPauseState()
    }

    @objc private func handleDisplaySleep() {
        isDisplayAsleep = true
        propagateSystemPauseState()
    }

    @objc private func handleDisplayWake() {
        isDisplayAsleep = false
        propagateSystemPauseState()
    }

    @objc private func handleSystemSleep() {
        isDisplayAsleep = true
        propagateSystemPauseState()
    }

    @objc private func handleSystemWake() {
        isDisplayAsleep = false
        propagateSystemPauseState()
    }

    @objc private func handleSessionResigned() {
        isSessionResigned = true
        propagateSystemPauseState()
    }

    @objc private func handleSessionBecameActive() {
        isSessionResigned = false
        propagateSystemPauseState()
    }

    private func propagateSystemPauseState() {
        let paused = isSystemPaused
        ScanSessionManager.shared.setSystemPaused(paused)
        for win in mainWindows {
            win.setSystemPaused(paused)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showStartDialog()
        }
        return true
    }

    /// Finder "Open With" / Dragging onto Dock icon
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        // Avoid double-opening paths that macOS AppKit forwards from CLI `--args scan <path>`
        if !didFinishLaunching && !CLIParser.parse(arguments: CommandLine.arguments).jobs.isEmpty {
            sender.reply(toOpenOrPrint: .success)
            return
        }
        let cliKeywords: Set<String> = ["scan", "load", "filter", "export", "save", "autoclose", "help"]
        let isInitialLaunchWindow = (CFAbsoluteTimeGetCurrent() - launchTimestamp) < 2.0
        let realPaths = filenames.filter { f in
            guard !cliKeywords.contains(f.lowercased()),
                  FileManager.default.fileExists(atPath: f) else { return false }
            if isInitialLaunchWindow && launchCLIPaths.contains(DiskTree.normalizePath(f)) {
                return false
            }
            return true
        }
        if !realPaths.isEmpty {
            openPaths(realPaths)
        }
        sender.reply(toOpenOrPrint: .success)
    }

    /// macOS Services handler ("Scan with ByteHound" in Finder right-click menu)
    @objc func scanWithByteHoundService(
        _ pboard: NSPasteboard,
        userData: String,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        guard let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else {
            return
        }
        openPaths(urls.map(\.path))
        NSApp.activate(ignoringOtherApps: true)
    }

    func rebuildMainMenu() {
        NSApp.mainMenu = MainMenuBuilder.build(delegate: self)
    }

    // MARK: - Opening Views & Snapshots

    func openPaths(_ paths: [String]) {
        for raw in paths {
            let norm = DiskTree.normalizePath(raw)
            if norm.lowercased().hasSuffix(".\(SnapshotCodec.fileExtension)") {
                loadSnapshot(at: URL(fileURLWithPath: norm))
            } else {
                openScanWindow(forPath: norm, initialFilter: nil, cliJob: nil)
            }
        }
    }

    func openScanWindow(forPath path: String, initialFilter: String?, cliJob: CLIViewJob?) {
        let (session, focusPath) = ScanSessionManager.shared.acquireSession(forPath: path)
        let ctrl = MainWindowController(
            session: session,
            initialFocusPath: focusPath,
            initialFilter: initialFilter,
            cliJob: cliJob,
            onCLIAutoJobsFinished: { [weak self] in
                self?.cliExportJobFinished()
            }
        )
        ctrl.setSystemPaused(isSystemPaused)
        cascadeWindow(ctrl.window)
        mainWindows.append(ctrl)
        ctrl.showWindow(nil)

        if session.tree.scanState == .completed {
            ctrl.runPendingCLIAutoExportsIfReady()
        }
    }

    func loadSnapshot(at url: URL, initialFilter: String? = nil, cliJob: CLIViewJob? = nil) {
        do {
            let tree = try SnapshotCodec.load(from: url)
            let session = ScanSessionManager.shared.createSnapshotSession(tree: tree)
            let ctrl = MainWindowController(
                session: session,
                initialFocusPath: nil,
                initialFilter: initialFilter,
                cliJob: cliJob,
                onCLIAutoJobsFinished: { [weak self] in
                    self?.cliExportJobFinished()
                }
            )
            ctrl.setSystemPaused(isSystemPaused)
            cascadeWindow(ctrl.window)
            mainWindows.append(ctrl)
            ctrl.showWindow(nil)
            ctrl.runPendingCLIAutoExportsIfReady()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func launchCLIJob(_ job: CLIViewJob) {
        switch job.source {
        case .scan(let path):
            openScanWindow(forPath: path, initialFilter: job.filter, cliJob: job)
        case .loadSnapshot(let path):
            loadSnapshot(at: URL(fileURLWithPath: path), initialFilter: job.filter, cliJob: job)
        }
    }

    private func cliExportJobFinished() {
        pendingAutoCloseJobs = max(0, pendingAutoCloseJobs - 1)
        if cliAutoCloseEnabled && pendingAutoCloseJobs == 0 {
            NSApp.terminate(nil)
        }
    }

    func mainWindowDidClose(_ controller: MainWindowController) {
        mainWindows.removeAll { $0 === controller }
    }

    func presentAuxiliaryWindow(_ controller: NSWindowController) {
        auxiliaryWindows.removeAll { $0.window?.isVisible == false }
        auxiliaryWindows.append(controller)
        controller.showWindow(nil)
    }

    private func cascadeWindow(_ win: NSWindow?) {
        guard let win, let last = mainWindows.last?.window else { return }
        let offset: CGFloat = 24
        var frame = last.frame
        frame.origin.x += offset
        frame.origin.y -= offset
        win.setFrame(frame, display: false)
    }

    // MARK: - Menu Actions

    @objc func showStartDialog() {
        let dialog = StartDialogController(
            onStartPaths: { [weak self] paths in
                self?.openPaths(paths)
            },
            onLoadSnapshot: { [weak self] url in
                self?.loadSnapshot(at: url)
            }
        )
        startDialog = dialog
        dialog.showWindow(nil)
        dialog.window?.makeKeyAndOrderFront(nil)
    }

    @objc func openSnapshotPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            loadSnapshot(at: url)
        }
    }

    @objc func showConfiguration() {
        if configWindow == nil {
            configWindow = ConfigurationWindowController()
        }
        configWindow?.showWindow(nil)
        configWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func showLogConsole() {
        if logConsole == nil {
            logConsole = LogConsoleWindowController()
        }
        logConsole?.showWindow(nil)
        logConsole?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func showFilteringHelp() {
        presentAuxiliaryWindow(HelpWindowController(topic: .filtering))
    }

    @objc func showTaggingHelp() {
        presentAuxiliaryWindow(HelpWindowController(topic: .tagging))
    }

    @objc func showCLIHelp() {
        presentAuxiliaryWindow(HelpWindowController(topic: .cli))
    }

    @objc func showAbout() {
        presentAuxiliaryWindow(HelpWindowController(topic: .about))
    }

    @objc func tileWindowsHorizontally() {
        tileMainWindows(horizontal: true)
    }

    @objc func tileWindowsVertically() {
        tileMainWindows(horizontal: false)
    }

    private func tileMainWindows(horizontal: Bool) {
        let visible = mainWindows.compactMap(\.window).filter(\.isVisible)
        guard !visible.isEmpty, let screenFrame = NSScreen.main?.visibleFrame else { return }
        let count = CGFloat(visible.count)
        for (i, win) in visible.enumerated() {
            let idx = CGFloat(i)
            let frame: NSRect
            if horizontal {
                let h = screenFrame.height / count
                frame = NSRect(x: screenFrame.minX, y: screenFrame.maxY - h * (idx + 1), width: screenFrame.width, height: h)
            } else {
                let w = screenFrame.width / count
                frame = NSRect(x: screenFrame.minX + w * idx, y: screenFrame.minY, width: w, height: screenFrame.height)
            }
            win.setFrame(frame, display: true, animate: true)
        }
    }

    @objc private func handleLogAppended(_ note: Notification) {
        guard let entry = note.object as? LogEntry else { return }
        let cfg = ConfigStore.shared.config
        guard cfg.popupLogConsoleOnEvent,
              !LogStore.shared.isPopupSuppressed,
              !isSystemPaused,
              entry.severity == .warning || entry.severity == .error else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isSystemPaused else { return }
            if self.logConsole?.window?.isVisible != true {
                self.showLogConsole()
            }
        }
    }
}
