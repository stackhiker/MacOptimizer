import Foundation

// MARK: - 残留文件扫描服务
class ResidualFileScanner {
    private let fileManager = FileManager.default
    private let homeDirectory: URL

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }
    private let scanCache = CacheManager<UUID, [ResidualFile]>(maxSizeBytes: 50 * 1024 * 1024) // 50MB cache
    private let taskQueue = BackgroundTaskQueue()

    func invalidateCache(for app: InstalledApp) {
        scanCache.invalidate(app.id)
    }
    
    /// 扫描应用的所有残留文件
    func scanResidualFiles(for app: InstalledApp) async -> [ResidualFile] {
        let bundleId = UninstallTargetPolicy.validatedBundleID(app.bundleIdentifier)
        guard app.bundleIdentifier == nil || bundleId != nil,
              !UninstallTargetPolicy.isProtectedApp(app.path, bundleID: bundleId) else { return [] }

        // Names and installation paths can differ even for the same bundle ID.
        if let cachedFiles = scanCache.get(app.id) {
            return cachedFiles.filter { ScanResultIgnoreStore.shouldInclude($0.path) }
        }

        // Perform scan on background thread
        let residualFiles: [ResidualFile] = (try? await taskQueue.enqueue { [weak self] in
            guard let self = self else { return [ResidualFile]() }
            
            var residualFiles: [ResidualFile] = []
            
            let appName = app.name
            
            // 扫描各个位置 - batch process results
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanPreferences(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanApplicationSupport(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanCaches(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanLogs(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanSavedState(bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanContainers(bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanGroupContainers(bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanCookies(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanLaunchAgents(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanCrashReports(appName: appName))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanDeveloper(appName: appName, bundleId: bundleId))
            guard !Task.isCancelled else { return [] }
            residualFiles.append(contentsOf: self.scanKnownApplicationData(bundleId: bundleId))
            
            var seenPaths = Set<String>()
            return residualFiles.filter {
                seenPaths.insert($0.path.standardizedFileURL.path).inserted &&
                ScanResultIgnoreStore.shouldInclude($0.path)
            }
        }) ?? []
        
        guard !Task.isCancelled else { return [] }
        for file in residualFiles where UninstallTargetPolicy.requiresExplicitSelection(file) {
            file.isSelected = false
        }
        scanCache.set(app.id, value: residualFiles, ttl: 300)

        return residualFiles
    }
    
    // MARK: - 开发数据 (Xcode/Simulator etc)
    private func scanDeveloper(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let developerPath = homeDirectory.appendingPathComponent("Library/Developer")
        
        guard fileManager.fileExists(atPath: developerPath.path) else { return files }
        
        // 1. Generic Search in ~/Library/Developer
        files.append(contentsOf: searchDirectory(developerPath, appName: appName, bundleId: bundleId, type: .developer))
        
        // 2. Specialized Logic for Xcode
        if let bid = bundleId, bid == "com.apple.dt.Xcode" {
            // List of specific Xcode related paths in user directory
            let xcodePaths = [
                developerPath.appendingPathComponent("Xcode"),
                developerPath.appendingPathComponent("CoreSimulator"),
                developerPath.appendingPathComponent("XCPGDevices"),
                homeDirectory.appendingPathComponent("Library/MobileDevice"),
                homeDirectory.appendingPathComponent("Library/Caches/com.apple.dt.Xcode"),
                homeDirectory.appendingPathComponent("Library/Application Support/Xcode"),
                homeDirectory.appendingPathComponent("Library/Preferences/com.apple.dt.Xcode.plist"),
                homeDirectory.appendingPathComponent("Library/Saved Application State/com.apple.dt.Xcode.savedState"),
                homeDirectory.appendingPathComponent("Library/Application Support/com.apple.dt.Xcode") // Check for bundle ID folder too
            ]
            
            for path in xcodePaths {
                if Task.isCancelled { break }
                if isCandidate(path) {
                    let size = calculateSize(at: path)
                    // Determine type based on path
                    let type: FileType
                    if path.path.contains("/Caches/") { type = .caches }
                    else if path.path.contains("/Preferences/") { type = .preferences }
                    else if path.path.contains("/Application Support/") { type = .applicationSupport }
                    else if path.path.contains("/Saved Application State/") { type = .savedState }
                    else { type = .developer }
                    
                    files.append(ResidualFile(path: path, type: type, size: size))
                }
            }
        }
        
        return files
    }
    
    // MARK: - 偏好设置
    private func scanPreferences(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let preferencesPath = homeDirectory.appendingPathComponent("Library/Preferences")
        
        files.append(contentsOf: searchDirectory(preferencesPath, appName: appName, bundleId: bundleId, type: .preferences))
        
        return files
    }
    
    // MARK: - 应用支持
    private func scanApplicationSupport(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let appSupportPath = homeDirectory.appendingPathComponent("Library/Application Support")
        
        files.append(contentsOf: searchDirectory(appSupportPath, appName: appName, bundleId: bundleId, type: .applicationSupport))
        
        return files
    }
    
    // MARK: - 缓存
    private func scanCaches(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let cachesPath = homeDirectory.appendingPathComponent("Library/Caches")
        
        files.append(contentsOf: searchDirectory(cachesPath, appName: appName, bundleId: bundleId, type: .caches))
        
        return files
    }
    
    // MARK: - 日志
    private func scanLogs(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let logsPath = homeDirectory.appendingPathComponent("Library/Logs")
        
        files.append(contentsOf: searchDirectory(logsPath, appName: appName, bundleId: bundleId, type: .logs))
        
        return files
    }
    
    // MARK: - 保存状态
    private func scanSavedState(bundleId: String?) -> [ResidualFile] {
        guard let bundleId = bundleId else { return [] }
        var files: [ResidualFile] = []
        let savedStatePath = homeDirectory.appendingPathComponent("Library/Saved Application State")
        let targetPath = savedStatePath.appendingPathComponent("\(bundleId).savedState")
        
        if isCandidate(targetPath) {
            let size = calculateSize(at: targetPath)
            files.append(ResidualFile(path: targetPath, type: .savedState, size: size))
        }
        
        return files
    }
    
    // MARK: - 容器
    private func scanContainers(bundleId: String?) -> [ResidualFile] {
        guard let bundleId = bundleId else { return [] }
        var files: [ResidualFile] = []
        let containersPath = homeDirectory.appendingPathComponent("Library/Containers")
        let targetPath = containersPath.appendingPathComponent(bundleId)
        
        if isCandidate(targetPath) {
            let size = calculateSize(at: targetPath)
            files.append(ResidualFile(path: targetPath, type: .containers, size: size))
        }
        
        return files
    }
    
    // MARK: - 组容器
    private func scanGroupContainers(bundleId: String?) -> [ResidualFile] {
        guard let bundleId = bundleId else { return [] }
        var files: [ResidualFile] = []
        let groupContainersPath = homeDirectory.appendingPathComponent("Library/Group Containers")
        
        guard UninstallTargetPolicy.isDirectPath(groupContainersPath) else { return files }
        
        do {
            let contents = try fileManager.contentsOfDirectory(at: groupContainersPath, includingPropertiesForKeys: nil)
            for url in contents {
                if Task.isCancelled { break }
                let name = url.lastPathComponent.lowercased()
                let id = bundleId.lowercased()
                if (name == id || name.hasSuffix("." + id)) && isCandidate(url) {
                    files.append(ResidualFile(path: url, type: .groupContainers, size: calculateSize(at: url)))
                }
            }
        } catch {
            // 忽略错误
        }
        
        return files
    }
    
    // MARK: - Cookies
    private func scanCookies(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let cookiesPath = homeDirectory.appendingPathComponent("Library/Cookies")
        
        files.append(contentsOf: searchDirectory(cookiesPath, appName: appName, bundleId: bundleId, type: .cookies))
        
        return files
    }
    
    // MARK: - 启动代理
    private func scanLaunchAgents(appName: String, bundleId: String?) -> [ResidualFile] {
        var files: [ResidualFile] = []
        let launchAgentsPath = homeDirectory.appendingPathComponent("Library/LaunchAgents")
        
        files.append(contentsOf: searchDirectory(launchAgentsPath, appName: appName, bundleId: bundleId, type: .launchAgents))
        
        return files
    }
    
    // MARK: - 崩溃报告
    private func scanCrashReports(appName: String) -> [ResidualFile] {
        let directory = homeDirectory.appendingPathComponent("Library/Logs/DiagnosticReports")
        guard !appName.isEmpty, UninstallTargetPolicy.isDirectPath(directory),
              let contents = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }

        // macOS reports use App-YYYY-MM-DD-...ips or App_YYYY-MM-DD-...crash.
        let name = appName.lowercased()
        var files: [ResidualFile] = []
        for url in contents {
            if Task.isCancelled { break }
            guard ["ips", "crash", "hang", "spin"].contains(url.pathExtension.lowercased()) else { continue }
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            guard stem.hasPrefix(name) else { continue }
            let suffix = String(stem.dropFirst(name.count))
            guard suffix.isEmpty || suffix.range(of: #"^[-_]\d{4}-\d{2}-\d{2}([-_]|$)"#, options: .regularExpression) != nil,
                  isCandidate(url) else { continue }
            files.append(ResidualFile(path: url, type: .crashReports, size: calculateSize(at: url)))
        }
        return files
    }

    // MARK: - 通用搜索
    private func searchDirectory(_ directory: URL, appName: String, bundleId: String?, type: FileType) -> [ResidualFile] {
        guard UninstallTargetPolicy.isDirectPath(directory),
              let contents = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else { return [] }

        // Only strip known file extensions. A dotted suffix can identify an
        // entirely separate app (for example test.fixture.Pro or Fixture.Pro).
        let extensions: [String]
        switch type {
        case .preferences, .launchAgents: extensions = [".plist"]
        case .cookies: extensions = [".binarycookies", ".cookies"]
        case .logs: extensions = [".log"]
        default: extensions = []
        }
        let names = [appName, bundleId].compactMap { $0?.lowercased() }.filter { !$0.isEmpty }
        let candidates = Set(names.flatMap { name in [name] + extensions.map { name + $0 } })
        var files: [ResidualFile] = []
        for url in contents {
            if Task.isCancelled { break }
            guard candidates.contains(url.lastPathComponent.lowercased()), isCandidate(url) else { continue }
            files.append(ResidualFile(path: url, type: type, size: calculateSize(at: url)))
        }
        return files
    }

    private func isCandidate(_ url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path) && UninstallTargetPolicy.isSafeResidualPath(url)
    }

    /// Some Electron/Chromium apps keep their largest user data in a vendor or
    /// CLI directory whose name is not the app bundle name. CleanMyMac includes
    /// these paths in the installed app's total, so keep the mapping narrow and
    /// bundle-ID based to avoid claiming unrelated folders.
    private func scanKnownApplicationData(bundleId: String?) -> [ResidualFile] {
        guard let bundleId = bundleId?.lowercased() else { return [] }
        let paths: [(URL, FileType)]

        switch bundleId {
        case "com.google.chrome":
            paths = [
                (homeDirectory.appendingPathComponent("Library/Application Support/Google/Chrome"), .applicationSupport),
                (homeDirectory.appendingPathComponent("Library/Caches/Google/Chrome"), .caches),
                (homeDirectory.appendingPathComponent("Library/HTTPStorages/com.google.Chrome"), .caches)
            ]
        case "com.openai.codex":
            paths = [
                (homeDirectory.appendingPathComponent("Library/Application Support/Codex"), .applicationSupport),
                (homeDirectory.appendingPathComponent("Library/Caches/Codex"), .caches),
                (homeDirectory.appendingPathComponent(".codex"), .applicationSupport)
            ]
        case "com.todesktop.230313mzl4w4u92":
            paths = [
                (homeDirectory.appendingPathComponent("Library/Application Support/Cursor"), .applicationSupport),
                (homeDirectory.appendingPathComponent(".cursor"), .applicationSupport)
            ]
        default:
            paths = []
        }

        return paths.compactMap { url, type in
            guard isCandidate(url) else { return nil }
            return ResidualFile(path: url, type: type, size: calculateSize(at: url))
        }
    }
    
    // MARK: - 计算大小
    private func calculateSize(at url: URL) -> Int64 {
        guard !Task.isCancelled else { return 0 }
        var totalSize: Int64 = 0
        
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                let keys: [URLResourceKey] = [.fileSizeKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey]
                let enumerator = fileManager.enumerator(
                    at: url,
                    includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles],
                    errorHandler: nil
                )
                
                while let fileURL = enumerator?.nextObject() as? URL {
                    if Task.isCancelled { break }
                    do {
                        let resourceValues = try fileURL.resourceValues(forKeys: Set(keys))
                        totalSize += Int64(
                            resourceValues.totalFileAllocatedSize ??
                            resourceValues.fileAllocatedSize ??
                            resourceValues.fileSize ?? 0
                        )
                    } catch {
                        continue
                    }
                }
            } else {
                do {
                    let attributes = try fileManager.attributesOfItem(atPath: url.path)
                    totalSize = Int64(attributes[.size] as? UInt64 ?? 0)
                } catch {
                    // 忽略错误
                }
            }
        }
        
        return totalSize
    }
}
