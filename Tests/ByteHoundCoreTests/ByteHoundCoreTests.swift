import XCTest
@testable import ByteHoundCore

final class ByteHoundCoreTests: XCTestCase {

    // MARK: - Helper Tree Builder

    private func makeSampleTree() -> (DiskTree, NodeID, NodeID, NodeID, NodeID) {
        let tree = DiskTree(rootPath: "/tmp/testroot", displayName: "TestRoot", isVolumeRoot: true)
        tree.updateVolumeMetrics(total: 100_000_000, available: 40_000_000)

        var videoId: NodeID = .invalid
        var photoId: NodeID = .invalid
        var cacheId: NodeID = .invalid
        var cloudId: NodeID = .invalid

        let now = Date().timeIntervalSince1970

        tree.withWriteLock {
            let media = tree.allocateNodeUnlocked(name: "Media", isDirectory: true, parent: DiskTree.rootId)
            tree.attachChildUnlocked(media, to: DiskTree.rootId)

            videoId = tree.allocateNodeUnlocked(name: "vacation.mp4", isDirectory: false, parent: media)
            tree.configureNodeUnlocked(
                videoId,
                diskSize: 20_000_000,
                logicalSize: 20_000_000,
                createdAt: now - 86400 * 10,
                modifiedAt: now - 86400 * 3,
                accessedAt: now - 86400 * 2
            )
            tree.attachChildUnlocked(videoId, to: media)

            photoId = tree.allocateNodeUnlocked(name: "sunset.jpg", isDirectory: false, parent: media)
            tree.configureNodeUnlocked(
                photoId,
                diskSize: 5_000_000,
                logicalSize: 5_000_000,
                createdAt: now - 86400 * 400,
                modifiedAt: now - 86400 * 400,
                accessedAt: now - 86400 * 400
            )
            tree.attachChildUnlocked(photoId, to: media)

            let nodeMods = tree.allocateNodeUnlocked(name: "node_modules", isDirectory: true, parent: DiskTree.rootId)
            tree.attachChildUnlocked(nodeMods, to: DiskTree.rootId)

            cacheId = tree.allocateNodeUnlocked(name: "bundle.js", isDirectory: false, parent: nodeMods)
            tree.configureNodeUnlocked(
                cacheId,
                diskSize: 15_000_000,
                logicalSize: 15_000_000,
                modifiedAt: now - 86400 * 15
            )
            tree.attachChildUnlocked(cacheId, to: nodeMods)

            cloudId = tree.allocateNodeUnlocked(name: "huge_cloud.mov", isDirectory: false, parent: media)
            tree.configureNodeUnlocked(
                cloudId,
                diskSize: 0,
                logicalSize: 50_000_000,
                modifiedAt: now - 86400 * 5,
                attributes: [.offline]
            )
            tree.attachChildUnlocked(cloudId, to: media)
        }

        return (tree, videoId, photoId, cacheId, cloudId)
    }

    // MARK: - Flat Arena Memory Layout & Footprint Tests

    func testNodeRecordIsExactCacheLine() {
        XCTAssertEqual(MemoryLayout<NodeRecord>.stride, 64, "NodeRecord must stay packed to 64 bytes (1 cache line)")
        XCTAssertLessThanOrEqual(MemoryLayout<DirMeta>.stride, 24)
    }

    func testFlatArenaMemoryEfficiency() {
        let tree = DiskTree(rootPath: "/tmp/bench", displayName: "Bench", isVolumeRoot: false)
        let count = 100_000

        tree.withWriteLock {
            let folder = tree.allocateNodeUnlocked(name: "Files", isDirectory: true, parent: DiskTree.rootId)
            tree.attachChildUnlocked(folder, to: DiskTree.rootId)
            for i in 0..<count {
                let f = tree.allocateNodeUnlocked(name: "document_\(i).pdf", isDirectory: false, parent: folder)
                tree.configureNodeUnlocked(f, diskSize: 4096, logicalSize: 3500)
                tree.linkChildRawUnlocked(f, to: folder)
            }
            tree.setDirectoryCountsUnlocked(folder, directFiles: count, directFolders: 0)
            tree.propagateSizeDeltaUnlocked(
                from: folder,
                diskDelta: Int64(count) * 4096,
                logicalDelta: Int64(count) * 3500,
                fileCountDelta: count,
                folderCountDelta: 0
            )
        }

        let bytesPerFile = Double(tree.estimatedMemoryBytes) / Double(count)
        // Expected ~80-90 bytes/file (vs ~350-450 bytes/file with Swift class nodes)
        XCTAssertLessThan(bytesPerFile, 110.0, "Flat arena exceeded 110 bytes/file: \(bytesPerFile)")

        // Full reset must reclaim arena cleanly
        tree.withWriteLock {
            tree.clearSubtreeUnlocked(DiskTree.rootId)
        }
        XCTAssertEqual(tree.withReadLock { tree.nodeCountUnlocked() }, 1)
    }

    func testSlotRecyclingAndRemoveNodeConsistency() {
        let (tree, video, photo, cache, _) = makeSampleTree()
        let initialTotal = tree.withReadLock { tree.diskSizeUnlocked(of: DiskTree.rootId) }
        XCTAssertEqual(initialTotal, 40_000_000)

        tree.withWriteLock {
            tree.removeNodeUnlocked(photo)
        }
        XCTAssertFalse(tree.isValid(photo))
        XCTAssertEqual(tree.withReadLock { tree.diskSizeUnlocked(of: DiskTree.rootId) }, 35_000_000)
        XCTAssertEqual(tree.withReadLock { tree.totalFileCountUnlocked(of: DiskTree.rootId) }, 3)

        // Allocating a new node should recycle the deleted slot cleanly
        let reusedId: NodeID = tree.withWriteLock {
            let parent = tree.parentUnlocked(of: video)
            let newId = tree.allocateNodeUnlocked(name: "new_photo.png", isDirectory: false, parent: parent)
            tree.configureNodeUnlocked(newId, diskSize: 2_000_000, logicalSize: 2_000_000)
            tree.attachChildUnlocked(newId, to: parent)
            return newId
        }
        XCTAssertTrue(tree.isValid(reusedId))
        XCTAssertEqual(reusedId, photo) // Recycled exact slot
        XCTAssertEqual(tree.withReadLock { tree.diskSizeUnlocked(of: DiskTree.rootId) }, 37_000_000)
        XCTAssertEqual(tree.withReadLock { tree.diskSizeUnlocked(of: cache) }, 15_000_000)
    }

    // MARK: - Filter Parser & Engine Tests

    func testFileMaskAndExclusion() throws {
        let (tree, video, photo, _, _) = makeSampleTree()
        let videoDisk = tree.withReadLock { tree.diskSizeUnlocked(of: video) }
        let photoDisk = tree.withReadLock { tree.diskSizeUnlocked(of: photo) }

        let f1 = try FilterParser.parse("*.mp4;*.jpg")
        let eval1 = tree.withReadLock { FilterEngine.evaluate(filter: f1, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(eval1.totalVisibleBytes, videoDisk + photoDisk)

        let f2 = try FilterParser.parse("|*.jpg")
        let eval2 = tree.withReadLock { FilterEngine.evaluate(filter: f2, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(tree.withReadLock { eval2.effectiveSize(for: photo, in: tree) }, 0)
        XCTAssertEqual(tree.withReadLock { eval2.effectiveSize(for: video, in: tree) }, videoDisk)
    }

    func testUnicodeCaseInsensitiveNameMatching() throws {
        let tree = DiskTree(rootPath: "/tmp/uni", displayName: "Uni", isVolumeRoot: false)
        tree.withWriteLock {
            let f = tree.allocateNodeUnlocked(name: "Žlutý_Kůň.MP4", isDirectory: false, parent: DiskTree.rootId)
            tree.configureNodeUnlocked(f, diskSize: 10_000, logicalSize: 10_000)
            tree.attachChildUnlocked(f, to: DiskTree.rootId)
        }
        let f1 = try FilterParser.parse("*kůň*.mp4")
        let eval = tree.withReadLock { FilterEngine.evaluate(filter: f1, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(eval.totalVisibleBytes, 10_000)
    }

    func testFolderMaskAndBoldHighlighting() throws {
        let (tree, _, _, cacheFile, _) = makeSampleTree()
        let cacheDisk = tree.withReadLock { tree.diskSizeUnlocked(of: cacheFile) }

        let f1 = try FilterParser.parse("\\node_modules")
        let eval1 = tree.withReadLock { FilterEngine.evaluate(filter: f1, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(eval1.totalVisibleBytes, cacheDisk)
        XCTAssertFalse(eval1.boldFolderIds.isEmpty)

        let f2 = try FilterParser.parse("|/node_modules")
        let eval2 = tree.withReadLock { FilterEngine.evaluate(filter: f2, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(tree.withReadLock { eval2.effectiveSize(for: cacheFile, in: tree) }, 0)
        XCTAssertEqual(eval2.totalVisibleBytes, 25_000_000)
    }

    func testSizeAndAgeFuzzyDirectives() throws {
        let (tree, video, photo, _, cloudFile) = makeSampleTree()
        let photoDisk = tree.withReadLock { tree.diskSizeUnlocked(of: photo) }

        let f1 = try FilterParser.parse(">10mb")
        let eval1 = tree.withReadLock { FilterEngine.evaluate(filter: f1, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(eval1.totalVisibleBytes, 35_000_000)

        let f2 = try FilterParser.parse("logicalsize>30mb")
        let eval2 = tree.withReadLock { FilterEngine.evaluate(filter: f2, tree: tree, root: DiskTree.rootId, useDiskSize: false) }
        XCTAssertEqual(tree.withReadLock { eval2.effectiveSize(for: cloudFile, in: tree) }, 50_000_000)

        let f3 = try FilterParser.parse("mod>1year")
        let eval3 = tree.withReadLock { FilterEngine.evaluate(filter: f3, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(eval3.totalVisibleBytes, photoDisk)
        XCTAssertEqual(tree.withReadLock { eval3.effectiveSize(for: video, in: tree) }, 0)
    }

    func testTagsInheritanceAndAttributesAndClasses() throws {
        let (tree, video, photo, cacheFile, cloudFile) = makeSampleTree()
        let mediaId = tree.withReadLock { tree.parentUnlocked(of: video) }
        let videoDisk = tree.withReadLock { tree.diskSizeUnlocked(of: video) }
        let cacheDisk = tree.withReadLock { tree.diskSizeUnlocked(of: cacheFile) }

        tree.setTag(.red, on: mediaId) // tag Media folder red -> children inherit

        let fTag = try FilterParser.parse("|:red")
        let evalTag = tree.withReadLock { FilterEngine.evaluate(filter: fTag, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(tree.withReadLock { evalTag.effectiveSize(for: video, in: tree) }, 0)
        XCTAssertEqual(tree.withReadLock { evalTag.effectiveSize(for: photo, in: tree) }, 0)
        XCTAssertEqual(tree.withReadLock { evalTag.effectiveSize(for: cacheFile, in: tree) }, cacheDisk)

        let fCloud = try FilterParser.parse(":attr:icloud")
        let evalCloud = tree.withReadLock { FilterEngine.evaluate(filter: fCloud, tree: tree, root: DiskTree.rootId, useDiskSize: false) }
        XCTAssertEqual(tree.withReadLock { evalCloud.effectiveSize(for: cloudFile, in: tree) }, 50_000_000)
        XCTAssertEqual(tree.withReadLock { evalCloud.effectiveSize(for: video, in: tree) }, 0)

        let fClass = try FilterParser.parse(":class:Video", config: AppConfig())
        let evalClass = tree.withReadLock { FilterEngine.evaluate(filter: fClass, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        XCTAssertEqual(evalClass.totalVisibleBytes, videoDisk)

        XCTAssertThrowsError(try FilterParser.parse(":class:NonExistentClass", config: AppConfig()))
    }

    // MARK: - Squarified Layout Tests

    func testSquarifiedLayoutWithFreeUnknownAndGrayOut() throws {
        let (tree, _, _, _, _) = makeSampleTree()
        let filter = try FilterParser.parse("*.mp4")
        let eval = tree.withReadLock { FilterEngine.evaluate(filter: filter, tree: tree, root: DiskTree.rootId, useDiskSize: true) }

        let opts = SquarifiedLayout.Options(
            maxDetailDepth: 3,
            minElementSizePx: 8,
            showFreeSpace: true,
            showUnknownSpace: true,
            filterGrayOut: true
        )
        let rects = tree.withReadLock {
            SquarifiedLayout.compute(
                tree: tree,
                focusNodeId: DiskTree.rootId,
                bounds: CGRect(x: 0, y: 0, width: 1000, height: 700),
                evaluation: eval,
                options: opts
            )
        }

        XCTAssertTrue(rects.contains { $0.kind == .drive })
        XCTAssertTrue(rects.contains { $0.kind == .freeSpace })
        XCTAssertTrue(rects.contains { $0.kind == .unknownSpace })
        XCTAssertTrue(rects.contains { $0.name == "vacation.mp4" && !$0.isGrayedOut })
        XCTAssertTrue(rects.contains { $0.name == "bundle.js" && $0.isGrayedOut })
    }

    // MARK: - Snapshot & Export Tests

    func testSnapshotRoundTrip() throws {
        let (tree, video, _, _, _) = makeSampleTree()
        tree.setTag(.green, on: video)

        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_\(UUID().uuidString).bhs")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        try SnapshotCodec.save(tree: tree, to: tmpURL)
        let loaded = try SnapshotCodec.load(from: tmpURL)

        XCTAssertTrue(loaded.isSnapshot)
        XCTAssertEqual(loaded.volumeTotalBytes, 100_000_000)
        XCTAssertEqual(
            loaded.withReadLock { loaded.diskSizeUnlocked(of: DiskTree.rootId) },
            tree.withReadLock { tree.diskSizeUnlocked(of: DiskTree.rootId) }
        )

        let loadedVideoId = loaded.findNodeId(atPath: "/tmp/testroot/Media/vacation.mp4")
        XCTAssertNotNil(loadedVideoId)
        if let vid = loadedVideoId {
            loaded.withReadLock {
                XCTAssertEqual(loaded.tagUnlocked(of: vid), .green)
                XCTAssertEqual(loaded.diskSizeUnlocked(of: vid), 20_000_000)
            }
        }
    }

    func testExportScriptingEngine() {
        let (tree, _, _, _, _) = makeSampleTree()
        let csvProfile = AppConfig.defaultExportProfiles.first { $0.name == "CSV" }!
        let eval = tree.withReadLock { FilterEngine.evaluate(filter: .empty, tree: tree, root: DiskTree.rootId, useDiskSize: true) }
        let csv = ExportEngine.render(profile: csvProfile, tree: tree, focusNodeId: DiskTree.rootId, evaluation: eval)

        XCTAssertTrue(csv.contains("Type,Path,Name"))
        XCTAssertTrue(csv.contains("vacation.mp4"))
        XCTAssertTrue(csv.contains("bundle.js"))

        let grouped = AppConfig.defaultExportProfiles.first { $0.name == "Grouped by folder" }!
        let txt = ExportEngine.render(profile: grouped, tree: tree, focusNodeId: DiskTree.rootId, evaluation: eval)
        XCTAssertTrue(txt.contains("[Media]"))
        XCTAssertTrue(txt.contains("Exported"))
    }

    // MARK: - Real Disk FastScanner & FSEvents Pause/Resume Tests

    func testFastScannerOnTempDirectory() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bh_scan_\(UUID().uuidString)")
        let subDir = tmpDir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let data1 = Data(repeating: 0x41, count: 16_384)
        let data2 = Data(repeating: 0x42, count: 32_768)
        let f1 = tmpDir.appendingPathComponent("alpha.bin")
        let f2 = subDir.appendingPathComponent("beta.bin")
        try data1.write(to: f1)
        try data2.write(to: f2)

        // Create a symlink cycle to ensure scanner never loops!
        try FileManager.default.createSymbolicLink(
            at: subDir.appendingPathComponent("loop_link"),
            withDestinationURL: tmpDir
        )

        let tree = DiskTree(rootPath: tmpDir.path, isVolumeRoot: false)
        let exp = expectation(description: "scan completes")
        let scanner = FastScanner(tree: tree, onComplete: { _ in exp.fulfill() })
        scanner.startMasterScan()
        wait(for: [exp], timeout: 5.0)

        XCTAssertEqual(tree.scanState, .completed)
        let rootLogical = tree.withReadLock { tree.logicalSizeUnlocked(of: DiskTree.rootId) }
        let rootDisk = tree.withReadLock { tree.diskSizeUnlocked(of: DiskTree.rootId) }
        XCTAssertEqual(rootLogical, UInt64(16_384 + 32_768) + UInt64(tmpDir.path.utf8.count))
        XCTAssertGreaterThanOrEqual(rootDisk, 16_384 + 32_768)
        XCTAssertNotNil(tree.findNodeId(atPath: f2.path))
    }

    func testFSEventsPauseAndResumeCatchesUpMissedChanges() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bh_fse_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let tree = DiskTree(rootPath: tmpDir.path, isVolumeRoot: false)
        let scanDone = expectation(description: "initial scan")
        let baselineId = FSEventsMonitor.currentEventId()
        let scanner = FastScanner(tree: tree, onComplete: { _ in scanDone.fulfill() })
        scanner.startMasterScan()
        wait(for: [scanDone], timeout: 5.0)

        let caughtUp = expectation(description: "FSEvents catches up file created while paused")
        caughtUp.assertForOverFulfill = false
        let newFile = tmpDir.appendingPathComponent("created_while_paused.dat")

        let monitor = FSEventsMonitor(
            tree: tree,
            shouldBlink: { false },
            onUpdate: {
                if tree.findNodeId(atPath: newFile.path) != nil {
                    caughtUp.fulfill()
                }
            }
        )
        monitor.start(since: baselineId)
        monitor.pause()
        XCTAssertFalse(monitor.isRunning)
        XCTAssertTrue(monitor.isPaused)

        // Write a file from an external process while FSEventsMonitor is completely paused
        // (FSEventsMonitor intentionally sets IgnoreSelf, so external process simulates real disk activity)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", "open(\(String(reflecting: newFile.path)), 'wb').write(b'z' * 8192)"]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        // Resume and verify the missed change is caught up from the saved FSEvents cursor
        monitor.resume()
        XCTAssertTrue(monitor.isRunning)
        wait(for: [caughtUp], timeout: 6.0)
        monitor.stop()

        let foundId = tree.findNodeId(atPath: newFile.path)
        XCTAssertNotNil(foundId)
        if let fid = foundId {
            XCTAssertEqual(tree.withReadLock { tree.logicalSizeUnlocked(of: fid) }, 8192)
        }
    }

    // MARK: - CLI & Localization Tests

    func testCLIParser() {
        let plan = CLIParser.parse(arguments: [
            "ByteHound",
            "scan", "/Users/test;/tmp",
            "filter", "*.mp4;>100mb",
            "export", "CSV", "/tmp/out.csv",
            "save", "/tmp/out.bhs",
            "autoclose"
        ])
        XCTAssertFalse(plan.showHelp)
        XCTAssertTrue(plan.autoClose)
        XCTAssertEqual(plan.jobs.count, 2)
        XCTAssertEqual(plan.jobs[0].filter, "*.mp4;>100mb")
        XCTAssertEqual(plan.jobs[1].exports.first?.profileName, "CSV")
        XCTAssertEqual(plan.jobs[0].saveSnapshotPaths, ["/tmp/out.bhs"])
    }

    func testLocalizationSwitching() {
        L10n.currentLanguage = .english
        XCTAssertEqual(L10n.tr("status.free_space"), "Free Space")
        L10n.currentLanguage = .czech
        XCTAssertEqual(L10n.tr("status.free_space"), "Volné místo")
        L10n.currentLanguage = .system
    }

    func testKnownPathAdvisorAndPrivacySanitization() {
        let chromePath = "/private/var/folders/5r/9_dpm4gn5k9fd1qbjmtszr0h0000gp/X/com.google.Chrome.code_sign_clone"
        let advice = KnownPathAdvisor.advice(forPath: chromePath)
        XCTAssertNotNil(advice)
        XCTAssertEqual(advice?.safety, .safeToClean)

        let q1 = KnownPathAdvisor.sanitizedQuery(forPath: chromePath, name: "com.google.Chrome.code_sign_clone")
        XCTAssertFalse(q1.contains("9_dpm4gn5k9fd1qbjmtszr0h0000gp"))
        XCTAssertTrue(q1.contains("com.google.Chrome.code_sign_clone"))
        XCTAssertTrue(q1.contains("safe to delete"))

        let userPath = "/Users/Joe/Library/Caches/SomeApp"
        let q2 = KnownPathAdvisor.sanitizedQuery(forPath: userPath, name: "SomeApp")
        XCTAssertFalse(q2.contains("Joe"))
        XCTAssertTrue(q2.contains("~/Library/Caches/SomeApp"))

        XCTAssertNotNil(KnownPathAdvisor.googleSearchURL(forPath: chromePath, name: "com.google.Chrome.code_sign_clone"))
    }

    func testExpandedKnownPathAdvisorAndCleanupCommands() {
        // Unknown Space -> tmutil local APFS snapshots
        let unknown = KnownPathAdvisor.adviceForUnknownSpace()
        XCTAssertTrue(unknown.cleanupCommands.contains { $0.command == "tmutil listlocalsnapshots /" && $0.isReadOnly })
        XCTAssertTrue(unknown.cleanupCommands.contains { $0.command.contains("thinlocalsnapshots") && $0.requiresSudo })
        XCTAssertEqual(unknown.systemSettingsURL, KnownPathAdvisor.storageSettingsURL)

        // CoreSimulator Siri Cryptex path -> xcrun simctl commands
        let simPath = "/Users/Joe/Library/Developer/CoreSimulator/Devices/UUID/data/private/var/MobileAsset/UC_SIRI_ASR.dmg"
        let simAdvice = KnownPathAdvisor.advice(forPath: simPath)
        XCTAssertEqual(simAdvice?.safety, .safeToClean)
        XCTAssertTrue(simAdvice?.cleanupCommands.contains { $0.command == "xcrun simctl delete unavailable" } ?? false)

        // Codex tmp & worktrees
        let codexTmp = KnownPathAdvisor.advice(forPath: "/Users/Joe/.codex/tmp/foo")
        XCTAssertEqual(codexTmp?.safety, .safeToClean)
        XCTAssertFalse(codexTmp?.cleanupCommands.isEmpty ?? true)

        let codexWorktrees = KnownPathAdvisor.advice(forPath: "/Users/Joe/.codex/worktrees/abc")
        XCTAssertEqual(codexWorktrees?.safety, .reviewFirst)
        XCTAssertFalse(codexWorktrees?.cleanupCommands.isEmpty ?? true)

        // Antigravity cache & brain
        XCTAssertEqual(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Application Support/Antigravity/Code Cache")?.safety, .safeToClean)
        XCTAssertEqual(KnownPathAdvisor.advice(forPath: "/Users/Joe/.gemini/antigravity/brain")?.safety, .reviewFirst)

        // Cursor state.vscdb vs snapshots
        XCTAssertEqual(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Application Support/Cursor/User/globalStorage/state.vscdb")?.safety, .reviewFirst)
        XCTAssertEqual(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Application Support/Cursor/snapshots")?.safety, .safeToClean)

        // Ollama, Hugging Face, Homebrew, Docker, uv, mediaanalysisd, Messages
        XCTAssertTrue(KnownPathAdvisor.advice(forPath: "/Users/Joe/.ollama/models")?.cleanupCommands.contains { $0.command == "ollama list" } ?? false)
        XCTAssertTrue(KnownPathAdvisor.advice(forPath: "/Users/Joe/.cache/huggingface/hub")?.cleanupCommands.contains { $0.command == "huggingface-cli delete-cache" } ?? false)
        XCTAssertTrue(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Caches/Homebrew")?.cleanupCommands.contains { $0.command == "brew cleanup --prune=all" } ?? false)
        XCTAssertTrue(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Containers/com.docker.docker/Data/vms/0/Docker.raw")?.cleanupCommands.contains { $0.command == "docker system prune" } ?? false)
        XCTAssertTrue(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Caches/uv")?.cleanupCommands.contains { $0.command == "uv cache clean" } ?? false)
        XCTAssertEqual(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches")?.safety, .safeToClean)
        XCTAssertEqual(KnownPathAdvisor.advice(forPath: "/Users/Joe/Library/Messages/Attachments")?.systemSettingsURL, KnownPathAdvisor.storageSettingsURL)
    }

    // MARK: - Duplicate Finder, :dup Filter, Smart Select & APFS Clone Tests

    func testDuplicateFinderFilesHardlinksAndFolders() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bh_dup_\(UUID().uuidString)")
        let dirA = tmpDir.appendingPathComponent("dirA")
        let dirB = tmpDir.appendingPathComponent("dirB")
        let backup1Sub = tmpDir.appendingPathComponent("backup1/sub")
        let backup2Sub = tmpDir.appendingPathComponent("backup2/sub")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup1Sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup2Sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 64 KB identical payload (> 48 KB threshold so Phase 2 partial + Phase 3 full SHA-256 both run)
        var payload = Data(count: 65_536)
        for i in 0..<payload.count { payload[i] = UInt8(i & 0xFF) }

        // Same size, differs only in a middle byte outside head/tail
        var differentPayload = payload
        differentPayload[25_000] ^= 0xFF

        let fileA = dirA.appendingPathComponent("movie.bin")
        let fileB = dirB.appendingPathComponent("movie_copy.bin")
        let fileDiff = dirA.appendingPathComponent("different.bin")
        let fileHardlink = dirA.appendingPathComponent("movie_hardlink.bin")

        try payload.write(to: fileA)
        try payload.write(to: fileB)
        try differentPayload.write(to: fileDiff)
        try FileManager.default.linkItem(at: fileA, to: fileHardlink)

        // Identical nested folder pair: backup1/ and backup2/
        let nestedPayload = Data(repeating: 0x55, count: 16_384)
        try Data("hello".utf8).write(to: tmpDir.appendingPathComponent("backup1/note.txt"))
        try Data("hello".utf8).write(to: tmpDir.appendingPathComponent("backup2/note.txt"))
        try nestedPayload.write(to: backup1Sub.appendingPathComponent("photo.jpg"))
        try nestedPayload.write(to: backup2Sub.appendingPathComponent("photo.jpg"))

        let tree = DiskTree(rootPath: tmpDir.path, isVolumeRoot: false)
        let exp = expectation(description: "scan for duplicates")
        let scanner = FastScanner(tree: tree, onComplete: { _ in exp.fulfill() })
        scanner.startMasterScan()
        wait(for: [exp], timeout: 5.0)

        let finder = DuplicateFinder()
        let opts = DuplicateScanOptions(
            minFileSizeBytes: 1024,
            skipCloudOffline: true,
            skipHardlinks: true,
            skipAPFSClones: true,
            detectDuplicateFolders: true,
            respectActiveFilter: false
        )
        let res = finder.scan(tree: tree, focusNodeId: DiskTree.rootId, options: opts)

        // Should find 2 file groups: 64 KB movie.bin pair + 16 KB photo.jpg pair (and NOT different.bin or hardlink)
        XCTAssertEqual(res.fileGroups.count, 2)
        XCTAssertEqual(res.skippedHardlinkCount, 1)
        XCTAssertEqual(res.fileGroups[0].fileSize, 65_536)
        XCTAssertEqual(res.fileGroups[0].items.count, 2)
        XCTAssertEqual(res.fileGroups[0].reclaimableBytes, 65_536)

        // Should find top-level backup1/backup2 folder group, pruning nested sub/ child group
        XCTAssertEqual(res.folderGroups.count, 1)
        XCTAssertEqual(res.folderGroups[0].items.count, 2)
        XCTAssertEqual(res.folderGroups[0].fileCount, 2)

        // Verify :dup and |:dup filter integration
        let dupFilter = try FilterParser.parse(":dup")
        let evalDup = tree.withReadLock {
            FilterEngine.evaluate(
                filter: dupFilter,
                tree: tree,
                root: DiskTree.rootId,
                useDiskSize: false,
                duplicateNodeIds: res.duplicateNodeIds
            )
        }
        XCTAssertEqual(evalDup.totalVisibleBytes, 65_536 * 2 + 16_384 * 2)

        let notDupFilter = try FilterParser.parse("|:dup")
        let evalNotDup = tree.withReadLock {
            FilterEngine.evaluate(
                filter: notDupFilter,
                tree: tree,
                root: DiskTree.rootId,
                useDiskSize: false,
                duplicateNodeIds: res.duplicateNodeIds
            )
        }
        let diffId = tree.findNodeId(atPath: fileDiff.path)!
        XCTAssertEqual(tree.withReadLock { evalNotDup.effectiveSize(for: diffId, in: tree) }, 65_536)
    }

    func testSmartSelectAndSafetyGuards() {
        let g = DuplicateGroup(
            sha256: "abc",
            fileSize: 10_000,
            items: [
                DuplicateFileItem(nodeId: 1, path: "/Users/me/Downloads/file.zip", name: "file.zip", parentPath: "/Users/me/Downloads", logicalSize: 10_000, diskSize: 10_000, modifiedAt: 200, inode: 1, deviceId: 1),
                DuplicateFileItem(nodeId: 2, path: "/Users/me/Archive/file.zip", name: "file.zip", parentPath: "/Users/me/Archive", logicalSize: 10_000, diskSize: 10_000, modifiedAt: 100, inode: 2, deviceId: 1)
            ]
        )

        // Keep oldest -> selects Downloads (newer)
        let selOldest = DuplicateSmartSelector.selectFiles(in: [g], rule: .keepOldest)
        XCTAssertEqual(selOldest, ["/Users/me/Downloads/file.zip"])

        // Keep newest -> selects Archive (older)
        let selNewest = DuplicateSmartSelector.selectFiles(in: [g], rule: .keepNewest)
        XCTAssertEqual(selNewest, ["/Users/me/Archive/file.zip"])

        // Prefer outside Downloads -> selects Downloads
        let selOutside = DuplicateSmartSelector.selectFiles(in: [g], rule: .preferOutsideDownloads)
        XCTAssertEqual(selOutside, ["/Users/me/Downloads/file.zip"])

        // Safety invariant: cannot select the last remaining unselected item in a group
        XCTAssertFalse(DuplicateSmartSelector.canSelect(path: "/Users/me/Archive/file.zip", in: g, currentSelection: selOldest))

        // Action safety guard: refuses to delete all copies of a group
        let tree = DiskTree(rootPath: "/tmp", isVolumeRoot: false)
        let refused = DuplicateActions.moveSelectedFilesToTrash(
            groups: [g],
            selectedPaths: ["/Users/me/Downloads/file.zip", "/Users/me/Archive/file.zip"],
            tree: tree
        )
        XCTAssertTrue(refused.succeededPaths.isEmpty)
        XCTAssertEqual(refused.failures.count, 2)
    }

    func testAPFSCloneDeduplicationAndDetection() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bh_apfs_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Only run APFS clone test when temp dir resides on APFS
        guard DuplicateActions.isAPFSVolume(atPath: tmpDir.path) else { return }

        let payload = Data((0..<65_536).map { UInt8(($0 * 7) & 0xFF) })
        let keepURL = tmpDir.appendingPathComponent("original.bin")
        let dupURL = tmpDir.appendingPathComponent("redundant.bin")
        try payload.write(to: keepURL)
        try payload.write(to: dupURL)

        let tree = DiskTree(rootPath: tmpDir.path, isVolumeRoot: false)
        let exp = expectation(description: "scan apfs dir")
        let scanner = FastScanner(tree: tree, onComplete: { _ in exp.fulfill() })
        scanner.startMasterScan()
        wait(for: [exp], timeout: 5.0)

        let finder = DuplicateFinder()
        let opts = DuplicateScanOptions(minFileSizeBytes: 1024, detectDuplicateFolders: false, respectActiveFilter: false)
        let before = finder.scan(tree: tree, focusNodeId: DiskTree.rootId, options: opts)
        XCTAssertEqual(before.fileGroups.count, 1)

        // Deduplicate redundant.bin into an APFS CoW clone of original.bin
        let actionRes = DuplicateActions.deduplicateWithAPFSClones(
            groups: before.fileGroups,
            selectedPaths: [dupURL.path],
            tree: tree
        )
        XCTAssertEqual(actionRes.succeededPaths, [dupURL.path])
        XCTAssertTrue(actionRes.failures.isEmpty)

        // Both files must still exist with byte-for-byte identical contents!
        XCTAssertEqual(try Data(contentsOf: keepURL), payload)
        XCTAssertEqual(try Data(contentsOf: dupURL), payload)

        // Re-scanning with skipAPFSClones=true should now detect the shared physical extent and report 0 reclaimable groups!
        let after = finder.scan(tree: tree, focusNodeId: DiskTree.rootId, options: opts)
        XCTAssertEqual(after.fileGroups.count, 0)
        XCTAssertEqual(after.skippedAPFSCloneCount, 1)
    }

    func testStreamingDuplicatesAndStructuralFolderPreFilter() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bh_stream_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Folder A and Folder B are genuine duplicates (identical structure + bytes)
        let dirA = tmpDir.appendingPathComponent("dirA")
        let dirB = tmpDir.appendingPathComponent("dirB")
        // Folder C has the EXACT same (totalSize, fileCount, folderCount) as A/B,
        // but a different filename inside -> should be rejected in RAM by structural pre-filter!
        let dirC = tmpDir.appendingPathComponent("dirC")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)

        let bigPayload = Data((0..<80_000).map { UInt8(($0 * 13) & 0xFF) })
        let tinyPayload = Data("small-metadata-file".utf8)

        try bigPayload.write(to: dirA.appendingPathComponent("big.bin"))
        try tinyPayload.write(to: dirA.appendingPathComponent("meta.txt"))

        try bigPayload.write(to: dirB.appendingPathComponent("big.bin"))
        try tinyPayload.write(to: dirB.appendingPathComponent("meta.txt"))

        try bigPayload.write(to: dirC.appendingPathComponent("big.bin"))
        try tinyPayload.write(to: dirC.appendingPathComponent("different_name.txt"))

        let tree = DiskTree(rootPath: tmpDir.path, isVolumeRoot: false)
        let exp = expectation(description: "scan streaming dir")
        let scanner = FastScanner(tree: tree, onComplete: { _ in exp.fulfill() })
        scanner.startMasterScan()
        wait(for: [exp], timeout: 5.0)

        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var partialCount = 0
            var sawFilesBeforeFolders = false
        }
        let collector = Collector()

        let finder = DuplicateFinder()
        let opts = DuplicateScanOptions(minFileSizeBytes: 1024, detectDuplicateFolders: true, respectActiveFilter: false)
        let result = finder.scan(
            tree: tree,
            focusNodeId: DiskTree.rootId,
            options: opts,
            onPartialResult: { partial in
                collector.lock.withLock {
                    collector.partialCount += 1
                    if !partial.fileGroups.isEmpty && partial.folderGroups.isEmpty {
                        collector.sawFilesBeforeFolders = true
                    }
                }
            }
        )

        XCTAssertGreaterThanOrEqual(collector.partialCount, 1)
        XCTAssertTrue(collector.sawFilesBeforeFolders)
        // big.bin is duplicated across all 3 folders
        XCTAssertEqual(result.fileGroups.count, 1)
        XCTAssertEqual(result.fileGroups.first?.items.count, 3)
        // Only dirA and dirB match structurally + cryptographically; dirC is excluded
        XCTAssertEqual(result.folderGroups.count, 1)
        XCTAssertEqual(result.folderGroups.first?.items.count, 2)

        // Calling skipFolders() when Phase 4 begins keeps all fileGroups and returns 0 folderGroups
        let finder2 = DuplicateFinder()
        let skippedResult = finder2.scan(
            tree: tree,
            focusNodeId: DiskTree.rootId,
            options: opts,
            onProgress: { prog in
                if prog.phase == .folders {
                    finder2.skipFolders()
                }
            }
        )
        XCTAssertEqual(skippedResult.fileGroups.count, 1)
        XCTAssertEqual(skippedResult.folderGroups.count, 0)
    }

    func testCleanupAnalyzerEstimatesAndGrayedOutRules() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bh_cleanup_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Create realistic matched directories: .codex/tmp (safe, 100 KB), Xcode/DerivedData (safe, 50 KB), .ollama (review, 200 KB)
        let codexTmp = tmpDir.appendingPathComponent(".codex/tmp/nested_run")
        let derived = tmpDir.appendingPathComponent("Library/Developer/Xcode/DerivedData/MyApp")
        let ollama = tmpDir.appendingPathComponent(".ollama/models")
        try FileManager.default.createDirectory(at: codexTmp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ollama, withIntermediateDirectories: true)

        try Data(repeating: 0x11, count: 100_000).write(to: codexTmp.appendingPathComponent("blob.bin"))
        try Data(repeating: 0x22, count: 50_000).write(to: derived.appendingPathComponent("index.dat"))
        try Data(repeating: 0x33, count: 200_000).write(to: ollama.appendingPathComponent("weights.gguf"))

        let tree = DiskTree(rootPath: tmpDir.path, isVolumeRoot: true)
        let exp = expectation(description: "scan cleanup dir")
        let scanner = FastScanner(tree: tree, onComplete: { _ in exp.fulfill() })
        scanner.startMasterScan()
        wait(for: [exp], timeout: 5.0)

        let analysis = CleanupAnalyzer.analyze(tree: tree, focusNodeId: DiskTree.rootId, useDiskSize: false)

        // Actionable items must include ollama (200 KB), codex_tmp (100 KB), xcode_deriveddata (50 KB)
        let activeIds = Set(analysis.actionableItems.map(\.id))
        XCTAssertTrue(activeIds.contains("ollama_models"))
        XCTAssertTrue(activeIds.contains("codex_tmp"))
        XCTAssertTrue(activeIds.contains("xcode_deriveddata"))

        // Safe total should be exact (100_000 + 50_000 = 150_000) with zero double-counting
        XCTAssertEqual(analysis.safeReclaimableBytes, 150_000)
        // Review total includes ollama (200_000) + any live volume unknownSpaceBytes
        XCTAssertGreaterThanOrEqual(analysis.reviewReclaimableBytes, 200_000)

        // Unmatched rules (e.g. gradle_cache, docker, homebrew) must appear in inactiveItems with 0 B so UI can gray them out!
        let inactiveIds = Set(analysis.inactiveItems.map(\.id))
        XCTAssertTrue(inactiveIds.contains("gradle_cache"))
        XCTAssertTrue(inactiveIds.contains("docker"))
        XCTAssertTrue(inactiveIds.contains("homebrew"))
        XCTAssertTrue(analysis.inactiveItems.allSatisfy { $0.estimatedBytes == 0 })

        // Deleting .codex/tmp contents externally + calling reconcileMatchedSubtrees must immediately update tree & estimates!
        try FileManager.default.removeItem(at: codexTmp.appendingPathComponent("blob.bin"))
        let codexIds = analysis.actionableItems.first(where: { $0.id == "codex_tmp" })?.matchedPaths.map(\.nodeId) ?? []
        let changed = CleanupAnalyzer.reconcileMatchedSubtrees(codexIds, in: tree)
        XCTAssertTrue(changed)
        let after = CleanupAnalyzer.analyze(tree: tree, focusNodeId: DiskTree.rootId, useDiskSize: false)
        XCTAssertEqual(after.safeReclaimableBytes, 50_000)
    }
}
