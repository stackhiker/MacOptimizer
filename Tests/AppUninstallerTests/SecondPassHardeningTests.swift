import XCTest
import Darwin
@testable import AppUninstaller

private final class MaintenanceThreadObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var mainThreadValues: [Bool] = []
    private var moveCount = 0

    func recordThread() {
        lock.lock()
        mainThreadValues.append(Thread.isMainThread)
        lock.unlock()
    }

    func recordMove() {
        lock.lock()
        moveCount += 1
        lock.unlock()
    }

    var snapshot: (mainThreadValues: [Bool], moveCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (mainThreadValues, moveCount)
    }
}

private actor DeepCleanCategoryTrace {
    private var categories: [DeepCleanCategory] = []
    func append(_ category: DeepCleanCategory) { categories.append(category) }
    func values() -> [DeepCleanCategory] { categories }
}

final class SecondPassHardeningTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOptimizerSecondPass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root, FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    func testLaunchAgentPathIsPassedAsOneArgumentWithoutShellInterpolation() async throws {
        let source = root.appendingPathComponent("agent '$(touch injected)' ;.plist")
        try Data("fixture".utf8).write(to: source)
        var invocations: [(String, [String])] = []
        let optimizer = SystemOptimizer { executable, arguments in
            invocations.append((executable, arguments))
            return MaintenanceCommandResult(success: true, output: "")
        }

        let result = await optimizer.toggleAgent(LaunchItem(url: source))

        XCTAssertTrue(result)
        XCTAssertEqual(invocations.count, 1)
        XCTAssertEqual(invocations.first?.0, "/bin/launchctl")
        XCTAssertEqual(invocations.first?.1, ["unload", source.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: source.deletingPathExtension().appendingPathExtension("disabled").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("injected").path))
    }

    @MainActor
    func testFailedLaunchAgentLoadRollsBackFileRename() async throws {
        let source = root.appendingPathComponent("rollback.disabled")
        try Data("fixture".utf8).write(to: source)
        let optimizer = SystemOptimizer { _, _ in
            MaintenanceCommandResult(success: false, output: "fixture failure")
        }

        let result = await optimizer.toggleAgent(LaunchItem(url: source))

        XCTAssertFalse(result)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: source.deletingPathExtension().appendingPathExtension("plist").path
        ))
    }

    @MainActor
    func testAlreadyUnloadedAgentIsStillDisabledForFutureSessions() async throws {
        let source = root.appendingPathComponent("inactive.plist")
        try Data("fixture".utf8).write(to: source)
        let optimizer = SystemOptimizer { _, _ in
            MaintenanceCommandResult(success: false, output: "service not loaded")
        }

        let result = await optimizer.toggleAgent(LaunchItem(url: source))

        XCTAssertTrue(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: source.deletingPathExtension().appendingPathExtension("disabled").path
        ))
    }

    @MainActor
    func testFileExplorerDeleteAlwaysUsesRecoverableTrashOperation() throws {
        let source = root.appendingPathComponent("document.txt")
        try Data("keep".utf8).write(to: source)
        var trashed: [URL] = []
        let service = FileExplorerService { url in trashed.append(url) }
        let item = ExplorerFileItem(
            url: source,
            name: source.lastPathComponent,
            isDirectory: false,
            size: 4,
            modificationDate: nil,
            creationDate: nil,
            isHidden: false
        )

        try service.deleteItem(item)

        XCTAssertEqual(trashed, [source])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testFileExplorerSurfacesTrashFailureWithoutDeletingFile() throws {
        let source = root.appendingPathComponent("protected.txt")
        try Data("keep".utf8).write(to: source)
        let service = FileExplorerService { _ in throw POSIXError(.EACCES) }
        let item = ExplorerFileItem(
            url: source,
            name: source.lastPathComponent,
            isDirectory: false,
            size: 4,
            modificationDate: nil,
            creationDate: nil,
            isHidden: false
        )

        XCTAssertThrowsError(try service.deleteItem(item))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testTerminalLaunchPassesHostileDirectoryNameAsOneArgument() {
        let directory = URL(fileURLWithPath: "/tmp/folder\"; do shell script \"touch injected\"")

        let arguments = FileExplorerTerminalLaunch.arguments(for: directory)

        XCTAssertEqual(arguments, ["-a", "Terminal", directory.path])
        XCTAssertEqual(arguments.count, 3)
    }

    @MainActor
    func testLargeFileScannerPrunesLibraryPackagesAndSymlinkDirectories() async throws {
        let visibleDirectory = root.appendingPathComponent("Documents", isDirectory: true)
        let libraryDirectory = root.appendingPathComponent("Library", isDirectory: true)
        let packageDirectory = root.appendingPathComponent("Fixture.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: visibleDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)

        func makeLargeFile(_ url: URL) throws {
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data()))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 51 * 1024 * 1024)
            try handle.close()
        }

        let visible = visibleDirectory.appendingPathComponent("visible.bin")
        try makeLargeFile(visible)
        try makeLargeFile(libraryDirectory.appendingPathComponent("hidden.bin"))
        try makeLargeFile(packageDirectory.appendingPathComponent("bundle.bin"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("LinkedDocuments"),
            withDestinationURL: visibleDirectory
        )

        let scanner = LargeFileScanner(deleteFile: { _ in })
        await scanner.scan(at: root)

        XCTAssertEqual(scanner.foundFiles.map(\.url.standardizedFileURL), [visible.standardizedFileURL])
    }

    func testOptimizerProcessSnapshotParserFiltersAndLimitsCPURecords() {
        let output = """
          PID  %CPU COMM
          101   0.5 Idle App
          202  12.5 Busy App With Spaces
          303   2.0 Another App
          bad   9.0 Invalid
        """

        XCTAssertEqual(
            OptimizerProcessSnapshotParser.cpuRecords(from: output, limit: 1),
            [OptimizerCPURecord(pid: 202, cpu: 12.5)]
        )
        XCTAssertEqual(
            OptimizerProcessSnapshotParser.cpuRecords(from: output),
            [OptimizerCPURecord(pid: 202, cpu: 12.5), OptimizerCPURecord(pid: 303, cpu: 2)]
        )
    }

    func testOptimizerProcessSnapshotParserFindsOnlyHungStates() {
        let output = """
          PID STAT COMM
          101 S Normal App
          202 U Uninterruptible App
          303 Z Zombie App
          404 R Running App
        """

        XCTAssertEqual(
            OptimizerProcessSnapshotParser.hungRecords(from: output),
            [OptimizerStateRecord(pid: 202, state: "U"), OptimizerStateRecord(pid: 303, state: "Z")]
        )
    }

    func testOptimizerSafetyDescriptionsAreLocalizedAndDoNotPromiseForcedExit() {
        for language in AppLanguage.allCases {
            for task in OptimizerTask.allCases {
                let description = task.description(for: language)
                XCTAssertFalse(description.isEmpty)
                if language != .english {
                    XCTAssertNotEqual(description, task.englishDescription)
                }
            }
        }
        XCTAssertFalse(OptimizerTask.hungApps.description(for: .japanese).contains("強制"))
        XCTAssertFalse(OptimizerTask.hungApps.description(for: .korean).contains("강제"))
        XCTAssertFalse(OptimizerTask.hungApps.description(for: .russian).contains("Принуд"))
    }

    @MainActor
    func testOptimizerBootRecommendationsRequireExplicitSelection() throws {
        let agent = root.appendingPathComponent("com.example.autoupdater.plist")
        let plist: [String: Any] = ["Label": "com.example.autoupdater"]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try data.write(to: agent)
        let service = OptimizerService(userLaunchAgentsPath: root)

        service.scanBootAgents()

        XCTAssertEqual(service.bootAgentsToDisable.count, 1)
        XCTAssertEqual(service.bootAgentsToDisable.first?.label, "com.example.autoupdater")
        XCTAssertFalse(service.bootAgentsToDisable.first?.isSelected ?? true)
    }

    func testMaintenanceCommandRunnerTerminatesTimedOutProcess() async {
        let runner = MaintenanceCommandRunner()
        let started = Date()

        let result = await runner.run("/bin/sleep", ["5"], timeout: 0.1)

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    func testMaintenanceCommandRunnerCancelsUnderlyingProcess() async throws {
        let runner = MaintenanceCommandRunner()
        let task = Task { await runner.run("/bin/sleep", ["5"], timeout: 10) }
        try await Task.sleep(nanoseconds: 100_000_000)

        runner.cancel()
        let result = await task.value

        XCTAssertFalse(result.success)
        XCTAssertFalse(result.timedOut)
        XCTAssertTrue(result.cancelled)
    }

    func testMaintenanceFileCleanupRunsOffMainThreadAndHonorsCancellation() async throws {
        let cacheFile = root.appendingPathComponent("com.example.fixture/old.cache")
        try FileManager.default.createDirectory(
            at: cacheFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 1, count: 64).write(to: cacheFile)
        let old = Date().addingTimeInterval(-60 * 24 * 60 * 60).timeIntervalSince1970
        var times = [
            timeval(tv_sec: Int(old), tv_usec: 0),
            timeval(tv_sec: Int(old), tv_usec: 0)
        ]
        XCTAssertEqual(utimes(cacheFile.path, &times), 0)

        let observation = MaintenanceThreadObservation()
        let cleaner = MaintenanceFileCleaner(
            isSafe: { _ in observation.recordThread(); return true },
            moveToTrash: { _ in observation.recordMove() }
        )
        let cancellation = MaintenanceCancellationToken()

        let result = await MaintenanceFileCleaner.cleanOffMain(
            root: root,
            kind: .cache,
            runningOwnerBundleIDs: [],
            cancellation: cancellation,
            cleaner: cleaner
        )

        let snapshot = observation.snapshot
        XCTAssertEqual(result.movedCount, 1)
        XCTAssertEqual(snapshot.moveCount, 1)
        XCTAssertFalse(snapshot.mainThreadValues.isEmpty)
        XCTAssertTrue(snapshot.mainThreadValues.allSatisfy { !$0 })

        cancellation.cancel()
        let cancelled = await MaintenanceFileCleaner.cleanOffMain(
            root: root,
            kind: .cache,
            runningOwnerBundleIDs: [],
            cancellation: cancellation,
            cleaner: cleaner
        )
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertEqual(observation.snapshot.moveCount, 1)
    }

    func testSpeedTestMeasurementUsesReceivedBytesAndClampsProgress() {
        XCTAssertEqual(
            SystemMonitorService.megabitsPerSecond(bytes: 1_000_000, duration: 1),
            8,
            accuracy: 0.0001
        )
        XCTAssertEqual(SystemMonitorService.megabitsPerSecond(bytes: 100, duration: 0), 0)
        XCTAssertEqual(SystemMonitorService.speedTestProgress(bytes: 5, expectedBytes: 10), 0.5)
        XCTAssertEqual(SystemMonitorService.speedTestProgress(bytes: 15, expectedBytes: 10), 1)
        XCTAssertEqual(SystemMonitorService.speedTestProgress(bytes: -1, expectedBytes: 10), 0)
    }

    @MainActor
    func testDeepCleanScanOptionsRunOnlyEnabledCategoryAndKeepOneEnabled() async {
        let trace = DeepCleanCategoryTrace()
        let scanner = DeepCleanScanner(scanCategory: { category in
            await trace.append(category)
            return []
        })
        for category in DeepCleanCategory.allCases where category != .systemLogs {
            scanner.setCategory(category, enabled: false)
        }

        XCTAssertEqual(scanner.enabledCategories, [.systemLogs])
        scanner.setCategory(.systemLogs, enabled: false)
        XCTAssertEqual(scanner.enabledCategories, [.systemLogs])

        await scanner.startScan()

        let scannedCategories = await trace.values()
        XCTAssertEqual(scannedCategories, [.systemLogs])
    }

    func testCleanupReportIncludesSummaryAndFailedItemDetails() {
        let failed = FailedFileInfo(
            fileName: "cache.db",
            filePath: "/tmp/cache.db",
            fileSize: 1_024,
            errorReason: "Permission denied"
        )
        let report = CleanupReportExporter.makeReport(
            cleanedSize: 2_048,
            cleanedCount: 2,
            failedFiles: [failed],
            totalAttempted: 3,
            generatedAt: Date(timeIntervalSince1970: 0)
        )

        XCTAssertTrue(report.contains("Attempted: 3"))
        XCTAssertTrue(report.contains("Cleaned: 2"))
        XCTAssertTrue(report.contains("Failed: 1"))
        XCTAssertTrue(report.contains("cache.db"))
        XCTAssertTrue(report.contains("/tmp/cache.db"))
        XCTAssertTrue(report.contains("Permission denied"))
    }
}
