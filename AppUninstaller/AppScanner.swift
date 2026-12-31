import Foundation
import AppKit

/// Publish the complete application inventory before walking any bundle contents.
/// Callers awaiting scanApplications still receive the fully sized inventory.
class AppScanner: NSObject, ObservableObject {
    @Published var apps: [InstalledApp] = []
    @Published var isScanning = false
    @Published private(set) var isDiscovering = false

    private let applicationDirectories: [URL]
    private let sizeCache = CacheManager<String, Int64>(maxSizeBytes: 50 * 1024 * 1024)
    private let uiUpdater = BatchedUIUpdater()
    private let residualScanner: ResidualFileScanner
    @MainActor private var applicationScanTask: Task<Void, Never>?
    @MainActor private var applicationScanID: UUID?
    @MainActor private var sizeQueue: [InstalledApp] = []
    @MainActor private var residualTasks: [UUID: Task<Void, Never>] = [:]
    @MainActor private var scannedResidualApps: [UUID: Date] = [:]

    init(residualScanner: ResidualFileScanner = ResidualFileScanner(),
         applicationDirectories: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
         ]) {
        self.residualScanner = residualScanner
        self.applicationDirectories = applicationDirectories
        super.init()
    }

    @MainActor
    func loadApplicationsIfNeeded() async {
        if apps.isEmpty {
            await scanApplications()
        } else if apps.contains(where: \.isSizePending) {
            // A module switch interrupted sizing. Keep row identities and user choices.
            await scanApplications(resume: true)
        }
    }

    @MainActor
    func scanApplications(resume: Bool = false) async {
        guard !Task.isCancelled else { return }
        if let task = applicationScanTask, !task.isCancelled {
            await task.value
            return
        }
        let id = UUID()
        applicationScanID = id
        isScanning = true
        isDiscovering = !resume
        let task = Task { @MainActor in
            if !resume {
                let inventory = await self.discoverApplications()
                guard !Task.isCancelled, self.applicationScanID == id else { return }
                self.apps = inventory
                self.isDiscovering = false
            }
            await self.fillSizes(scanID: id)
        }
        applicationScanTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if applicationScanID == id {
            finishApplicationScan()
        }
    }

    @MainActor
    private func finishApplicationScan() {
        applicationScanTask = nil
        applicationScanID = nil
        sizeQueue.removeAll()
        isDiscovering = false
        isScanning = false
    }

    private func discoverApplications() async -> [InstalledApp] {
        var inventory: [InstalledApp] = []
        for directory in applicationDirectories {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ) else { continue }
            for url in items where url.pathExtension == "app" {
                guard !Task.isCancelled else { return [] }
                if let app = loadApplication(from: url) { inventory.append(app) }
            }
        }
        return inventory.sorted { $0.name < $1.name }
    }

    private func loadApplication(from url: URL) -> InstalledApp? {
        guard let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) else {
            return nil
        }
        let bundleID = info["CFBundleIdentifier"] as? String
        guard !UninstallTargetPolicy.isProtectedApp(url, bundleID: bundleID) else { return nil }
        let cached = sizeCache.get(url.path)
        let app = InstalledApp(
            name: (info["CFBundleName"] as? String) ?? url.deletingPathExtension().lastPathComponent,
            path: url,
            bundleIdentifier: bundleID,
            icon: NSWorkspace.shared.icon(forFile: url.path),
            size: cached ?? 0,
            vendor: bundleID?.components(separatedBy: ".").dropLast().joined(separator: ".") ?? "Unknown",
            isAppStore: FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/_MASReceipt").path),
            version: info["CFBundleShortVersionString"] as? String
        )
        app.isSizePending = cached == nil
        return app
    }

    @MainActor
    func prioritizeSize(of app: InstalledApp) {
        guard let index = sizeQueue.firstIndex(of: app) else { return }
        let next = sizeQueue.remove(at: index)
        sizeQueue.append(next)
    }

    @MainActor
    private func fillSizes(scanID: UUID) async {
        guard !Task.isCancelled, applicationScanID == scanID else { return }
        sizeQueue = apps.reversed().filter(\.isSizePending)
        // Keep at most three walks active, including when prioritizing a search or selection.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(3, sizeQueue.count) {
                group.addTask(priority: .utility) { await self.processSizeQueue(scanID: scanID) }
            }
        }
    }

    @MainActor
    private func processSizeQueue(scanID: UUID) async {
        while !Task.isCancelled, applicationScanID == scanID, let app = sizeQueue.popLast() {
            await refreshAppSize(for: app)
        }
    }

    // Nonisolated so each worker walks its bundle off the main actor.
    func measureBundle(at url: URL) async -> (size: Int64, complete: Bool) {
        if let size = AppBundleSize.measure(url) { return (size, true) }
        // Preserve the previous best-effort result on unreadable/changing bundles.
        // Neither partial nor cancelled measurements belong in the cache.
        var size: Int64 = 0
        guard !Task.isCancelled, let files = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey]
        ) else { return (0, false) }
        while !Task.isCancelled, let file = files.nextObject() as? URL {
            if let bytes = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               bytes >= 0, Int64(bytes) <= Int64.max - size {
                size += Int64(bytes)
            }
        }
        return (size, false)
    }

    @MainActor
    func refreshAppSize(for app: InstalledApp) async {
        let scanID = applicationScanID
        if let cached = sizeCache.get(app.path.path) {
            app.size = cached
        } else {
            let result = await measureBundle(at: app.path)
            guard !Task.isCancelled, applicationScanID == scanID, apps.contains(app) else { return }
            if result.complete { sizeCache.set(app.path.path, value: result.size, ttl: 300) }
            app.size = result.size
        }
        app.isSizePending = false
        // Rows observe their app directly. Refresh the parent for selection totals
        // and actions when a requested app finishes ahead of the rest.
        if residualTasks[app.id] != nil || scannedResidualApps[app.id] != nil {
            objectWillChange.send()
        }
    }

    /// Removes an application from the list
    func removeFromList(app: InstalledApp) async {
        await uiUpdater.batch {
            self.apps.removeAll { $0.id == app.id }
        }
    }

    /// Reconcile successful paths immediately, while keeping failed and
    /// unselected residuals available for a later attempt.
    @MainActor
    func applyRemovalResult(_ result: RemovalResult, to app: InstalledApp) {
        residualScanner.invalidateCache(for: app)
        scannedResidualApps[app.id] = nil
        sizeCache.invalidate(app.path.path)
        let completed = Set(result.completedPaths.map { $0.standardizedFileURL.path })
        app.residualFiles.removeAll { completed.contains($0.path.standardizedFileURL.path) }
        if result.appRemoved {
            sizeQueue.removeAll { $0.id == app.id }
            apps.removeAll { $0.id == app.id }
        }
    }
    
    /// Share a single in-flight scan and load only apps requested by the UI.
    @MainActor
    func scanResidualFiles(for app: InstalledApp) async {
        prioritizeSize(of: app)
        if let task = residualTasks[app.id] {
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            return
        }
        if let lastScan = scannedResidualApps[app.id], Date().timeIntervalSince(lastScan) < 300 {
            if !ScanResultIgnoreStore.shared.ignoredPaths.isEmpty {
                app.residualFiles.removeAll { !ScanResultIgnoreStore.shouldInclude($0.path) }
            }
            return
        }
        guard !Task.isCancelled else { return }
        app.isScanning = true
        let task = Task { @MainActor in
            let files = await self.residualScanner.scanResidualFiles(for: app)
            guard !Task.isCancelled else { return }
            // Read the latest choices after the await. The scanner caches reference
            // objects, so keep UI changes local to this app, not the shared cache.
            var choices: [String: Bool] = [:]
            for file in app.residualFiles {
                choices[file.path.standardizedFileURL.path] = file.isSelected
            }
            app.residualFiles = files.compactMap { file in
                guard ScanResultIgnoreStore.shouldInclude(file.path) else { return nil }
                let item = ResidualFile(path: file.path, type: file.type, size: file.size)
                item.isSelected = choices[file.path.standardizedFileURL.path] ?? file.isSelected
                return item
            }
            self.scannedResidualApps[app.id] = Date()
        }
        residualTasks[app.id] = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        residualTasks[app.id] = nil
        app.isScanning = false
        objectWillChange.send()
    }

    @MainActor
    func cancelScanning() {
        applicationScanTask?.cancel()
        if applicationScanTask != nil { finishApplicationScan() }
        for task in residualTasks.values { task.cancel() }
    }

}
