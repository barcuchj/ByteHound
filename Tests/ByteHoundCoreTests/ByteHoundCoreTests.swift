import XCTest
@testable import ByteHoundCore

final class ByteHoundCoreTests: XCTestCase {

    // MARK: - Helper Tree Builder

    private func makeSampleTree() -> (DiskTree, FileNode, FileNode, FileNode, FileNode) {
        let tree = DiskTree(rootPath: "/tmp/testroot", displayName: "TestRoot", isVolumeRoot: true)
        tree.updateVolumeMetrics(total: 100_000_000, available: 40_000_000)

        var videoFile: FileNode!
        var photoFile: FileNode!
        var cacheFile: FileNode!
        var cloudFile: FileNode!

        let now = Date().timeIntervalSince1970

        tree.withWriteLock {
            let media = tree.allocateNode(name: "Media", isDirectory: true, parent: tree.root)
            tree.attachChildUnlocked(media, to: tree.root)

            videoFile = tree.allocateNode(name: "vacation.mp4", isDirectory: false, parent: media)
            videoFile.diskSize = 20_000_000
            videoFile.logicalSize = 20_000_000
            videoFile.modifiedAt = now - 86400 * 3 // 3 days ago
            videoFile.createdAt = now - 86400 * 10
            videoFile.accessedAt = now - 86400 * 2
            tree.attachChildUnlocked(videoFile, to: media)

            photoFile = tree.allocateNode(name: "sunset.jpg", isDirectory: false, parent: media)
            photoFile.diskSize = 5_000_000
            photoFile.logicalSize = 5_000_000
            photoFile.modifiedAt = now - 86400 * 400 // > 1 year ago
            photoFile.createdAt = now - 86400 * 400
            photoFile.accessedAt = now - 86400 * 400
            tree.attachChildUnlocked(photoFile, to: media)

            let nodeMods = tree.allocateNode(name: "node_modules", isDirectory: true, parent: tree.root)
            tree.attachChildUnlocked(nodeMods, to: tree.root)

            cacheFile = tree.allocateNode(name: "bundle.js", isDirectory: false, parent: nodeMods)
            cacheFile.diskSize = 15_000_000
            cacheFile.logicalSize = 15_000_000
            cacheFile.modifiedAt = now - 86400 * 15
            tree.attachChildUnlocked(cacheFile, to: nodeMods)

            cloudFile = tree.allocateNode(name: "huge_cloud.mov", isDirectory: false, parent: media)
            cloudFile.diskSize = 0
            cloudFile.logicalSize = 50_000_000
            cloudFile.attributes.insert(.offline)
            cloudFile.modifiedAt = now - 86400 * 5
            tree.attachChildUnlocked(cloudFile, to: media)
        }

        return (tree, videoFile, photoFile, cacheFile, cloudFile)
    }

    // MARK: - Filter Parser & Engine Tests

    func testFileMaskAndExclusion() throws {
        let (tree, video, photo, _, _) = makeSampleTree()
        let f1 = try FilterParser.parse("*.mp4;*.jpg")
        let eval1 = tree.withReadLock { FilterEngine.evaluate(filter: f1, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(eval1.totalVisibleBytes, video.diskSize + photo.diskSize)

        let f2 = try FilterParser.parse("|*.jpg")
        let eval2 = tree.withReadLock { FilterEngine.evaluate(filter: f2, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(eval2.effectiveSize(for: photo), 0)
        XCTAssertEqual(eval2.effectiveSize(for: video), video.diskSize)
    }

    func testFolderMaskAndBoldHighlighting() throws {
        let (tree, _, _, cacheFile, _) = makeSampleTree()
        let f1 = try FilterParser.parse("\\node_modules")
        let eval1 = tree.withReadLock { FilterEngine.evaluate(filter: f1, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(eval1.totalVisibleBytes, cacheFile.diskSize)
        XCTAssertFalse(eval1.boldFolderIds.isEmpty)

        // Exclude folder with macOS slash alias
        let f2 = try FilterParser.parse("|/node_modules")
        let eval2 = tree.withReadLock { FilterEngine.evaluate(filter: f2, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(eval2.effectiveSize(for: cacheFile), 0)
        XCTAssertEqual(eval2.totalVisibleBytes, 25_000_000)
    }

    func testSizeAndAgeFuzzyDirectives() throws {
        let (tree, video, photo, _, cloudFile) = makeSampleTree()

        // Default disksize > 10mb matches video (20MB) and cacheFile (15MB)
        let f1 = try FilterParser.parse(">10mb")
        let eval1 = tree.withReadLock { FilterEngine.evaluate(filter: f1, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(eval1.totalVisibleBytes, 35_000_000)

        // Logical size > 30mb matches cloudFile (50MB logical, 0 disk)
        let f2 = try FilterParser.parse("logicalsize>30mb")
        let eval2 = tree.withReadLock { FilterEngine.evaluate(filter: f2, root: tree.root, useDiskSize: false) }
        XCTAssertEqual(eval2.effectiveSize(for: cloudFile), 50_000_000)

        // Age > 1 year matches photo (400 days old)
        let f3 = try FilterParser.parse("mod>1year")
        let eval3 = tree.withReadLock { FilterEngine.evaluate(filter: f3, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(eval3.totalVisibleBytes, photo.diskSize)
        XCTAssertEqual(eval3.effectiveSize(for: video), 0)
    }

    func testTagsInheritanceAndAttributesAndClasses() throws {
        let (tree, video, photo, cacheFile, cloudFile) = makeSampleTree()
        tree.setTag(.red, on: video.parent!.id) // tag Media folder red -> children inherit

        let fTag = try FilterParser.parse("|:red")
        let evalTag = tree.withReadLock { FilterEngine.evaluate(filter: fTag, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(evalTag.effectiveSize(for: video), 0)
        XCTAssertEqual(evalTag.effectiveSize(for: photo), 0)
        XCTAssertEqual(evalTag.effectiveSize(for: cacheFile), cacheFile.diskSize)

        let fCloud = try FilterParser.parse(":attr:icloud")
        let evalCloud = tree.withReadLock { FilterEngine.evaluate(filter: fCloud, root: tree.root, useDiskSize: false) }
        XCTAssertEqual(evalCloud.effectiveSize(for: cloudFile), 50_000_000)
        XCTAssertEqual(evalCloud.effectiveSize(for: video), 0)

        let fClass = try FilterParser.parse(":class:Video", config: AppConfig())
        let evalClass = tree.withReadLock { FilterEngine.evaluate(filter: fClass, root: tree.root, useDiskSize: true) }
        XCTAssertEqual(evalClass.totalVisibleBytes, video.diskSize)

        XCTAssertThrowsError(try FilterParser.parse(":class:NonExistentClass", config: AppConfig()))
    }

    // MARK: - Squarified Layout Tests

    func testSquarifiedLayoutWithFreeUnknownAndGrayOut() throws {
        let (tree, _, _, _, _) = makeSampleTree()
        let filter = try FilterParser.parse("*.mp4")
        let eval = tree.withReadLock { FilterEngine.evaluate(filter: filter, root: tree.root, useDiskSize: true) }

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
                focusNode: tree.root,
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
        tree.setTag(.green, on: video.id)

        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_\(UUID().uuidString).bhs")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        try SnapshotCodec.save(tree: tree, to: tmpURL)
        let loaded = try SnapshotCodec.load(from: tmpURL)

        XCTAssertTrue(loaded.isSnapshot)
        XCTAssertEqual(loaded.volumeTotalBytes, 100_000_000)
        XCTAssertEqual(loaded.root.diskSize, tree.root.diskSize)

        let loadedVideo = loaded.findNode(atPath: "/tmp/testroot/Media/vacation.mp4")
        XCTAssertNotNil(loadedVideo)
        XCTAssertEqual(loadedVideo?.tag, .green)
        XCTAssertEqual(loadedVideo?.diskSize, 20_000_000)
    }

    func testExportScriptingEngine() {
        let (tree, _, _, _, _) = makeSampleTree()
        let csvProfile = AppConfig.defaultExportProfiles.first { $0.name == "CSV" }!
        let eval = tree.withReadLock { FilterEngine.evaluate(filter: .empty, root: tree.root, useDiskSize: true) }
        let csv = ExportEngine.render(profile: csvProfile, tree: tree, focusNode: tree.root, evaluation: eval)

        XCTAssertTrue(csv.contains("Type,Path,Name"))
        XCTAssertTrue(csv.contains("vacation.mp4"))
        XCTAssertTrue(csv.contains("bundle.js"))

        let grouped = AppConfig.defaultExportProfiles.first { $0.name == "Grouped by folder" }!
        let txt = ExportEngine.render(profile: grouped, tree: tree, focusNode: tree.root, evaluation: eval)
        XCTAssertTrue(txt.contains("[Media]"))
        XCTAssertTrue(txt.contains("Exported"))
    }

    // MARK: - Real Disk FastScanner Test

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
        XCTAssertEqual(tree.root.logicalSize, UInt64(16_384 + 32_768) + UInt64(tmpDir.path.utf8.count))
        XCTAssertGreaterThanOrEqual(tree.root.diskSize, 16_384 + 32_768)
        XCTAssertNotNil(tree.findNode(atPath: f2.path))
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
