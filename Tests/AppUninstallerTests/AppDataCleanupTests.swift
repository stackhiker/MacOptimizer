import AppKit
import XCTest
@testable import AppUninstaller

final class AppDataCleanupTests: XCTestCase {
    private final class Scanner: ResidualFileScanner {
        var files: [ResidualFile] = []
        var scans = 0

        override func scanResidualFiles(for app: InstalledApp) async -> [ResidualFile] {
            scans += 1
            return files
        }
    }

    @MainActor
    func testShortcutRejectsProtectedAndInvalidTargetsBeforeScanning() async {
        let scanner = Scanner()
        let service = ProcessService()
        let path = URL(fileURLWithPath: "/Applications/Fixture.app")
        let protected = InstalledApp(name: "Fixture", path: path, bundleIdentifier: "com.apple.Safari", icon: NSImage(), size: 0)
        let invalid = InstalledApp(name: "Fixture", path: path, bundleIdentifier: " ", icon: NSImage(), size: 0)
        guard case .protectedApp = await service.cleanAppData(for: protected, process: nil, scanner: scanner),
              case .invalidTarget = await service.cleanAppData(for: invalid, process: nil, scanner: scanner)
        else { return XCTFail("Unexpected cleanup outcome") }
        XCTAssertEqual(scanner.scans, 0)
    }

    @MainActor
    func testShortcutSkipsSelectedSharedContainerAndReportsPartialResults() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent("Fixture.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "test.macoptimizer.cleanup-fixture"
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"],
            format: .xml, options: 0
        )
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        let app = InstalledApp(name: "Fixture", path: bundle, bundleIdentifier: id, icon: NSImage(), size: 0)
        let group = ResidualFile(path: root.appendingPathComponent("shared"), type: .groupContainers, size: 1)
        let optOut = ResidualFile(path: root.appendingPathComponent("optOut"), type: .preferences, size: 1)
        optOut.isSelected = false
        app.residualFiles = [group, optOut]
        let scanner = Scanner()
        // A fresh scan returns its default selection for the previously unchecked path.
        scanner.files = [
            group,
            ResidualFile(path: optOut.path, type: .preferences, size: 1),
            ResidualFile(path: root.appendingPathComponent("project"), type: .developer, size: 1),
            ResidualFile(path: root.appendingPathComponent(".codex"), type: .applicationSupport, size: 1)
        ]
        let service = ProcessService()
        var visited: [URL] = []
        let remover = FileRemover(trashItem: { path in
            visited.append(path)
            if path.lastPathComponent == "locked" { throw POSIXError(.EACCES) }
        }, recordFailure: { _ in })
        guard case .empty = await service.cleanAppData(for: app, process: nil, scanner: scanner, remover: remover)
        else { return XCTFail("Manual-review items cannot trigger cleanup") }
        XCTAssertTrue(visited.isEmpty)
        let cache = ResidualFile(path: root.appendingPathComponent("cache"), type: .caches, size: 2)
        let log = ResidualFile(path: root.appendingPathComponent("locked"), type: .logs, size: 3)
        scanner.files += [cache, log]
        let outcome = await service.cleanAppData(for: app, process: nil, scanner: scanner, remover: remover)
        guard case .removed(let result, false) = outcome else { return XCTFail("Expected partial cleanup") }
        XCTAssertEqual(visited, [cache.path, log.path])
        XCTAssertEqual(result.successCount, 1)
        XCTAssertEqual(result.failedPaths, [log.path])
        XCTAssertTrue(group.isSelected)
        XCTAssertFalse(optOut.isSelected)
    }
}
