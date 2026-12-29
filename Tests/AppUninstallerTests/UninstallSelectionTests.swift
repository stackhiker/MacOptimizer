import XCTest
import AppKit
@testable import AppUninstaller

final class UninstallSelectionTests: XCTestCase {
    private final class StubScanner: ResidualFileScanner {
        var files: [ResidualFile] = []
        override func scanResidualFiles(for app: InstalledApp) async -> [ResidualFile] { files }
    }

    private func item(_ name: String, group: Bool = false) -> ResidualFile {
        let url = URL(fileURLWithPath: "/Fixture/" + name, isDirectory: group)
        let item = ResidualFile(path: url, type: group ? .groupContainers : .preferences, size: 20)
        item.isSelected = !group
        return item
    }

    @MainActor
    func testRescanAfterFailedUninstallKeepsChoicesByPathAndNewGroupDefaults() async throws {
        let source = StubScanner()
        source.files = [item("kept.plist"), item("shared", group: true)]
        let scanner = AppScanner(residualScanner: source)
        let app = InstalledApp(name: "Fixture", path: URL(fileURLWithPath: "/Fixture.app"),
                               bundleIdentifier: "test.fixture", icon: NSImage(), size: 10)
        scanner.apps = [app]
        await scanner.scanResidualFiles(for: app)
        try XCTUnwrap(app.residualFiles.first { $0.type == .preferences }).isSelected = false
        try XCTUnwrap(app.residualFiles.first { $0.type == .groupContainers }).isSelected = true
        XCTAssertEqual(source.files.map(\.isSelected), [true, false], "UI state must not mutate the cache")

        let failure = RemovalFailure(path: app.path, error: POSIXError(.EACCES))
        let result = RemovalResult(successCount: 0, totalSizeRemoved: 0, completedPaths: [],
                                   failures: [failure], appRemoved: false)
        scanner.applyRemovalResult(result, to: app)
        source.files = [item("new-group", group: true), item("shared", group: true),
                        item("kept.plist"), item("new.plist")]
        await scanner.scanResidualFiles(for: app)
        XCTAssertEqual(app.residualFiles.map(\.isSelected), [false, true, false, true])
        XCTAssertEqual(source.files.map(\.isSelected), [false, false, true, true])
    }

    func testPermissionHintsRequireMatchingDomainsAndSupportUnderlyingPOSIXErrors() {
        func matches(_ error: Error) -> Bool {
            RemovalFailure(path: URL(fileURLWithPath: "/Fixture.app"), error: error).isPermissionFailure
        }
        XCTAssertTrue(matches(CocoaError(.fileWriteNoPermission)))
        XCTAssertTrue(matches(CocoaError(.fileReadNoPermission)))
        XCTAssertTrue(matches(POSIXError(.EACCES)))
        XCTAssertTrue(matches(POSIXError(.EPERM)))
        XCTAssertTrue(matches(NSError(domain: "wrapper", code: 7, userInfo: [
            NSUnderlyingErrorKey: POSIXError(.EPERM) as NSError
        ])))
        XCTAssertFalse(matches(NSError(domain: "other", code: NSFileWriteNoPermissionError)))
        XCTAssertFalse(matches(NSError(domain: NSCocoaErrorDomain, code: Int(EACCES))))
        XCTAssertFalse(matches(POSIXError(.ENOENT)))
    }
}
