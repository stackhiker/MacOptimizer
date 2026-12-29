import Foundation
import XCTest
@testable import AppUninstaller

final class DuplicateFileScannerTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    func testScopeAndModesKeepFullScanAvailable() async throws {
        let root = try fixture()
        let other = try fixture()
        let dependencies = root.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: dependencies, withIntermediateDirectories: true)
        let large = Data(repeating: 1, count: 1_048_576)
        for name in ["a", "b"] {
            try large.write(to: root.appendingPathComponent(name))
            try large.write(to: dependencies.appendingPathComponent(name))
            try large.write(to: other.appendingPathComponent(name))
            try Data(repeating: 1, count: 1_025).write(to: root.appendingPathComponent("small-" + name))
            try Data(repeating: 1, count: 1_024).write(to: root.appendingPathComponent("tiny-" + name))
        }
        try large.write(to: root.appendingPathComponent(".hidden"))
        let scanner = DuplicateFileScanner()
        var progress = DuplicateScanProgress()
        let recommended = await scanner.scan(roots: [root], mode: .recommended, progress: { progress = $0 })
        XCTAssertEqual(recommended?.map { $0.files.map(\.name) }, [["a", "b"]])
        XCTAssertEqual(progress.candidates, 2)
        XCTAssertEqual(progress.candidateBytes, 2_097_152)
        let full = await scanner.scan(roots: [root, other], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(full?.map { $0.files.count }, [6, 2])
        XCTAssertEqual(progress.reused, 0, "Changing the rules invalidates the previous filter")
        XCTAssertTrue(try XCTUnwrap(full).flatMap(\.files).allSatisfy { !$0.isSelected })
    }

    @MainActor
    func testSmallCandidatesReadOnceAndCacheOnlyEliminatesNonMatches() async throws {
        let root = try fixture()
        let common = Data(repeating: 1, count: 4_096)
        let changed = root.appendingPathComponent("c.html")
        try common.write(to: root.appendingPathComponent("a.html"))
        try common.write(to: root.appendingPathComponent("b.html"))
        try Data(repeating: 2, count: common.count).write(to: changed)
        try Data(repeating: 1, count: 4_097).write(to: root.appendingPathComponent("unique-size"))
        let scanner = DuplicateFileScanner()
        var progress = DuplicateScanProgress()
        let first = await scanner.scan(roots: [root], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(first?.first?.files.map(\.name), ["a.html", "b.html"])
        XCTAssertEqual(progress.phase, .finished)
        XCTAssertEqual(progress.candidates, 3)
        XCTAssertEqual(progress.opens, 3)
        XCTAssertEqual(progress.bytesRead, 3 * 4_096)
        XCTAssertEqual(progress.failed, 0)
        let again = await scanner.scan(roots: [root], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(again?.first?.hash, first?.first?.hash)
        XCTAssertEqual(progress.reused, 3)
        XCTAssertEqual(progress.opens, 2, "Every reported duplicate must be completely read in this scan")
        XCTAssertEqual(progress.bytesRead, 2 * 4_096)

        try common.write(to: changed, options: .atomic)
        let afterReplacement = await scanner.scan(roots: [root], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(progress.reused, 2)
        XCTAssertEqual(progress.opens, 3)
        XCTAssertEqual(afterReplacement?.first?.files.count, 3)
    }

    @MainActor
    func testLargeMatchesRequireFullReadEvenWhenHeadAndTailAgree() async throws {
        let root = try fixture()
        var data = Data(repeating: 1, count: 256 * 1_024)
        let url = root.appendingPathComponent("a")
        try data.write(to: url)
        try data.write(to: root.appendingPathComponent("b"))
        data[data.count / 2] = 2
        try data.write(to: root.appendingPathComponent("c"))
        data[0] = 2
        try data.write(to: root.appendingPathComponent("d"))
        let scanner = DuplicateFileScanner()
        var progress = DuplicateScanProgress()
        let groups = await scanner.scan(roots: [root], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(groups?.map { $0.files.map(\.name) }, [["a", "b"]])
        XCTAssertEqual(groups?.first?.hash, FileHashing.sha256(at: url))
        XCTAssertEqual(progress.opens, 7)
        XCTAssertEqual(progress.bytesRead, 4 * 131_072 + 3 * 262_144)
        let again = await scanner.scan(roots: [root], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(again?.map { $0.files.map(\.name) }, [["a", "b"]])
        XCTAssertEqual(progress.reused, 4)
        XCTAssertEqual(progress.opens, 3)
    }

    @MainActor
    func testHardLinksSymlinksAndOverlappingRootsDoNotCreateAdditionalCopies() async throws {
        let root = try fixture()
        let sub = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("original")
        let content = Data(repeating: 42, count: 4_096)
        try content.write(to: file)
        try FileManager.default.linkItem(at: file, to: sub.appendingPathComponent("hard"))
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("symbolic"), withDestinationURL: file)
        let scanner = DuplicateFileScanner()
        var progress = DuplicateScanProgress()
        let none = await scanner.scan(roots: [root, sub], mode: .full, progress: { progress = $0 })
        XCTAssertTrue(try XCTUnwrap(none).isEmpty)
        XCTAssertEqual(progress.opens, 0)
        try content.write(to: sub.appendingPathComponent("copy"))
        let groups = await scanner.scan(roots: [root, sub], mode: .full, progress: { progress = $0 })
        XCTAssertEqual(groups?.first?.files.count, 2)
        XCTAssertEqual(groups?.first?.wastedSize, 4_096)
        XCTAssertEqual(progress.opens, 2)
    }

    @MainActor
    func testDisappearingAndReplacedFilesAreNotReported() async throws {
        let root = try fixture()
        let content = Data(repeating: 42, count: 4_096)
        let removed = root.appendingPathComponent("removed")
        let replaced = root.appendingPathComponent("replaced")
        for url in [removed, replaced, root.appendingPathComponent("stable")] { try content.write(to: url) }
        var progress = DuplicateScanProgress()
        var removedOnce = false
        var replacedOnce = false
        let result = await DuplicateFileScanner().scan(roots: [root], mode: .full, progress: { value in
            progress = value
            do {
                if value.phase == .filtering && !removedOnce {
                    removedOnce = true
                    try FileManager.default.removeItem(at: removed)
                }
                if value.phase == .grouping && !replacedOnce {
                    replacedOnce = true
                    try content.write(to: replaced, options: .atomic)
                }
            } catch { XCTFail("Fixture change failed: \(error)") }
        })
        XCTAssertTrue(try XCTUnwrap(result).isEmpty)
        XCTAssertEqual(progress.failed, 2)
    }

    @MainActor
    func testCancelledScanDoesNotPublishCompletedOrPartialGroups() async throws {
        let root = try fixture()
        let data = Data(repeating: 5, count: 4_096)
        for file in ["a", "b"] { try data.write(to: root.appendingPathComponent(file)) }
        var completed = false
        let scan = Task {
            await DuplicateFileScanner().scan(roots: [root], mode: .full, progress: { value in
                if value.phase == .grouping { withUnsafeCurrentTask { $0?.cancel() } }
                if value.phase == .finished { completed = true }
            })
        }
        let result = await scan.value
        XCTAssertNil(result)
        XCTAssertFalse(completed)
    }

    func testShortReadGrowthAndCancellationCannotProduceFullDigest() throws {
        let url = try fixture().appendingPathComponent("data")
        let size: Int64 = 2_097_152
        try Data(repeating: 5, count: Int(size)).write(to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        XCTAssertNil(FileHashing.digest(handle, size: size + 1, shouldCancel: { false }))
        XCTAssertNil(FileHashing.digest(handle, size: size - 1, shouldCancel: { false }))
        var bytes = 0
        XCTAssertNil(FileHashing.digest(handle, size: size, shouldCancel: { bytes > 0 }, didRead: { bytes += $0 }))
        XCTAssertEqual(bytes, 1_048_576)
    }
}
