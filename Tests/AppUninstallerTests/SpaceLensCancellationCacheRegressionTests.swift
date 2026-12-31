import XCTest
@testable import AppUninstaller

final class SpaceLensCancellationCacheRegressionTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SpaceLensCache-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testReadIssueReasonsDistinguishRestrictionsFromOtherFailures() {
        XCTAssertEqual(SpaceLensReadIssue(path: "/a", code: EPERM).reason, .restricted)
        XCTAssertEqual(SpaceLensReadIssue(path: "/b", code: EACCES).reason, .permissionDenied)
        XCTAssertEqual(SpaceLensReadIssue(path: "/c", code: ENOENT).reason, .other)
        XCTAssertEqual(SpaceLensReadIssue(path: "/d", code: EIO).reason, .other)
    }

    @MainActor func testMissingFolderReportsUnderlyingErrorAndNextScanClearsIt() async {
        let missing = root.appendingPathComponent("missing")
        let scanner = SpaceLensScanner()
        await scanner.scan(targetURL: missing)
        XCTAssertEqual(scanner.inaccessiblePaths, [missing.path])
        XCTAssertEqual(scanner.readIssues.first?.code, ENOENT)

        await scanner.scan(targetURL: root)
        XCTAssertTrue(scanner.readIssues.isEmpty)
    }

    @MainActor func testLazyExpansionReusesInitialDirectorySizeUntilExplicitInvalidation() async throws {
        let folder = root.appendingPathComponent("a/b/c/d")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("data")
        try Data(repeating: 1, count: 4096).write(to: file)
        let scanner = SpaceLensScanner()
        await scanner.scan(targetURL: root)
        let a = try XCTUnwrap(scanner.rootNode?.children.first)
        let b = try XCTUnwrap(a.children.first)
        let c = try XCTUnwrap(b.children.first)
        XCTAssertFalse(c.childrenLoaded)
        let originalSize = c.size
        try Data(repeating: 2, count: 1024 * 1024).write(to: file)
        await scanner.loadChildren(for: c)
        let cachedD = try XCTUnwrap(c.children.first)
        XCTAssertEqual(cachedD.size, originalSize, "Expansion should reuse the initial scan's directory size")
        scanner.invalidateCachedSizes()
        let freshC = FileNode(url: c.url, name: c.name, size: 0, isDirectory: true, childrenLoaded: false)
        await scanner.loadChildren(for: freshC)
        XCTAssertGreaterThan(try XCTUnwrap(freshC.children.first?.size), cachedD.size)
    }

    @MainActor func testCancelledInitialScanNeverPublishesCompletedTree() async throws {
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("file"))
        let scanner = SpaceLensScanner()
        let task = Task { await scanner.scan(targetURL: root) }
        task.cancel()
        await task.value
        XCTAssertNil(scanner.rootNode)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertLessThan(scanner.scanProgress, 1)
    }

    @MainActor func testRootIsBrowsableBeforeMeasurementAndUpdatesInPlace() async throws {
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64 * 1024).write(to: folder.appendingPathComponent("large"))
        try Data([1]).write(to: folder.appendingPathComponent("small"))
        try Data([1]).write(to: root.appendingPathComponent("other"))
        let scanner = SpaceLensScanner()
        var preview: FileNode?
        await scanner.scan(targetURL: root) { snapshot in
            XCTAssertTrue(scanner.isScanning)
            XCTAssertEqual(scanner.scannedItems, 2)
            preview = snapshot.children.first(where: { $0.isDirectory })
            XCTAssertEqual(preview?.sizePending, true)
            XCTAssertEqual(preview?.childrenLoaded, false)
            XCTAssertTrue(preview?.parent === snapshot)
        }
        let node = try XCTUnwrap(preview)
        XCTAssertTrue(scanner.rootNode?.children.first === node)
        XCTAssertFalse(node.sizePending)
        XCTAssertGreaterThan(node.size, 0)
        XCTAssertEqual(node.children.map(\.name), ["large", "small"])
        XCTAssertEqual(node.children.reduce(0) { $0 + $1.size }, node.size)
        XCTAssertEqual(scanner.scannedItems, 4)
        XCTAssertEqual(scanner.totalSize, scanner.rootNode?.children.reduce(0) { $0 + $1.size })
    }

    @MainActor func testStoppingPreviewDiscardsPartialStateAndAllowsRescan() async throws {
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("file"))
        let scanner = SpaceLensScanner()
        await scanner.scan(targetURL: root) { _ in scanner.stopScan() }
        XCTAssertNil(scanner.rootNode)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual(scanner.totalSize, 0)
        XCTAssertEqual(scanner.scannedItems, 0)
        XCTAssertLessThan(scanner.scanProgress, 1)

        await scanner.scan(targetURL: folder)
        XCTAssertEqual(scanner.scannedItems, 1)
        XCTAssertEqual(scanner.rootNode?.children.map(\.name), ["file"])
        XCTAssertGreaterThan(scanner.totalSize, 0)
    }

    @MainActor func testCountsHiddenAndPackageContentsWithoutFollowingLinksOrIgnoredEntries() async throws {
        let bundle = root.appendingPathComponent("Applications/Example.app/Contents")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let file = bundle.appendingPathComponent(".data")
        try Data(repeating: 1, count: 8192).write(to: file)
        let ignored = root.appendingPathComponent(".data")
        try Data(repeating: 2, count: 16384).write(to: ignored)
        ScanResultIgnoreStore.shared.ignore(ignored)
        defer { ScanResultIgnoreStore.shared.restore(ignored) }
        try FileManager.default.createSymbolicLink(at: bundle.appendingPathComponent("loop"), withDestinationURL: root)
        let scanner = SpaceLensScanner()
        await scanner.scan(targetURL: root)
        let expected = try XCTUnwrap(file.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize)
        XCTAssertEqual(scanner.totalSize, Int64(expected))
        XCTAssertEqual(scanner.rootNode?.children.count, 1)
        let package = try XCTUnwrap(scanner.rootNode?.children.first?.children.first)
        XCTAssertEqual(package.name, "Example.app")
        XCTAssertEqual(package.size, Int64(expected))
        XCTAssertFalse(package.sizePending)
        XCTAssertFalse(package.isDirectory)
        XCTAssertTrue(scanner.inaccessiblePaths.isEmpty)
    }

    @MainActor func testWideFolderIsExpandedOnDemandAndSortedUsingCachedSizes() async throws {
        let wide = root.appendingPathComponent("wide")
        try FileManager.default.createDirectory(at: wide, withIntermediateDirectories: true)
        for i in 0..<140 {
            try FileManager.default.createDirectory(at: wide.appendingPathComponent("folder-\(i)"), withIntermediateDirectories: true)
        }
        let item = wide.appendingPathComponent("folder-66/payload")
        try Data(repeating: 1, count: 16384).write(to: item)
        let scanner = SpaceLensScanner()
        await scanner.scan(targetURL: root)
        let node = try XCTUnwrap(scanner.rootNode?.children.first)
        XCTAssertFalse(node.childrenLoaded)
        XCTAssertEqual(node.itemCount, 140)
        try FileManager.default.removeItem(at: item)
        await scanner.loadChildren(for: node)
        XCTAssertEqual(node.children.count, 140)
        XCTAssertEqual(node.children.first?.name, "folder-66")
        XCTAssertEqual(node.children.first?.size, scanner.totalSize)
        XCTAssertFalse(node.children.contains(where: \.sizePending))
    }
}
