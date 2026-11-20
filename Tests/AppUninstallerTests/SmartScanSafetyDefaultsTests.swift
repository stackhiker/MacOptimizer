import AppKit
import CryptoKit
import XCTest
@testable import AppUninstaller

final class SmartScanSafetyDefaultsTests: XCTestCase {
    func testDuplicateAndSimilarGroupsAlwaysStartDeselected() {
        let first = CleanerFileItem(
            url: URL(fileURLWithPath: "/tmp/original.dat"),
            name: "original.dat",
            size: 42,
            groupId: "digest"
        )
        let second = CleanerFileItem(
            url: URL(fileURLWithPath: "/tmp/copy.dat"),
            name: "copy.dat",
            size: 42,
            groupId: "digest"
        )

        let group = DuplicateGroup(hash: "digest", files: [first, second])

        XCTAssertTrue(group.files.allSatisfy { !$0.isSelected })
    }

    func testStartupAndPerformanceRecommendationsStartDeselected() {
        let startup = LaunchItem(url: URL(fileURLWithPath: "/tmp/com.example.agent.plist"))
        let performance = PerformanceAppItem(
            name: "Example",
            icon: NSImage(size: NSSize(width: 1, height: 1)),
            memoryUsage: 2 * 1024 * 1024 * 1024,
            bundleId: "com.example.app",
            runningApp: nil
        )

        XCTAssertFalse(startup.isSelected)
        XCTAssertFalse(performance.isSelected)
    }

    func testSHA256StreamsExpectedDigestAndHonorsCancellation() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOptimizer-SHA256-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data("duplicate verification".utf8)
        try data.write(to: file)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        XCTAssertEqual(FileHashing.sha256(at: file), expected)
        XCTAssertNil(FileHashing.sha256(at: file, shouldCancel: { true }))
    }

    func testQuickFingerprintFiltersCandidatesAndHonorsCancellation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOptimizer-QuickHash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.bin")
        let second = directory.appendingPathComponent("second.bin")
        let original = Data(repeating: 0x2A, count: 256 * 1024)
        try original.write(to: first)
        try original.write(to: second)

        XCTAssertEqual(FileHashing.quickFingerprint(at: first), FileHashing.quickFingerprint(at: second))

        var changed = original
        changed[0] = 0x7F
        try changed.write(to: second)
        XCTAssertNotEqual(FileHashing.quickFingerprint(at: first), FileHashing.quickFingerprint(at: second))
        XCTAssertNil(FileHashing.quickFingerprint(at: first, shouldCancel: { true }))
    }

    @MainActor
    func testIgnoreStoreUpdatesBackgroundSnapshotImmediately() {
        let url = URL(fileURLWithPath: "/private/tmp/MacOptimizer-ignore-\(UUID().uuidString)")
        let store = ScanResultIgnoreStore.shared
        defer { store.restore(url) }

        XCTAssertTrue(ScanResultIgnoreStore.shouldInclude(url))
        store.ignore(url)
        XCTAssertFalse(ScanResultIgnoreStore.shouldInclude(url))
        store.restore(url)
        XCTAssertTrue(ScanResultIgnoreStore.shouldInclude(url))
    }

    @MainActor
    func testSelectingWholeDuplicateGroupStillPreservesOneCopy() async {
        let urls = ["original.dat", "copy-a.dat", "copy-b.dat"].map {
            URL(fileURLWithPath: "/tmp/\($0)")
        }
        var group = DuplicateGroup(hash: "digest", files: urls.enumerated().map { index, url in
            CleanerFileItem(url: url, name: url.lastPathComponent, size: Int64((index + 1) * 10), groupId: "digest")
        })
        for index in group.files.indices { group.files[index].isSelected = true }

        var removed: [URL] = []
        let service = SmartCleanerService(cleanupFile: { url, _ in
            removed.append(url)
            return true
        }, deletionAllowed: { _, _ in true })
        service.duplicateGroups = [group]

        XCTAssertEqual(service.selectedCount(for: .duplicates), 2)
        XCTAssertEqual(service.selectedSize(for: .duplicates), 50)

        let result = await service.cleanAll()

        XCTAssertEqual(removed, Array(urls.dropFirst()))
        XCTAssertEqual(result.success, 2)
        XCTAssertEqual(result.size, 50)
        // The retained original is no longer a duplicate, so the group drops
        // out of the duplicate-results UI after the selected copies are gone.
        XCTAssertTrue(service.duplicateGroups.isEmpty)
    }

    @MainActor
    func testReviewCountsOnlyActionableSelections() {
        let service = SmartCleanerService()
        let enabled = LaunchItem(url: URL(fileURLWithPath: "/tmp/enabled.plist"))
        let disabled = LaunchItem(url: URL(fileURLWithPath: "/tmp/disabled.disabled"))
        enabled.isSelected = true
        disabled.isSelected = true
        service.startupItems = [enabled, disabled]
        service.hasAppUpdates = true

        XCTAssertEqual(service.selectedCount(for: .startupItems), 1)
        XCTAssertEqual(service.selectedCount(for: .appUpdates), 0)
    }
}
