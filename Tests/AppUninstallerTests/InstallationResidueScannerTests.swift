import XCTest
import Darwin
@testable import AppUninstaller

private final class InstallationActivityFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = InstallationResidueScanner.ActivitySnapshot(activePaths: [], isComplete: true)
    func set(_ value: InstallationResidueScanner.ActivitySnapshot) { lock.lock(); snapshot = value; lock.unlock() }
    func read() -> InstallationResidueScanner.ActivitySnapshot { lock.lock(); defer { lock.unlock() }; return snapshot }
}

final class InstallationResidueScannerTests: XCTestCase {
    private var directory: URL!
    private var roots: InstallationResidueScanner.Roots!
    private var clock: Date!
    private var activity: InstallationActivityFixture!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("InstallationResidueTests-\(UUID())")
        roots = .init(applications: directory.appendingPathComponent("Applications"),
                      codexRuntimes: directory.appendingPathComponent("codex-runtimes"),
                      traexCache: directory.appendingPathComponent("TraexCache"),
                      temporary: directory.appendingPathComponent("temporary"),
                      projectBackups: directory.appendingPathComponent("backups"))
        roots.computerUseRoots = InstallationResidueScanner.Roots.computerUseRoots(in: directory)
        for root in [roots.applications, roots.codexRuntimes, roots.traexCache, roots.temporary, roots.projectBackups] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        clock = Date().addingTimeInterval(8 * 86400)
        activity = InstallationActivityFixture()
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private func expectTrue(_ value: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, message, file: file, line: line) }
    private func expectFalse(_ value: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(value, message, file: file, line: line) }
    private func scanner(budget: InstallationResidueScanner.Budget = .init(), owner: UInt32 = getuid()) -> InstallationResidueScanner {
        let date = clock!, activity = activity!
        return .init(roots: roots, now: { date }, activity: { activity.read() }, budget: budget, ownerUID: owner)
    }
    @discardableResult private func file(_ url: URL, text: String = "payload") throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }
    private func backup() throws -> URL {
        let url = roots.applications.appendingPathComponent(".MacOptimizer-Update-\(UUID())")
        try file(url.appendingPathComponent("payload.bin"))
        return url
    }
    private func onlyCandidate(_ scanner: InstallationResidueScanner) async throws -> InstallationResidue {
        let found = await scanner.scan()
        XCTAssertEqual(found.count, 1)
        return try XCTUnwrap(found.first)
    }

    @discardableResult
    private func computerUseApp(in parent: URL, named name: String = "Codex Computer Use.app",
                                overrides: [String: String] = [:]) throws -> URL {
        let contents = parent.appendingPathComponent(name).appendingPathComponent("Contents")
        let executable = try file(contents.appendingPathComponent("MacOS/SkyComputerUseService"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let info = ["CFBundleIdentifier": "com.openai.sky.CUAService",
                    "CFBundleExecutable": "SkyComputerUseService",
                    "CFBundlePackageType": "APPL"].merging(overrides) { _, new in new }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return executable
    }

    func testComputerUseRefreshesInStandardAndTestProfilesKeepCurrentApps() async throws {
        let paths = [".trae/cli/computer-use", ".codex-traex-test/trae/cli/computer-use",
                     ".codex/computer-use", ".codex-traex-test/official-codex/computer-use"]
        var expected = Set<String>()
        for (index, path) in paths.enumerated() {
            let root = directory.appendingPathComponent(path)
            let refresh = root.appendingPathComponent(".refresh-aZ0123")
            try computerUseApp(in: root)
            try computerUseApp(in: refresh)
            if index.isMultiple(of: 2) { try computerUseApp(in: refresh, named: "previous.app") }
            expected.insert(refresh.path)
        }
        let service = scanner()
        let found = await service.scan()
        XCTAssertEqual(found.count, expected.count)
        XCTAssertEqual(Set(found.map { $0.url.path }), expected)
        for candidate in found {
            XCTAssertEqual(candidate.kind, .aiToolUpdate)
            XCTAssertTrue(candidate.isAIToolUpdate)
            expectTrue(await service.validateForRemoval(candidate))
        }
    }

    @MainActor
    func testOnlyExplicitlySelectedTestProfileIsPassedToTrash() async throws {
        let production = directory.appendingPathComponent(".trae/cli/computer-use")
        let test = directory.appendingPathComponent(".codex-traex-test/trae/cli/computer-use")
        for root in [production, test] {
            try computerUseApp(in: root)
            try computerUseApp(in: root.appendingPathComponent(".refresh-123abc"))
        }
        let service = scanner()
        let found = await service.scan()
        XCTAssertEqual(Set(found.map(\.aiToolSource)), ["Traex", "Traex Test"])
        let testUpdate = try XCTUnwrap(found.first { $0.aiToolSource == "Traex Test" })
        var moved: [URL] = []
        let deep = DeepCleanScanner(scanCategory: { _ in [] }, trashItem: { moved.append($0) },
                                    scanInstallationResidues: { found },
                                    residueValidator: { await service.validateForRemoval($0) })
        await deep.startScan()
        XCTAssertEqual(deep.selectedCount, 0)
        let testItem = try XCTUnwrap(deep.items.first { $0.url == testUpdate.url })
        deep.setAIUpdateSelection([testItem.id], selected: true)
        XCTAssertEqual(deep.selectedCount, 1)
        XCTAssertEqual(deep.selectedSize, testUpdate.size)
        let result = await deep.cleanSelected()
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(moved, [testUpdate.url])
        XCTAssertEqual(deep.items.map { $0.installationResidue?.aiToolSource }, ["Traex"])

        let smart = SmartCleanerService(installationResidueScan: { found })
        smart.oldUpdateFiles = await smart.scanInstallationResidues()
        let testRow = try XCTUnwrap(smart.oldUpdateFiles.first { $0.url == testUpdate.url })
        smart.setAIUpdateSelection([testRow.id], selected: true)
        XCTAssertEqual(smart.oldUpdateFiles.filter(\.isSelected).map(\.url), [testUpdate.url])
        smart.setAIUpdateSelection([testRow.id], selected: false)
        XCTAssertEqual(smart.systemJunkTotalSize, 0)
    }

    func testComputerUseRejectsLookalikesAndUnrelatedContents() async throws {
        let root = directory.appendingPathComponent(".trae/cli/computer-use")
        try computerUseApp(in: root)
        for suffix in ["ABCDE", "ABCDEFG", "AB_CD1", "ABCDE六"] {
            try computerUseApp(in: root.appendingPathComponent(".refresh-\(suffix)"))
        }
        try computerUseApp(in: root.appendingPathComponent("other/.refresh-abcdef"))
        let extra = root.appendingPathComponent(".refresh-EXTRA1")
        try computerUseApp(in: extra)
        try file(extra.appendingPathComponent("notes.txt"))
        let previous = root.appendingPathComponent(".refresh-PREV01")
        try computerUseApp(in: previous, named: "previous.app")
        let badPrevious = root.appendingPathComponent(".refresh-PREV02")
        try computerUseApp(in: badPrevious)
        try computerUseApp(in: badPrevious, named: "previous.app", overrides: ["CFBundleIdentifier": "example.other"])
        let keys = ["CFBundleIdentifier", "CFBundleExecutable", "CFBundlePackageType"]
        for (index, key) in keys.enumerated() {
            let refresh = root.appendingPathComponent(".refresh-INFO0\(index)")
            try computerUseApp(in: refresh, overrides: [key: "unrelated"])
        }
        let missing = root.appendingPathComponent(".refresh-NOINFO")
        try computerUseApp(in: missing)
        try FileManager.default.removeItem(at: missing.appendingPathComponent("Codex Computer Use.app/Contents/Info.plist"))
        let executable = try computerUseApp(in: root.appendingPathComponent(".refresh-NOEXEC"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: executable.path)
        expectTrue(await scanner().scan().isEmpty)
    }

    func testComputerUseNeedsIndependentCurrentAppAtScanAndRemoval() async throws {
        let root = directory.appendingPathComponent(".codex-traex-test/trae/cli/computer-use")
        let refresh = root.appendingPathComponent(".refresh-123abc")
        try computerUseApp(in: refresh)
        let service = scanner()
        expectTrue(await service.scan().isEmpty)
        try computerUseApp(in: root, overrides: ["CFBundleIdentifier": "example.other"])
        expectTrue(await service.scan().isEmpty)
        try computerUseApp(in: root)
        let candidate = try await onlyCandidate(service)
        let current = root.appendingPathComponent("Codex Computer Use.app")
        try FileManager.default.removeItem(at: current)
        expectFalse(await service.validateForRemoval(candidate))
        try FileManager.default.createSymbolicLink(at: current, withDestinationURL: refresh.appendingPathComponent(current.lastPathComponent))
        expectTrue(await service.scan().isEmpty)
        expectFalse(await service.validateForRemoval(candidate))
    }

    func testComputerUseRechecksAgeActivityAndReplacement() async throws {
        let root = directory.appendingPathComponent(".codex/computer-use")
        try computerUseApp(in: root)
        let refresh = root.appendingPathComponent(".refresh-abc123")
        let executable = try computerUseApp(in: refresh)
        let service = scanner()
        let candidate = try await onlyCandidate(service)
        clock = Date()
        expectTrue(await scanner().scan().isEmpty)
        expectFalse(await scanner().validateForRemoval(candidate))
        activity.set(.init(activePaths: [executable.path], isComplete: true))
        expectTrue(await service.scan().isEmpty)
        expectFalse(await service.validateForRemoval(candidate))
        activity.set(.init(activePaths: [], isComplete: true))
        expectTrue(await service.validateForRemoval(candidate))
        try FileManager.default.moveItem(at: executable, to: directory.appendingPathComponent("original"))
        try file(executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        expectFalse(await service.validateForRemoval(candidate))
    }

    func testExactRulesCoverFiveKindsAndKeepPrimaryRuntimeAndNewestBackup() async throws {
        let app = try backup()
        let staging = roots.codexRuntimes.appendingPathComponent("codex-runtime-install-fixture")
        try file(staging.appendingPathComponent("bin/tool"))
        try file(roots.codexRuntimes.appendingPathComponent("codex-primary-runtime/bin/tool"))
        try file(roots.temporary.appendingPathComponent("macoptimizer-cleanup-fix-fixture/payload"))
        try file(roots.temporary.appendingPathComponent("macoptimizer-personal-documents/user-data"))
        try file(roots.traexCache.appendingPathComponent("org.sparkle-project.Sparkle/PersistentDownloads/id/Traex App 1/update.zip"))
        try file(roots.traexCache.appendingPathComponent("unrelated.zip"))
        let old = try file(roots.projectBackups.appendingPathComponent("MacOptimizer_v5.0_build7_before_build8_20261101T000000Z.zip"))
        let newest = try file(roots.projectBackups.appendingPathComponent("MacOptimizer_v5.0_build8_before_build9_20261102T000000Z.zip"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-100)], ofItemAtPath: old.path)
        let found = await scanner().scan()
        XCTAssertEqual(found.count, 5)
        XCTAssertFalse(found.contains { $0.isAIToolUpdate })
        XCTAssertEqual(Set(found.map(\.kind)), Set([.appBackup, .codexInstallStaging, .sparkleDownload, .verificationTemporary, .projectBackup]))
        XCTAssertTrue(found.contains { $0.url.standardizedFileURL.path == app.standardizedFileURL.path })
        XCTAssertFalse(found.contains { $0.url == newest || $0.url.path.contains("codex-primary-runtime") })
    }

    func testCurrentRuntimeAliasProtectsStagingWithoutRunningProcess() async throws {
        let staging = roots.codexRuntimes.appendingPathComponent("codex-runtime-install-fixture")
        try file(staging.appendingPathComponent("bin/tool"))
        let service = scanner()
        let candidate = try await onlyCandidate(service)
        try FileManager.default.createSymbolicLink(at: roots.codexRuntimes.appendingPathComponent("codex-primary-runtime"), withDestinationURL: staging)
        expectTrue(await service.scan().isEmpty)
        expectFalse(await service.validateForRemoval(candidate))
    }

    func testNewRootAndNewDescendantArePreserved() async throws {
        let app = try backup()
        let live = InstallationResidueScanner(roots: roots, activity: { .init(activePaths: [], isComplete: true) })
        expectTrue(await live.scan().isEmpty)
        try FileManager.default.setAttributes([.modificationDate: clock!], ofItemAtPath: app.appendingPathComponent("payload.bin").path)
        expectTrue(await scanner().scan().isEmpty)
    }

    func testRootExternalAndManagedRootSymlinksAreRejected() async throws {
        let outside = directory.appendingPathComponent("outside")
        try file(outside.appendingPathComponent("keep"))
        let alias = roots.applications.appendingPathComponent(".Traex.app.backup.123")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        let app = try backup()
        try FileManager.default.createSymbolicLink(at: app.appendingPathComponent("external"), withDestinationURL: outside)
        expectTrue(await scanner().scan().isEmpty)
        try FileManager.default.removeItem(at: roots.codexRuntimes)
        try FileManager.default.createSymbolicLink(at: roots.codexRuntimes, withDestinationURL: outside)
        try file(outside.appendingPathComponent("codex-runtime-install-fixture/payload"))
        expectTrue(await scanner().scan().isEmpty)
    }

    func testInternalFrameworkLinksAreAcceptedWithoutDoubleCounting() async throws {
        let app = roots.applications.appendingPathComponent(".Traex.app.runtime.backup.123")
        let framework = app.appendingPathComponent("Traex.app/Contents/Frameworks/Test.framework")
        try file(framework.appendingPathComponent("Versions/A/Test"), text: "1234567")
        try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Test").path, withDestinationPath: "Versions/Current/Test")
        let candidate = try await onlyCandidate(scanner())
        XCTAssertEqual(candidate.size, 7)
        expectTrue(await scanner().validateForRemoval(candidate))
        try FileManager.default.removeItem(at: framework.appendingPathComponent("Test"))
        try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Test").path, withDestinationPath: "/etc/hosts")
        expectFalse(await scanner().validateForRemoval(candidate))
    }

    func testFreshActivityAndIncompleteObservationPreventRemoval() async throws {
        let app = try backup()
        let service = scanner()
        let candidate = try await onlyCandidate(service)
        activity.set(.init(activePaths: [app.appendingPathComponent("payload.bin").path], isComplete: true))
        expectFalse(await service.validateForRemoval(candidate))
        expectTrue(await service.scan().isEmpty)
        activity.set(.init(activePaths: [], isComplete: false))
        expectFalse(await service.validateForRemoval(candidate))
        expectTrue(await service.scan().isEmpty)
    }

    func testReplacementAndDescendantMutationInvalidateIdentity() async throws {
        let app = try backup()
        let service = scanner()
        let original = try await onlyCandidate(service)
        try file(app.appendingPathComponent("payload.bin"), text: "changed")
        expectFalse(await service.validateForRemoval(original))
        let updated = try await onlyCandidate(service)
        let moved = roots.applications.appendingPathComponent("preserved-original")
        try FileManager.default.moveItem(at: app, to: moved)
        try file(app.appendingPathComponent("payload.bin"), text: "changed")
        expectFalse(await service.validateForRemoval(updated))
    }

    func testForgedKindOutOfScopeOwnerAndCancellationAreRejected() async throws {
        _ = try backup()
        let service = scanner()
        let original = try await onlyCandidate(service)
        let forged = InstallationResidue(url: original.url, name: original.name, size: original.size,
                                         kind: .sparkleDownload, identity: original.identity)
        expectFalse(await service.validateForRemoval(forged))
        let unrelated = InstallationResidue(url: directory, name: "outside", size: original.size,
                                           kind: .appBackup, identity: original.identity)
        expectFalse(await service.validateForRemoval(unrelated))
        expectTrue(await scanner(owner: getuid() &+ 1).scan().isEmpty)
        expectTrue(await service.scan(shouldCancel: { true }).isEmpty)
        expectFalse(await service.validateForRemoval(original, shouldCancel: { true }))
    }

    func testEntryAndCandidateBudgetsDoNotPublishPartialTrees() async throws {
        let app = try backup()
        for n in 0..<20 { try file(app.appendingPathComponent("file-\(n)")) }
        expectTrue(await scanner(budget: .init(maximumCandidates: 512, maximumEntries: 5, timeout: 20)).scan().isEmpty)
        expectTrue(await scanner(budget: .init(maximumCandidates: 0, maximumEntries: 1000, timeout: 20)).scan().isEmpty)
    }

    func testLatestBackupIsReevaluatedBeforeRemoval() async throws {
        let old = try file(roots.projectBackups.appendingPathComponent("MacOptimizer_v5.0_build7_before_build8_20261101T000000Z.zip"))
        let newest = try file(roots.projectBackups.appendingPathComponent("MacOptimizer_v5.0_build8_before_build9_20261102T000000Z.zip"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-100)], ofItemAtPath: old.path)
        let service = scanner()
        let candidate = try await onlyCandidate(service)
        try FileManager.default.removeItem(at: newest)
        expectFalse(await service.validateForRemoval(candidate), "The last usable rollback backup must remain")
    }

    func testManagedRootAncestorsCannotBeSwallowedByGenericCleanup() {
        for root in roots.computerUseRoots {
            for url in [root.deletingLastPathComponent(), root, root.appendingPathComponent("Codex Computer Use.app"),
                        root.appendingPathComponent(".refresh-a1b2c3/previous.app")] {
                XCTAssertTrue(InstallationResidueScanner.excludesGenericCleanup(path: url.path, roots: roots), url.path)
            }
            XCTAssertFalse(InstallationResidueScanner.excludesGenericCleanup(path: root.path + "-other/file", roots: roots))
        }
        XCTAssertTrue(InstallationResidueScanner.excludesGenericCleanup(path: roots.codexRuntimes.deletingLastPathComponent().path, roots: roots))
        XCTAssertTrue(InstallationResidueScanner.excludesGenericCleanup(path: roots.codexRuntimes.appendingPathComponent("codex-primary-runtime").path, roots: roots))
        XCTAssertTrue(InstallationResidueScanner.excludesGenericCleanup(path: roots.traexCache.path, roots: roots))
        XCTAssertTrue(InstallationResidueScanner.excludesGenericCleanup(path: roots.temporary.appendingPathComponent("macoptimizer-cleanup-fix-fixture/child").path, roots: roots))
        XCTAssertFalse(InstallationResidueScanner.excludesGenericCleanup(path: roots.temporary.appendingPathComponent("ordinary-old.tmp").path, roots: roots))
        XCTAssertFalse(InstallationResidueScanner.excludesGenericCleanup(path: roots.codexRuntimes.path + "-other/file", roots: roots))
    }
}
