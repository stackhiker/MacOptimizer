import XCTest
@testable import AppUninstaller

final class SmartScanPlanTests: XCTestCase {
    @MainActor
    func testRoutineIsFastByDefaultAndIncludesProtection() {
        let service = SmartCleanerService()
        XCTAssertEqual(service.scanPlan, [.systemJunk, .virus, .startupItems, .performanceApps, .appUpdates])
        service.optionalChecks = [.similarPhotos, .duplicates, .largeFiles]
        XCTAssertEqual(service.scanPlan.suffix(3), [.largeFiles, .duplicates, .similarPhotos])
    }

    @MainActor
    func testSkippingDuplicatesContinuesAndStopDoesNot() async {
        let service = SmartCleanerService()
        let steps: [CleanerCategory] = [.systemJunk, .duplicates, .similarPhotos]
        var visited = [CleanerCategory]()
        await service.executeScanPlan(steps, replacingResults: true) { category in
            XCTAssertTrue(service.isScanning)
            XCTAssertNotNil(service.stageStartedAt)
            visited.append(category)
            if category == .duplicates { service.skipDuplicates() }
        }
        XCTAssertEqual(visited, steps)
        XCTAssertEqual(service.skippedCategories, [.duplicates])
        XCTAssertEqual(service.scannedCategories, [.systemJunk, .similarPhotos])
        XCTAssertEqual(Set(service.scanStageDurations.keys), service.scannedCategories)
        XCTAssertFalse(service.scanWasStopped)
        XCTAssertFalse(service.isScanning)
        XCTAssertEqual(service.scanProgress, 1)

        visited = []
        await service.executeScanPlan(steps, replacingResults: true) { category in
            visited.append(category)
            if category == .duplicates { service.stopScanning() }
        }
        XCTAssertEqual(visited, [.systemJunk, .duplicates])
        XCTAssertEqual(service.scannedCategories, [.systemJunk])
        XCTAssertTrue(service.skippedCategories.isEmpty)
        XCTAssertTrue(service.scanWasStopped)
        XCTAssertFalse(service.isScanning)
        XCTAssertLessThan(service.scanProgress, 1)
        service.resetAll()
        XCTAssertFalse(service.scanWasStopped)
        XCTAssertTrue(service.scannedCategories.isEmpty)
        XCTAssertNil(service.scanStartedAt)
    }

    @MainActor
    func testInterruptedJunkNeverEntersCleanup() async {
        let service = SmartCleanerService(cleanupFile: { _, _ in
            XCTFail("Unreviewed partial results must not be cleaned")
            return true
        }, deletionAllowed: { _, _ in true })
        await service.executeScanPlan([.systemJunk, .virus], replacingResults: true) { category in
            XCTAssertEqual(category, .systemJunk)
            service.userCacheFiles = [CleanerFileItem(url: URL(fileURLWithPath: "/tmp/test-item"),
                                                      name: "item", size: 1, groupId: "cache")]
            service.stopScanning()
        }
        XCTAssertFalse(service.hasJunkResults)
        XCTAssertTrue(service.scanWasStopped)
        XCTAssertTrue(service.scannedCategories.isEmpty)
        let result = await service.cleanAll()
        XCTAssertEqual(result.success, 0)
    }

    @MainActor
    func testIndependentComparisonKeepsEarlierResultsAndStartsUnselected() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = SmartCleanerService()
        await service.executeScanPlan([.systemJunk, .virus], replacingResults: true) { _ in }
        service.duplicateScanRoots = [folder]
        for name in ["one", "two"] { try Data(repeating: 9, count: 4096).write(to: folder.appendingPathComponent(name)) }
        await service.scanAdditional(.duplicates)
        XCTAssertTrue(service.duplicateGroups.isEmpty)
        XCTAssertEqual(service.duplicateScanProgress.opens, 0)
        service.duplicateScanMode = .full
        await service.scanDuplicates()
        XCTAssertEqual(service.duplicateGroups.count, 1)
        XCTAssertEqual(service.selectedCount(for: .duplicates), 0)
        XCTAssertEqual(service.duplicateScanProgress.opens, 2)
        XCTAssertEqual(service.scannedCategories, [.systemJunk, .virus, .duplicates])
        XCTAssertEqual(service.scanProgress, 1)
        XCTAssertFalse(service.isScanning)
    }

    @MainActor
    func testHomeRootAndNestedLargeFilesAreSuggestionsAndPhotosUseAllSizes() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        for dir in ["Pictures", "Downloads", "Library"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        for name in ["root.zip", "Downloads/report.apple.zip", "Library/hidden", "ignored"] {
            try Data(repeating: 0, count: 1024).write(to: home.appendingPathComponent(name))
        }
        try Data([3]).write(to: home.appendingPathComponent("Pictures/small.jpg"))
        let ignored = home.appendingPathComponent("ignored")
        ScanResultIgnoreStore.shared.ignore(ignored)
        defer { ScanResultIgnoreStore.shared.restore(ignored) }
        let result = await SmartHomeScan.collect(root: home, minimumSize: 1024, collectPhotos: true,
                                                stopped: { false }, publish: { _ in })
        XCTAssertEqual(Set(result.large.map(\.name)), ["root.zip", "report.apple.zip"])
        XCTAssertTrue(result.large.allSatisfy { !$0.isSelected })
        XCTAssertEqual(result.photos.map(\.url.lastPathComponent), ["small.jpg"])
        XCTAssertEqual(result.inaccessible, 0)
    }

    @MainActor
    func testIgnoredGroupedCacheCannotBeRemovedEvenWhenPreviouslySelected() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = SmartCleanerService(cleanupFile: { _, _ in
            XCTFail("Ignored file reached cleanup")
            return true
        }, deletionAllowed: { _, _ in true })
        let file = CleanerFileItem(url: url, name: "cache", size: 1, groupId: "cache")
        service.appCacheGroups = [AppCacheGroup(appName: "Example", bundleId: nil, icon: .init(), files: [file])]
        ScanResultIgnoreStore.shared.ignore(url)
        defer { ScanResultIgnoreStore.shared.restore(url) }
        let result = await service.cleanAll()
        XCTAssertEqual(result.success, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(service.cleanupFailedCount, 1)
    }
}
