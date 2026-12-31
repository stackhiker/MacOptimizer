import AppKit
import XCTest
@testable import AppUninstaller

final class UninstallInventoryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("UninstallInventory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func bundle(_ name: String, id: String? = nil) throws -> URL {
        let app = root.appendingPathComponent(name + ".app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleName": name, "CFBundleIdentifier": id ?? "test." + name]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    // Hold in-flight file operations so cancellation and queue order are deterministic.
    private actor Gate {
        let started = XCTestExpectation(description: "All workers occupied")
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var limit = 1
        private(set) var order: [String] = []

        func holdFirst(_ count: Int) { limit = count }

        func measure(_ name: String) async -> Int64 {
            order.append(name)
            if order.count <= limit {
                await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                    if waiters.count == limit { started.fulfill() }
                }
                return 123
            }
            return 456
        }

        func release() {
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }

        func releaseOne() {
            waiters.popLast()?.resume()
        }
    }

    private final class PausedScanner: AppScanner {
        let gate = Gate()
        override func measureBundle(at url: URL) async -> (size: Int64, complete: Bool) {
            (await gate.measure(url.lastPathComponent), true)
        }
    }

    @MainActor
    func testSearchBeforeSizingAndResumeWithoutReplacingRows() async throws {
        let path = try bundle("Listen1")
        try bundle("Protected", id: "com.apple.Safari")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Alias.app"), withDestinationURL: path)
        let scanner = PausedScanner(applicationDirectories: [root])
        let first = Task { await scanner.loadApplicationsIfNeeded() }
        await fulfillment(of: [scanner.gate.started], timeout: 5)
        XCTAssertTrue(scanner.isScanning)
        XCTAssertFalse(scanner.isDiscovering)
        XCTAssertEqual(scanner.apps.map(\.name), ["Listen1"])
        let app = try XCTUnwrap(scanner.apps.first { $0.name.localizedCaseInsensitiveContains("lis") })
        XCTAssertTrue(app.isSizePending)
        XCTAssertEqual(app.formattedSize, "…")
        app.isSelected = true
        scanner.cancelScanning()
        XCTAssertFalse(scanner.isScanning)
        await scanner.loadApplicationsIfNeeded()
        await scanner.gate.release()
        await first.value
        XCTAssertTrue(scanner.apps.first === app)
        XCTAssertTrue(app.isSelected)
        XCTAssertFalse(app.isSizePending)
        XCTAssertEqual(app.size, 456)
        XCTAssertFalse(scanner.isScanning)
        await scanner.scanApplications()
        XCTAssertEqual(scanner.apps.first?.size, 456)
        let calls = await scanner.gate.order.count
        XCTAssertEqual(calls, 2, "A cancelled result must never overwrite the completed cache entry")
    }

    @MainActor
    func testPriorityUsesNextAvailableWorkerWithoutStartingMoreWalks() async throws {
        for name in ["A", "B", "C", "D", "Listen1"] { try bundle(name) }
        let scanner = PausedScanner(applicationDirectories: [root])
        await scanner.gate.holdFirst(3)
        let scan = Task { await scanner.loadApplicationsIfNeeded() }
        await fulfillment(of: [scanner.gate.started], timeout: 5)
        let first = await scanner.gate.order
        XCTAssertEqual(first.sorted(), ["A.app", "B.app", "C.app"])
        let match = try XCTUnwrap(scanner.apps.first { $0.name == "Listen1" })
        scanner.prioritizeSize(of: match)
        let finished = expectation(description: "Priority app sized while other walks are still pending")
        let observation = match.$isSizePending.sink { if !$0 { finished.fulfill() } }
        await scanner.gate.releaseOne()
        await fulfillment(of: [finished], timeout: 5)
        observation.cancel()
        XCTAssertTrue(scanner.isScanning)
        await scanner.gate.release()
        await scan.value
        let order = await scanner.gate.order
        XCTAssertEqual(Array(order.suffix(2)), ["Listen1.app", "D.app"])
        XCTAssertFalse(scanner.apps.contains(where: \.isSizePending))
    }

    @MainActor
    func testLateResultCannotResurrectRowOrCacheRemovedBundle() async throws {
        let path = try bundle("Fixture")
        let scanner = PausedScanner(applicationDirectories: [root])
        let scan = Task { await scanner.scanApplications() }
        await fulfillment(of: [scanner.gate.started], timeout: 5)
        let app = try XCTUnwrap(scanner.apps.first)
        scanner.applyRemovalResult(RemovalResult(successCount: 1, totalSizeRemoved: 0,
            completedPaths: [path], failures: [], appRemoved: true), to: app)
        await scanner.gate.release()
        await scan.value
        XCTAssertTrue(scanner.apps.isEmpty)
        await scanner.scanApplications()
        XCTAssertEqual(scanner.apps.first?.size, 456, "A new app at the same path must be measured again")
    }

    func testLogicalBytesIncludeHiddenFilesButDoNotFollowLinks() throws {
        let app = try bundle("Fixture")
        let hidden = app.appendingPathComponent("Contents/.data")
        try Data(count: 93).write(to: hidden)
        let external = root.appendingPathComponent("external")
        try Data(count: 4096).write(to: external)
        let link = app.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        let files = [hidden, link, app.appendingPathComponent("Contents/Info.plist")]
        let expected = try files.reduce(Int64(0)) { sum, url in
            sum + Int64(try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        }
        XCTAssertEqual(AppBundleSize.measure(app), expected)
        XCTAssertNil(AppBundleSize.measure(link))
        XCTAssertNil(AppBundleSize.measure(root.appendingPathComponent("missing")))
    }
}
