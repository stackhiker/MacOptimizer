import Foundation
import SwiftUI

struct DeletionResult: Sendable {
    let successCount: Int
    let failedCount: Int
    let recoveredSize: Int64
    let failedFiles: [String]
    let errors: [String]
    var wasStopped: Bool = false

    var isSuccessful: Bool { failedCount == 0 && !wasStopped }
}

struct ScanProgress: Sendable {
    let filesProcessed: Int
    /// Zero while traversing. There is no reliable denominator without a second walk.
    let totalEstimated: Int
    let currentPath: String
    let elapsedTime: TimeInterval
}

enum LargeFileTraversalPolicy {
    static let excludedDirectoryNames: Set<String> = ["Library", ".Trash", ".git"]

    static func shouldPrune(
        _ url: URL,
        isDirectory: Bool,
        isPackage: Bool,
        isSymbolicLink: Bool
    ) -> Bool {
        guard isDirectory else { return false }
        return isPackage || isSymbolicLink || excludedDirectoryNames.contains(url.lastPathComponent)
    }

    static func acceptsFile(_ url: URL, values: URLResourceValues, minimumSize: Int64) -> Bool {
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, Int64(size) >= minimumSize else { return false }
        return ScanResultIgnoreStore.shouldInclude(url)
    }
}

private struct LargeScanCounts: Sendable {
    var processed = 0
    var hidden = 0
    var packages = 0
    var links = 0
    var ignored = 0
    var excluded = 0
    var unreadable = 0
    var examples: [String] = []

    mutating func recordError(_ url: URL) {
        unreadable += 1
        if examples.count < 100 { examples.append(url.path) }
    }

    mutating func merge(_ batch: Self) {
        processed += batch.processed
        hidden += batch.hidden
        packages += batch.packages
        links += batch.links
        ignored += batch.ignored
        excluded += batch.excluded
        unreadable += batch.unreadable
        examples.append(contentsOf: batch.examples.prefix(100 - examples.count))
    }
}

private func largeFileParent(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
    return String(path[..<slash])
}

/// One worker owns a batch. Small files only contribute to their direct folder.
private struct LargeScanBatch: Sendable {
    var counts = LargeScanCounts()
    var files: [FileItem] = []
    var folders: [String: LargeFolderSummary] = [:]

    enum Visit { case descend, prune, file }

    mutating func visit(_ url: URL, keys: Set<URLResourceKey>, options: LargeFileScanOptions,
                        cutoff: Date, ignoredPaths: Set<String>, parent: String? = nil) -> Visit {
        counts.processed += 1
        guard let values = try? url.resourceValues(forKeys: keys) else {
            counts.recordError(url)
            return .prune
        }
        if !options.includeHidden && values.isHidden == true {
            counts.hidden += 1
            return values.isDirectory == true ? .prune : .file
        }
        if values.isSymbolicLink == true { counts.links += 1; return .file }
        if values.isDirectory == true {
            if values.isPackage == true { counts.packages += 1; return .prune }
            if LargeFileTraversalPolicy.excludedDirectoryNames.contains(url.lastPathComponent) {
                counts.excluded += 1
                return .prune
            }
            return .descend
        }
        guard values.isRegularFile == true else { return .file }
        guard let length = values.fileSize else { counts.recordError(url); return .file }
        let size = Int64(length)
        let large = size >= options.minimumSize
        let eligibleForAge = size >= options.oldMinimumSize
        let access = large || eligibleForAge ? values.contentAccessDate : nil
        let modified = large || eligibleForAge ? values.contentModificationDate : nil
        let activity = FileItem.latestActivity(access, modified)
        let old = eligibleForAge && activity.map { $0 <= cutoff } == true
        let candidate = large || old || (eligibleForAge && activity == nil)

        // Only candidates need a fresh ignore check and deletion identity.
        // The snapshot keeps ignored small files out of the folder rollup too.
        let ignored: Bool
        if candidate {
            ignored = !LargeFileTraversalPolicy.acceptsFile(
                url, values: values, minimumSize: min(options.minimumSize, options.oldMinimumSize)
            )
        } else if !ignoredPaths.isEmpty {
            let path = url.path
            ignored = ignoredPaths.contains(path) ||
                (path.hasPrefix("/private/") && !ScanResultIgnoreStore.shouldInclude(url))
        } else {
            ignored = false
        }
        if ignored {
            counts.ignored += 1
            return .file
        }
        var identity: LargeFileIdentity?
        if candidate || (values.linkCount ?? 1) > 1 {
            guard let current = LargeFileIdentity(url), current.size == size else {
                counts.recordError(url)
                return .file
            }
            identity = current
        }
        let allocated = values.fileAllocatedSize.map(Int64.init)
        let folder = parent ?? largeFileParent(url.path)
        folders[folder, default: LargeFolderSummary(id: folder)].add(
            size: size, allocated: allocated, old: old, identity: identity
        )
        if candidate {
            let ext = url.pathExtension
            files.append(FileItem(url: url, name: url.lastPathComponent, size: size,
                                  type: ext.isEmpty ? "File" : ext.uppercased(),
                                  accessDate: access, modifiedDate: modified,
                                  allocatedSize: allocated, isLarge: large, isOld: old, identity: identity))
        }
        return .file
    }
}

private actor LargeFileScanAccumulator {
    struct Progress: Sendable {
        let processed: Int
        let count: Int
        let size: Int64
    }

    private var counts = LargeScanCounts()
    private var files: [FileItem] = []
    private var folders: [String: LargeFolderSummary] = [:]
    private var lastPublish = -Double.infinity
    private var hits = LargeFolderSummary(id: "")

    func record(_ batch: LargeScanBatch) -> Progress? {
        counts.merge(batch.counts)
        files.append(contentsOf: batch.files)
        for file in batch.files { hits.add(file) }
        for (path, folder) in batch.folders {
            folders[path, default: LargeFolderSummary(id: path)].merge(folder)
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPublish >= 0.15 else { return nil }
        lastPublish = now
        return Progress(processed: counts.processed, count: hits.fileCount, size: hits.size)
    }

    struct Result: Sendable {
        let counts: LargeScanCounts
        let files: [FileItem]
        let folders: [LargeFolderSummary]
        let root: LargeFolderSummary
        let hits: LargeFolderSummary
    }

    /// Roll up each directory’s direct bytes once per ancestor.
    func finish(root: String) -> Result {
        var totals: [String: LargeFolderSummary] = [:]
        let prefix = root == "/" ? "/" : root + "/"
        for (path, direct) in folders {
            var parent = path
            while parent == root || parent.hasPrefix(prefix) {
                totals[parent, default: LargeFolderSummary(id: parent)].merge(direct)
                if parent == root { break }
                parent = largeFileParent(parent)
            }
        }
        let rootSummary = totals.removeValue(forKey: root) ?? LargeFolderSummary(id: root)
        files.sort { $0.size > $1.size }
        return Result(counts: counts, files: files, folders: Array(totals.values), root: rootSummary, hits: hits)
    }
}

class LargeFileScanner: ObservableObject {
    @Published var foundFiles: [FileItem] = []
    @Published var isScanning = false
    @Published var scannedCount = 0
    @Published var totalSize: Int64 = 0
    @Published var hasCompletedScan = false
    @Published var scanProgress: ScanProgress?
    @Published private(set) var foundCount = 0
    @Published private(set) var resultRevision: UInt64 = 0
    private(set) var allocatedSize: Int64 = 0
    private(set) var folders: [LargeFolderSummary] = []
    private(set) var rootSummary: LargeFolderSummary?
    private(set) var rootURL = FileManager.default.homeDirectoryForCurrentUser
    private(set) var options = LargeFileScanOptions()
    private(set) var scanError: String?
    private var coverage = LargeScanCounts()
    var inaccessibleCount: Int { coverage.unreadable }
    var inaccessiblePaths: [String] { coverage.examples }
    var skippedHidden: Int { coverage.hidden }
    var skippedPackages: Int { coverage.packages }
    var skippedLinks: Int { coverage.links }
    var skippedIgnored: Int { coverage.ignored }
    var skippedExcluded: Int { coverage.excluded }
    var isPartial: Bool { isStopped || inaccessibleCount > 0 }

    @Published var isCleaning = false
    @Published var cleaningProgress: Double = 0
    @Published var cleanedCount = 0
    @Published var cleanedSize: Int64 = 0
    @Published var isStopped = false
    @Published var selectedFiles: Set<UUID> = []
    @Published var lastDeletionResult: DeletionResult?

    private let performanceMonitor = PerformanceMonitor()
    private let stopLock = NSLock()
    private var stopRequested = false
    private var activeScanID: UUID?
    private let deleteFile: ((URL) throws -> Void)?

    init(deleteFile: ((URL) throws -> Void)? = nil) {
        self.deleteFile = deleteFile
    }

    var totalSelectedSize: Int64 {
        foundFiles.reduce(0) { selectedFiles.contains($1.id) ? $0 + $1.size : $0 }
    }

    func stopCleaning() { setStopRequested(true) }

    func stopScan() {
        setStopRequested(true)
        isStopped = true
    }

    func reset() {
        guard !isScanning && !isCleaning else { stopScan(); return }
        if !foundFiles.isEmpty { foundFiles = [] }
        folders = []
        rootSummary = nil
        coverage = LargeScanCounts()
        scanError = nil
        foundCount = 0
        scannedCount = 0
        totalSize = 0
        allocatedSize = 0
        hasCompletedScan = false
        cleanedCount = 0
        cleanedSize = 0
        lastDeletionResult = nil
        isStopped = false
        setStopRequested(false)
        selectedFiles = []
        scanProgress = nil
        resultRevision &+= 1
    }

    func scan(at requestedRoot: URL? = nil, options requestedOptions: LargeFileScanOptions = .init()) async {
        let token = performanceMonitor.startMeasuring("largeFileScan")
        defer { performanceMonitor.endMeasuring(token) }
        let id = UUID()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = requestedRoot?.path == "/" ? home : requestedRoot ?? home
        var validated = requestedOptions
        validated.minimumSize = max(1, validated.minimumSize)
        validated.oldMinimumSize = max(0, validated.oldMinimumSize)
        validated.oldDays = max(1, validated.oldDays)
        let options = validated
        let ignored = await MainActor.run { () -> Set<String>? in
            guard !isScanning, !isCleaning, !Task.isCancelled else { return nil }
            reset()
            activeScanID = id
            rootURL = root
            self.options = options
            isScanning = true
            return ScanResultIgnoreStore.shared.ignoredPaths
        }
        guard let ignored else { return }

        let started = Date()
        let cutoff = options.cutoff(at: started)
        let accumulator = LargeFileScanAccumulator()
        var properties: Set<URLResourceKey> = [
            .fileSizeKey, .fileAllocatedSizeKey, .linkCountKey, .isRegularFileKey,
            .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .contentAccessDateKey, .contentModificationDateKey
        ]
        if !options.includeHidden { properties.insert(.isHiddenKey) }
        let keys = properties
        let children: [URL]
        do {
            let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        } catch {
            await MainActor.run {
                guard activeScanID == id else { return }
                coverage.recordError(root)
                scanError = error.localizedDescription
                activeScanID = nil
                isScanning = false
            }
            return
        }

        // The next subtree starts as soon as any worker finishes. A single
        // slow volume or directory no longer blocks three other worker slots.
        await withTaskGroup(of: Void.self) { group in
            var iterator = children.makeIterator()
            var inFlight = 0
            while !isStopRequested && !Task.isCancelled, let child = iterator.next() {
                if inFlight == 4 {
                    await group.next()
                    inFlight -= 1
                    guard !isStopRequested && !Task.isCancelled else { break }
                }
                group.addTask {
                    await self.walk(child, keys: keys, options: options, cutoff: cutoff,
                                    ignored: ignored, accumulator: accumulator, id: id, started: started)
                }
                inFlight += 1
            }
            if isStopRequested || Task.isCancelled { group.cancelAll() }
        }

        // Foundation emits physical /private/var and /private/tmp child URLs
        // even when the selected root uses /var or /tmp. Keep the
        // exact same path representation for aggregation and UI drill-down.
        let enumeratedRoot = children.first?.deletingLastPathComponent() ?? root
        let result = await accumulator.finish(root: enumeratedRoot.path)
        await MainActor.run {
            guard activeScanID == id else { return }
            rootURL = enumeratedRoot
            coverage = result.counts
            foundFiles = result.files
            folders = result.folders
            rootSummary = result.root
            foundCount = result.files.count
            totalSize = result.hits.size
            allocatedSize = result.hits.allocatedSize
            scannedCount = result.counts.processed
            isStopped = isStopRequested || Task.isCancelled
            hasCompletedScan = !isStopped || !result.files.isEmpty
            scanProgress = ScanProgress(filesProcessed: scannedCount, totalEstimated: scannedCount,
                                        currentPath: isStopped ? scanProgress?.currentPath ?? root.path : "",
                                        elapsedTime: Date().timeIntervalSince(started))
            resultRevision &+= 1
            activeScanID = nil
            isScanning = false
        }
    }

    private func walk(_ child: URL, keys: Set<URLResourceKey>, options: LargeFileScanOptions, cutoff: Date,
                      ignored: Set<String>, accumulator: LargeFileScanAccumulator, id: UUID, started: Date) async {
        guard !isStopRequested && !Task.isCancelled else { return }
        var batch = LargeScanBatch()
        var current = child
        var lastFlush = ProcessInfo.processInfo.systemUptime
        if batch.visit(child, keys: keys, options: options, cutoff: cutoff, ignoredPaths: ignored) == .descend {
            let enumerator = FileManager.default.enumerator(
                at: child, includingPropertiesForKeys: Array(keys), options: [.skipsPackageDescendants],
                errorHandler: { url, _ in
                    batch.counts.recordError(url)
                    return !self.isStopRequested && !Task.isCancelled
                }
            )
            if enumerator == nil { batch.counts.recordError(child) }
            // DirectoryEnumerator walks depth-first. Reuse a directory's path for
            // all siblings, including when a progress flush starts a new batch.
            var parents = [1: child.path]
            while !isStopRequested && !Task.isCancelled, let enumerator,
                  let url = enumerator.nextObject() as? URL {
                current = url
                let level = enumerator.level
                switch batch.visit(url, keys: keys, options: options, cutoff: cutoff,
                                   ignoredPaths: ignored, parent: parents[level]) {
                case .descend: parents[level + 1] = url.path
                case .prune: enumerator.skipDescendants()
                case .file: break
                }
                let now = ProcessInfo.processInfo.systemUptime
                if batch.counts.processed >= 256 || now - lastFlush >= 0.15 {
                    await publish(batch, current: current, accumulator: accumulator, id: id, started: started)
                    batch = LargeScanBatch()
                    lastFlush = now
                }
            }
        }
        if batch.counts.processed > 0 || batch.counts.unreadable > 0 {
            await publish(batch, current: current, accumulator: accumulator, id: id, started: started)
        }
    }

    private func publish(_ batch: LargeScanBatch, current: URL, accumulator: LargeFileScanAccumulator,
                         id: UUID, started: Date) async {
        guard let progress = await accumulator.record(batch) else { return }
        await MainActor.run {
            guard activeScanID == id, isScanning, progress.processed > scannedCount else { return }
            scannedCount = progress.processed
            foundCount = progress.count
            totalSize = progress.size
            scanProgress = ScanProgress(filesProcessed: progress.processed, totalEstimated: 0,
                                        currentPath: current.path, elapsedTime: Date().timeIntervalSince(started))
        }
    }

    private var isStopRequested: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopRequested
    }

    private func setStopRequested(_ value: Bool) {
        stopLock.lock()
        stopRequested = value
        stopLock.unlock()
    }

    @MainActor
    func ignore(_ file: FileItem) {
        guard !isScanning, !isCleaning, foundFiles.contains(where: { $0.id == file.id }) else { return }
        coverage.ignored += 1
        removeResults([file.id])
    }

    @MainActor
    private func removeResults(_ ids: Set<UUID>) {
        var summary = LargeFolderSummary(id: "")
        var positions = [String: Int]()
        for (index, folder) in folders.enumerated() { positions[folder.id] = index }
        let root = rootURL.path
        let prefix = root == "/" ? "/" : root + "/"
        let remaining = foundFiles.filter { file in
            guard ids.contains(file.id) else { summary.add(file); return true }
            var path = largeFileParent(file.url.path)
            guard path == root || path.hasPrefix(prefix) else { return false }
            rootSummary?.add(file, delta: -1)
            while path != root && path != "/" && path.hasPrefix(prefix), let index = positions[path] {
                folders[index].add(file, delta: -1)
                path = largeFileParent(path)
            }
            return false
        }
        folders.removeAll { $0.fileCount == 0 }
        foundFiles = remaining
        foundCount = remaining.count
        totalSize = summary.size
        allocatedSize = summary.allocatedSize
        selectedFiles.subtract(ids)
        resultRevision &+= 1
    }

    private func remove(_ file: FileItem) throws {
        guard ScanResultIgnoreStore.shouldInclude(file.url) else {
            throw NSError(domain: "LargeFiles", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "已忽略此项目。 / This file was ignored."])
        }
        if let identity = file.identity, !identity.stillMatches(file.url) {
            throw NSError(domain: "LargeFiles", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "文件已变更或不可访问，请重新扫描。 / File changed or is inaccessible. Scan again."])
        }
        if let deleteFile { try deleteFile(file.url); return }
        guard file.identity != nil, SafetyGuard.shared.isSafeToDelete(file.url, ignoreProtection: true) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try DeletionLogService.shared.trashItem(at: file.url, category: "LargeFiles", sizeHint: file.size)
    }

    func deleteItems(_ items: Set<UUID>) async -> DeletionResult {
        let targets = await MainActor.run { () -> [FileItem]? in
            guard !isCleaning && !isScanning else { return nil }
            setStopRequested(false)
            lastDeletionResult = nil
            cleaningProgress = 0
            isCleaning = true
            return foundFiles.filter { items.contains($0.id) }
        }
        guard let targets else {
            return DeletionResult(successCount: 0, failedCount: items.count, recoveredSize: 0,
                                  failedFiles: [], errors: ["Another file operation is running"])
        }

        var deleted = Set<UUID>()
        var moved: Int64 = 0
        var failed: [String] = []
        var errors: [String] = []
        for (index, file) in targets.enumerated() {
            if isStopRequested || Task.isCancelled { break }
            do {
                try remove(file)
                deleted.insert(file.id)
                moved += file.size
            } catch {
                failed.append(file.name)
                errors.append("\(file.url.path): \(error.localizedDescription)")
            }
            if (index + 1).isMultiple(of: 32) || index + 1 == targets.count {
                await MainActor.run { cleaningProgress = Double(index + 1) / Double(targets.count) }
            }
        }
        let result = DeletionResult(successCount: deleted.count, failedCount: failed.count, recoveredSize: moved,
                                    failedFiles: failed, errors: errors, wasStopped: isStopRequested || Task.isCancelled)
        let removed = deleted
        await MainActor.run {
            removeResults(removed)
            cleanedCount += result.successCount
            cleanedSize += result.recoveredSize
            lastDeletionResult = result
            isCleaning = false
        }
        return result
    }
}
