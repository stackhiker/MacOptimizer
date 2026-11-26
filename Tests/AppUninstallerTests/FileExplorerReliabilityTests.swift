import XCTest
@testable import AppUninstaller

final class FileExplorerReliabilityTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileExplorerReliability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for file explorer")
    }

    @MainActor
    func testCreatingExistingFilePreservesContentsAndRejectsInvalidNames() async throws {
        let existing = root.appendingPathComponent("existing.txt")
        try Data("important".utf8).write(to: existing)
        let service = FileExplorerService()
        service.navigateTo(root)
        try await waitUntil { !service.isLoading && service.currentPath == self.root }

        XCTAssertThrowsError(try service.createFile(name: "existing.txt"))
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "important")
        for name in ["", ".", "..", "../escape", "nested/file"] {
            XCTAssertThrowsError(try service.createFile(name: name))
            XCTAssertThrowsError(try service.createFolder(name: name))
        }
        try service.createFile(name: "new.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
    }

    @MainActor
    func testLatestNavigationWinsEvenWhenEarlierDirectoryLoadsLast() async throws {
        let slow = root.appendingPathComponent("slow", isDirectory: true)
        let fast = root.appendingPathComponent("fast", isDirectory: true)
        try FileManager.default.createDirectory(at: slow, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fast, withIntermediateDirectories: true)
        let started = expectation(description: "slow directory load started")
        let release = DispatchSemaphore(value: 0)
        let service = FileExplorerService(loadDirectory: { url, _ in
            if url == slow {
                started.fulfill()
                release.wait()
            }
            return []
        })
        try await waitUntil { !service.isLoading }
        service.navigateTo(slow)
        await fulfillment(of: [started], timeout: 5)
        service.navigateTo(fast)
        try await waitUntil { !service.isLoading && service.currentPath == fast }
        release.signal()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(service.currentPath, fast)
        XCTAssertEqual(service.navigationHistory.last, fast)
        XCTAssertFalse(service.navigationHistory.contains(slow))
    }

    @MainActor
    func testFailedNavigationDoesNotCorruptHistory() async throws {
        let service = FileExplorerService()
        service.navigateTo(root)
        try await waitUntil { !service.isLoading && service.currentPath == self.root }
        let missing = root.appendingPathComponent("missing")
        service.navigateTo(missing)
        try await waitUntil { !service.isLoading }

        XCTAssertEqual(service.currentPath, root)
        XCTAssertFalse(service.navigationHistory.contains(missing))
        XCTAssertNotNil(service.error)
    }
}
