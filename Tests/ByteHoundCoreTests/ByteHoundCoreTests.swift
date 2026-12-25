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
}
