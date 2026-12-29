import XCTest
import Darwin
import Combine
@testable import AppUninstaller

final class LargeFileScanCoverageTests: XCTestCase {
    private let mib: Int64 = 1_048_576
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LargeFileCoverage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func fixture(_ path: String, bytes: Int64, accessDays: Int = 0, modifiedDays: Int = 0) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([7]).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        let now = Int(Date().timeIntervalSince1970)
        var times = [timeval(tv_sec: now - accessDays * 86_400, tv_usec: 0),
                     timeval(tv_sec: now - modifiedDays * 86_400, tv_usec: 0)]
        XCTAssertEqual(utimes(url.path, &times), 0)
        return url
    }

    @MainActor
    func testOneWalkFindsOldFilesBelowLargeThresholdAndRollsUpSmallFiles() async throws {
        for index in 0..<100 {
            try fixture("Archive/Year/doc-\(index)", bytes: 20 * mib, accessDays: 800, modifiedDays: 800)
        }
        try fixture("Archive/Year/small", bytes: 19, accessDays: 800, modifiedDays: 800)
        try fixture("Archive/changed", bytes: mib, accessDays: 800)
        try fixture("Archive/opened", bytes: mib, modifiedDays: 800)
        try fixture("boundary", bytes: 50 * mib)
        try fixture("Archive/both", bytes: 50 * mib, accessDays: 800, modifiedDays: 800)
        let scanner = LargeFileScanner()
        await scanner.scan(at: root)

        XCTAssertEqual(scanner.foundFiles.count, 102)
        XCTAssertEqual(scanner.foundFiles.filter(\.isOld).count, 101)
        XCTAssertEqual(Set(scanner.foundFiles.filter(\.isLarge).map(\.name)), ["boundary", "both"])
        XCTAssertEqual(scanner.totalSize, 2100 * mib)
        XCTAssertTrue(scanner.selectedFiles.isEmpty)
        let year = try XCTUnwrap(scanner.folders.first { $0.url.lastPathComponent == "Year" })
        XCTAssertEqual(year.fileCount, 101)
        XCTAssertEqual(year.size, 2000 * mib + 19)
        XCTAssertEqual(year.oldSize, 2000 * mib)
        let archive = try XCTUnwrap(scanner.folders.first { $0.url.lastPathComponent == "Archive" })
        XCTAssertEqual(archive.fileCount, 104)
        XCTAssertEqual(archive.size, 2052 * mib + 19)
        XCTAssertEqual(archive.oldCount, 101)
        XCTAssertEqual(scanner.rootSummary?.fileCount, 105)
        XCTAssertEqual(scanner.rootSummary?.size, 2102 * mib + 19)
        XCTAssertFalse(scanner.isPartial)
    }

    @MainActor
    func testCustomThresholdsAndExplicitSkipReasons() async throws {
        try fixture("visible/old", bytes: 12, accessDays: 130, modifiedDays: 130)
        try fixture("visible/.hidden/old", bytes: 120 * mib)
        try fixture("visible/Library/old", bytes: 120 * mib)
        try fixture("visible/Example.app/Contents/binary", bytes: 120 * mib)
        try fixture("exact", bytes: 100 * mib)
        try fixture("too-small", bytes: 100 * mib - 1)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"),
                                                   withDestinationURL: root.appendingPathComponent("visible"))
        let scanner = LargeFileScanner()
        let options = LargeFileScanOptions(minimumSize: 100 * mib, oldDays: 90,
                                           oldMinimumSize: 0, includeHidden: false)
        await scanner.scan(at: root, options: options)
        XCTAssertEqual(scanner.foundFiles.map(\.name), ["exact", "old"])
        XCTAssertEqual(scanner.skippedLinks, 1)
        XCTAssertEqual(scanner.skippedHidden, 1)
        XCTAssertEqual(scanner.skippedPackages, 1)
        XCTAssertEqual(scanner.skippedExcluded, 1)
        XCTAssertNil(FileItem.latestActivity(nil, nil))
        let date = Date(timeIntervalSince1970: 123)
        XCTAssertEqual(FileItem.latestActivity(nil, date), date)
        XCTAssertEqual(FileItem.latestActivity(date, nil), date)

        await scanner.scan(at: root.appendingPathComponent("alias"))
        XCTAssertNotNil(scanner.scanError)
        XCTAssertFalse(scanner.hasCompletedScan)
        XCTAssertTrue(scanner.foundFiles.isEmpty)
        XCTAssertNil(scanner.rootSummary)
    }

    @MainActor
    func testHardLinksCountOncePerSubtreeAndKeepBothPaths() async throws {
        let source = try fixture("group/a/source", bytes: 60 * mib)
        let alias = root.appendingPathComponent("group/b/alias")
        try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: source, to: alias)
        let scanner = LargeFileScanner(deleteFile: { _ in })
        await scanner.scan(at: root)
        let first = try XCTUnwrap(scanner.foundFiles.first)
        XCTAssertTrue(scanner.foundFiles.allSatisfy(\.isHardLink))
        XCTAssertEqual(scanner.foundFiles.count, 2)
        XCTAssertEqual(scanner.totalSize, 120 * mib)
        let bytes = first.allocatedSize ?? first.size
        XCTAssertEqual(scanner.allocatedSize, bytes)
        XCTAssertEqual(scanner.folders.count, 3)
        XCTAssertTrue(scanner.folders.allSatisfy { $0.id.hasPrefix(scanner.rootURL.path + "/") })
        XCTAssertTrue(scanner.folders.allSatisfy { $0.allocatedSize == bytes })
        scanner.selectedFiles = [first.id]
        let result = await scanner.deleteItems(scanner.selectedFiles)
        XCTAssertEqual(result.successCount, 1)
        XCTAssertEqual(scanner.totalSize, 60 * mib)
        XCTAssertEqual(scanner.allocatedSize, bytes)
        XCTAssertEqual(scanner.folders.count, 2)
        XCTAssertEqual(scanner.rootSummary?.size, 60 * mib)
        XCTAssertTrue(scanner.folders.allSatisfy { $0.allocatedSize == bytes && $0.fileCount == 1 })
    }

    @MainActor
    func testChangedReplacedOrIgnoredFilesNeverReachRemoval() async throws {
        let modified = try fixture("modified", bytes: 60 * mib)
        let replaced = try fixture("replaced", bytes: 60 * mib)
        let ignored = try fixture("ignored", bytes: 60 * mib)
        let scanner = LargeFileScanner(deleteFile: { _ in XCTFail("Unreviewed deletion") })
        await scanner.scan(at: root)
        scanner.selectedFiles = Set(scanner.foundFiles.map(\.id))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: modified.path)
        try FileManager.default.moveItem(at: replaced, to: root.appendingPathComponent("original"))
        try fixture("replaced", bytes: 60 * mib)
        ScanResultIgnoreStore.shared.ignore(ignored)
        defer { ScanResultIgnoreStore.shared.restore(ignored) }

        let result = await scanner.deleteItems(scanner.selectedFiles)
        XCTAssertEqual(result.failedCount, 3)
        XCTAssertEqual(scanner.selectedFiles.count, 3)
        XCTAssertEqual(scanner.lastDeletionResult?.failedCount, 3)
        await scanner.scan(at: root)
        XCTAssertEqual(scanner.skippedIgnored, 1)
        XCTAssertFalse(scanner.foundFiles.contains { $0.name == ignored.lastPathComponent })
        XCTAssertTrue(scanner.selectedFiles.isEmpty)
        XCTAssertNil(scanner.lastDeletionResult)
    }

    @MainActor
    func testProgressIsMonotonicAndPublishesOnlyOneResultTable() async throws {
        for index in 0..<48 { try fixture("dir\(index)/sample", bytes: 50 * mib) }
        let scanner = LargeFileScanner()
        var tables: [Int] = []
        var progress: [Int] = []
        let results = scanner.$foundFiles.dropFirst().sink { tables.append($0.count) }
        let updates = scanner.$scanProgress.compactMap { $0 }.sink { progress.append($0.filesProcessed) }
        await scanner.scan(at: root)
        withExtendedLifetime((results, updates)) {
            XCTAssertEqual(tables, [48])
            XCTAssertEqual(progress, progress.sorted())
            XCTAssertEqual(progress.last, scanner.scannedCount)
            XCTAssertEqual(scanner.foundCount, scanner.foundFiles.count)
        }
    }

    @MainActor
    func testStopKeepsPartialResultsAndMissingRootDoesNotLookClean() async throws {
        for index in 0..<20 { try fixture("dir\(index)/sample", bytes: 50 * mib) }
        let scanner = LargeFileScanner()
        let stop = scanner.$scanProgress.compactMap { $0 }.first().sink { _ in scanner.stopScan() }
        await scanner.scan(at: root)
        withExtendedLifetime(stop) {
            XCTAssertTrue(scanner.isStopped)
            XCTAssertTrue(scanner.isPartial)
            XCTAssertFalse(scanner.isScanning)
            XCTAssertFalse(scanner.foundFiles.isEmpty)
        }
        await scanner.scan(at: root.appendingPathComponent("missing"))
        XCTAssertNotNil(scanner.scanError)
        XCTAssertGreaterThan(scanner.inaccessibleCount, 0)
        XCTAssertFalse(scanner.hasCompletedScan)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertFalse(scanner.isStopped)
        XCTAssertTrue(scanner.foundFiles.isEmpty)
    }
}
