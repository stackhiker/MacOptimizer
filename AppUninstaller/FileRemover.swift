import Foundation
import AppKit

// MARK: - 文件删除服务
// Stored callbacks are immutable and are invoked only on removalQueue.
final class FileRemover: @unchecked Sendable {
    private let trashItem: ((URL) throws -> Void)?
    private let removeItem: (URL) throws -> Void
    private let recordFailure: (RemovalFailure) -> Void

    init(trashItem: ((URL) throws -> Void)? = nil, removeItem: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) },
         recordFailure: @escaping (RemovalFailure) -> Void = {
             DeletionLogService.shared.logFailure($0, category: "AppUninstall")
         }) {
        self.trashItem = trashItem
        self.removeItem = removeItem
        self.recordFailure = recordFailure
    }
    
    // Serialize destructive I/O across views and remover instances. No file
    // traversal, Trash operation or journal write runs on the main thread.
    private static let removalQueue = DispatchQueue(label: "com.macoptimizer.uninstall-removal", qos: .userInitiated)

    private enum RemovalScope: Sendable {
        case paths
        case leftovers
        case application(path: URL, bundleID: String?, includeApp: Bool)
    }

    /// Remove the bundle first. If it cannot be removed, preserve all app data.
    func removeApp(_ app: InstalledApp, includeApp: Bool = true, moveToTrash: Bool = true) async -> RemovalResult {
        await removeSelection(of: app, includeApp: includeApp, moveToTrash: moveToTrash, automatic: false)
    }

    func removeAutomaticResiduals(of app: InstalledApp) async -> RemovalResult {
        await removeSelection(of: app, includeApp: false, moveToTrash: true, automatic: true)
    }

    private func removeSelection(of app: InstalledApp, includeApp: Bool,
                                 moveToTrash: Bool, automatic: Bool) async -> RemovalResult {
        let snapshot = await MainActor.run { () -> [(URL, Int64)] in
            var paths: [(URL, Int64)] = []
            if includeApp { paths.append((app.path, app.size)) }
            for file in app.residualFiles where file.isSelected {
                if automatic && UninstallTargetPolicy.requiresExplicitSelection(file) { continue }
                paths.append((file.path, file.size))
            }
            return paths
        }
        let scope = RemovalScope.application(path: app.path, bundleID: app.bundleIdentifier, includeApp: includeApp)
        return await enqueueRemoval(snapshot, scope: scope, moveToTrash: moveToTrash)
    }

    func removeResidualFiles(of app: InstalledApp, moveToTrash: Bool = true) async -> RemovalResult {
        await removeApp(app, includeApp: false, moveToTrash: moveToTrash)
    }

    func removePaths(_ paths: [(URL, Int64)], moveToTrash: Bool = true) async -> RemovalResult {
        await enqueueRemoval(paths, scope: .paths, moveToTrash: moveToTrash)
    }

    func removeLeftovers(_ paths: [(URL, Int64)]) async -> RemovalResult {
        await enqueueRemoval(paths, scope: .leftovers, moveToTrash: true)
    }

    private func enqueueRemoval(_ paths: [(URL, Int64)], scope: RemovalScope, moveToTrash: Bool) async -> RemovalResult {
        let cancellation = RemovalCancellation()
        return await withTaskCancellationHandler {
            if Task.isCancelled { cancellation.cancel() }
            return await withCheckedContinuation { continuation in
                Self.removalQueue.async {
                    continuation.resume(returning: self.removeItems(paths, scope: scope,
                        moveToTrash: moveToTrash, cancellation: cancellation))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func removeItems(_ paths: [(URL, Int64)], scope: RemovalScope, moveToTrash: Bool,
                             cancellation: RemovalCancellation) -> RemovalResult {
        if cancellation.isCancelled {
            return RemovalResult(successCount: 0, totalSizeRemoved: 0, completedPaths: [],
                                 failures: [], appRemoved: false)
        }
        var appPath: URL?
        if case let .application(path, bundleID, includeApp) = scope {
            if UninstallTargetPolicy.isProtectedApp(path, bundleID: bundleID) {
                let failure = RemovalFailure(path: path, error: UninstallTargetPolicy.protectedError)
                recordFailure(failure)
                return RemovalResult(successCount: 0, totalSizeRemoved: 0, completedPaths: [],
                                     failures: [failure], appRemoved: false)
            }
            if includeApp { appPath = path }
        }
        var successCount = 0
        var totalSizeRemoved: Int64 = 0
        var completedPaths: [URL] = []
        var failures: [RemovalFailure] = []
        var seenPaths = Set<String>()

        for (path, size) in paths where seenPaths.insert(path.standardizedFileURL.path).inserted {
            // Unattempted items are retained, not deletion failures. In
            // particular, stopping a large batch must not write one journal
            // entry per untouched path.
            if cancellation.isCancelled { break }
            do {
                if UninstallTargetPolicy.isProtectedPath(path) {
                    throw UninstallTargetPolicy.protectedError
                }
                switch scope {
                case .application(let bundle, let id, _) where path.standardizedFileURL != appPath?.standardizedFileURL:
                    guard ScanResultIgnoreStore.shouldInclude(path) else { continue }
                    guard path.standardizedFileURL.path != bundle.standardizedFileURL.path,
                          id == nil || UninstallTargetPolicy.validatedBundleID(id) != nil,
                          UninstallTargetPolicy.isSafeResidualPath(path) else {
                        throw UninstallTargetPolicy.invalidResidualError
                    }
                case .leftovers:
                    guard ScanResultIgnoreStore.shouldInclude(path) else { continue }
                    guard UninstallTargetPolicy.isSafeResidualPath(path), SafetyGuard.shared.isSafeToDelete(path) else {
                        throw UninstallTargetPolicy.invalidResidualError
                    }
                default: break
                }
                if moveToTrash {
                    if let trashItem { try trashItem(path) }
                    else { try DeletionLogService.shared.trashItem(at: path, category: "AppUninstall", sizeHint: size) }
                } else { try removeItem(path) }
                successCount += 1
                totalSizeRemoved += size
                completedPaths.append(path)
            } catch {
                let error = error as NSError
                if ((error.domain == NSCocoaErrorDomain &&
                    [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)) ||
                    (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))) &&
                    targetIsMissing(path) {
                    completedPaths.append(path)
                } else {
                    let failure = RemovalFailure(path: path, error: error)
                    failures.append(failure)
                    recordFailure(failure)
                    if path.standardizedFileURL == appPath?.standardizedFileURL {
                        break
                    }
                }
            }
        }

        return RemovalResult(successCount: successCount, totalSizeRemoved: totalSizeRemoved,
            completedPaths: completedPaths, failures: failures,
            appRemoved: appPath.map { appPath in
                completedPaths.contains { $0.standardizedFileURL == appPath.standardizedFileURL }
            } ?? false)
    }

    private func targetIsMissing(_ path: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: path.path)
            return false
        } catch {
            let error = error as NSError
            return (error.domain == NSCocoaErrorDomain &&
                    [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)) ||
                (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
        }
    }
    
    private func runningApplication(for app: InstalledApp) -> NSRunningApplication? {
        let bundleID = UninstallTargetPolicy.validatedBundleID(app.bundleIdentifier)
        return NSWorkspace.shared.runningApplications.first { running in
            running.bundleURL?.standardizedFileURL.path == app.path.standardizedFileURL.path ||
                (bundleID != nil && running.bundleIdentifier == bundleID)
        }
    }

    func isAppRunning(_ app: InstalledApp) -> Bool {
        runningApplication(for: app) != nil
    }

    func terminateApp(_ app: InstalledApp) -> Bool {
        guard !UninstallTargetPolicy.isProtectedApp(app.path, bundleID: app.bundleIdentifier) else { return false }
        return runningApplication(for: app)?.terminate() ?? false
    }

    func forceTerminateApp(_ app: InstalledApp) -> Bool {
        guard !UninstallTargetPolicy.isProtectedApp(app.path, bundleID: app.bundleIdentifier) else { return false }
        return runningApplication(for: app)?.forceTerminate() ?? false
    }

    /// Termination uses the running application identity, without shell matching.
    func forceTerminateAppWithPrivilege(_ app: InstalledApp) async -> Bool {
        forceTerminateApp(app)
    }
}

/// Reject OS-owned applications before touching their bundle or associated data.
/// Other Apple apps (for example Pages) may be user-installed and are not
/// rejected solely because their bundle identifier starts with com.apple.
enum UninstallTargetPolicy {
    static let protectedError = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
        userInfo: [NSLocalizedDescriptionKey: "This item is protected by macOS and cannot be uninstalled here."])

    static let invalidResidualError = NSError(domain: "AppUninstall", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Could not verify this item as application data. It was kept."])

    /// Bundle identifiers become path components. Reject malformed values without
    /// trimming or rewriting them into the identity of a different application.
    static func validatedBundleID(_ value: String?) -> String? {
        guard let value, !value.isEmpty, !value.hasPrefix("."), !value.hasSuffix("."),
              !value.contains(".."), value.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".")
              }) else { return nil }
        return value
    }

    static func requiresExplicitSelection(_ file: ResidualFile) -> Bool {
        file.type == .groupContainers || file.type == .developer ||
            [".codex", ".cursor"].contains(file.path.lastPathComponent.lowercased())
    }

    static func isDirectPath(_ path: URL) -> Bool {
        path.isFileURL && path.standardizedFileURL.path == path.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// A stale selection must never remove an entire scan root or follow a
    /// redirected parent directory, even if the original scan was valid.
    static func isSafeResidualPath(_ path: URL) -> Bool {
        guard isDirectPath(path) else { return false }
        let candidate = path.standardizedFileURL.path.lowercased()
        let roots = ["application support", "caches", "containers", "cookies", "developer",
                     "group containers", "httpstorages", "launchagents", "logs",
                     "logs/diagnosticreports", "preferences", "saved application state"]
        return candidate != "/" && candidate != "/applications" && !candidate.hasSuffix("/library") &&
            candidate != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path.lowercased() &&
            !roots.contains { candidate.hasSuffix("/library/" + $0) }
    }

    static func isProtectedApp(_ path: URL, bundleID: String?) -> Bool {
        bundleID?.lowercased() == "com.apple.safari" || path.pathExtension.lowercased() != "app" ||
            !isDirectPath(path) || isProtectedPath(path)
    }

    static func isProtectedPath(_ path: URL) -> Bool {
        let original = path.standardizedFileURL.path.lowercased()
        let resolved = path.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        return [original, resolved].contains { candidate in
            ["/applications/safari.app", "/system", "/usr", "/bin", "/sbin"].contains { root in
                candidate == root || candidate.hasPrefix(root + "/")
            }
        }
    }
}

private final class RemovalCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
