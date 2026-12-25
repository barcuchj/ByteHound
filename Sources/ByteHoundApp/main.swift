import AppKit
import ByteHoundCore

// Handle pure headless CLI commands (`help`, or `autoclose` batch scan/load + export/save)
// before spinning up AppKit / WindowServer, so ByteHound works seamlessly in scripts and SSH.
let cliPlan = CLIParser.parse(arguments: CommandLine.arguments)
_ = ConfigStore.shared

if cliPlan.showHelp {
    print(L10n.tr("help.cli.body"))
    exit(0)
}

if cliPlan.autoClose && !cliPlan.jobs.isEmpty && cliPlan.jobs.contains(where: { !$0.exports.isEmpty || !$0.saveSnapshotPaths.isEmpty }) {
    let cfg = ConfigStore.shared.config
    var hadError = false
    for job in cliPlan.jobs {
        let tree: DiskTree
        switch job.source {
        case .scan(let rawPath):
            let norm = DiskTree.normalizePath(rawPath)
            guard FileManager.default.fileExists(atPath: norm) else {
                fputs("ByteHound error: path does not exist: \(norm)\n", stderr)
                hadError = true
                continue
            }
            let cap = VolumeInfo.capacity(forPath: norm)
            tree = DiskTree(rootPath: norm, isVolumeRoot: cap?.isVolumeRoot ?? (norm == "/"))
            if let cap { tree.updateVolumeMetrics(total: cap.total, available: cap.available) }
            let sema = DispatchSemaphore(value: 0)
            let scanner = FastScanner(tree: tree, onComplete: { _ in sema.signal() })
            scanner.startMasterScan()
            sema.wait()

        case .loadSnapshot(let snapPath):
            do {
                tree = try SnapshotCodec.load(from: URL(fileURLWithPath: DiskTree.normalizePath(snapPath)))
            } catch {
                fputs("ByteHound error loading snapshot '\(snapPath)': \(error.localizedDescription)\n", stderr)
                hadError = true
                continue
            }
        }

        let compiledFilter: CompiledFilter
        if let rawFilter = job.filter, !rawFilter.isEmpty {
            do {
                compiledFilter = try FilterParser.parse(rawFilter, config: cfg)
            } catch {
                fputs("ByteHound filter error: \(error.localizedDescription)\n", stderr)
                hadError = true
                continue
            }
        } else {
            compiledFilter = .empty
        }

        let eval = tree.withReadLock {
            FilterEngine.evaluate(filter: compiledFilter, tree: tree, root: DiskTree.rootId, useDiskSize: cfg.useDiskSize)
        }

        for snapOut in job.saveSnapshotPaths {
            do {
                try SnapshotCodec.save(tree: tree, focusNodeId: DiskTree.rootId, evaluation: eval, to: URL(fileURLWithPath: snapOut))
                print("Saved snapshot: \(snapOut)")
            } catch {
                fputs("ByteHound save error: \(error.localizedDescription)\n", stderr)
                hadError = true
            }
        }

        for exp in job.exports {
            guard let profile = cfg.exportProfiles.first(where: { $0.name == exp.profileName }) else {
                fputs("ByteHound error: unknown export profile '\(exp.profileName)'\n", stderr)
                hadError = true
                continue
            }
            let rendered = ExportEngine.render(profile: profile, tree: tree, focusNodeId: DiskTree.rootId, evaluation: eval)
            do {
                try rendered.write(toFile: exp.outputPath, atomically: true, encoding: .utf8)
                print("Exported '\(exp.profileName)' to: \(exp.outputPath)")
            } catch {
                fputs("ByteHound export error: \(error.localizedDescription)\n", stderr)
                hadError = true
            }
        }
    }
    exit(hadError ? 1 : 0)
}

// Launch full native macOS AppKit UI
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
