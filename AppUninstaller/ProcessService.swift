import SwiftUI
import AppKit
import Foundation

struct ProcessItem: Identifiable {
    let id = UUID()
    let pid: Int32
    let name: String
    let icon: NSImage?
    let isApp: Bool // true for GUI Apps, false for background processes
    let validationPath: String? // For apps, the bundle path
    let memoryUsage: Int64 // 内存使用量（字节）
    let cpuUsage: Double
    let user: String
    let commandPath: String
    
    var formattedPID: String {
        String(pid)
    }
    
    /// 格式化的内存使用量
    var formattedMemory: String {
        ByteCountFormatter.string(fromByteCount: memoryUsage, countStyle: .memory)
    }
}

class ProcessService: ObservableObject {
    @Published var processes: [ProcessItem] = []
    @Published var isScanning = false
    @Published var lastError: String?
    
    // 缓存 PID 到内存使用量的映射 - 使用 Set 进行高效查找
    private var memoryCache: [Int32: Int64] = [:]
    private var cpuCache: [Int32: Double] = [:]
    private var processIdSet: Set<Int32> = []
    
    // UI Update Batching
    private let uiUpdater = BatchedUIUpdater(debounceDelay: 0.05)
    func scanProcesses(showApps: Bool) async {
        await uiUpdater.batch {
            self.isScanning = true
            self.lastError = nil
        }
        
        // 首先获取所有进程的内存使用量
        await fetchMemoryUsage()
        
        var items: [ProcessItem] = []
        
        if showApps {
            // Get Running Applications (GUI)
            let apps = NSWorkspace.shared.runningApplications
            for app in apps {
                // Filter out some system daemons that might show up as apps but have no icon or interface
                guard app.activationPolicy == .regular else { continue }
                
                let memory = memoryCache[app.processIdentifier] ?? 0
                
                let item = ProcessItem(
                    pid: app.processIdentifier,
                    name: app.localizedName ?? "Unknown App",
                    icon: app.icon,
                    isApp: true,
                    validationPath: app.bundleURL?.path,
                    memoryUsage: memory,
                    cpuUsage: cpuCache[app.processIdentifier] ?? 0,
                    user: NSUserName(),
                    commandPath: app.executableURL?.path ?? app.bundleURL?.path ?? ""
                )
                items.append(item)
            }
        } else {
            // Get Background Processes using ps command
            // We focus on user processes to avoid listing thousands of system kernel threads
            let task = Process()
            task.launchPath = "/bin/ps"
            task.arguments = ["-x", "-o", "pid,%cpu,rss,user,comm"]
            
            let pipe = Pipe()
            task.standardOutput = pipe
            
            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8) {
                    let lines = output.components(separatedBy: "\n")
                    // Skip header
                    for (index, line) in lines.enumerated() {
                        if index == 0 || line.isEmpty { continue }
                        
                        let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                        guard parts.count >= 5,
                              let pid = Int32(parts[0]),
                              let cpu = Double(parts[1]),
                              let rssKB = Int64(parts[2]) else { continue }
                        
                        // Extract name (everything after PID and RSS)
                        let user = parts[3]
                        let cmdParts = parts.dropFirst(4)
                        // Determine name from path (e.g. /usr/sbin/distnoted -> distnoted)
                        let fullPath = cmdParts.joined(separator: " ")
                        let name = URL(fileURLWithPath: fullPath).lastPathComponent
                        
                        // Filter out this app itself
                        if pid == ProcessInfo.processInfo.processIdentifier { continue }
                        
                        // RSS is in KB, convert to bytes
                        let memoryBytes = rssKB * 1024
                        
                        let item = ProcessItem(
                            pid: pid,
                            name: name,
                            icon: nil,
                            isApp: false,
                            validationPath: nil,
                            memoryUsage: memoryBytes,
                            cpuUsage: cpu,
                            user: user,
                            commandPath: fullPath
                        )
                        items.append(item)
                    }
                }
            } catch {
                print("Error scanning background processes: \(error)")
                await uiUpdater.batch {
                    self.lastError = error.localizedDescription
                }
            }
        }
        
        // Sort: Apps by memory (descending), then by name
        let sortedItems = items.sorted { 
            if $0.memoryUsage != $1.memoryUsage {
                return $0.memoryUsage > $1.memoryUsage // 内存大的排前面
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending 
        }
        
        // Update process ID set for efficient lookups
        let pidSet = Set(sortedItems.map { $0.pid })
        
        // Batch UI update
        await uiUpdater.batch {
            self.processes = sortedItems
            self.processIdSet = pidSet
            self.isScanning = false
        }
    }
    
    /// 获取所有进程的内存使用量
    private func fetchMemoryUsage() async {
        let task = Process()
        task.launchPath = "/bin/ps"
        task.arguments = ["-ax", "-o", "pid,%cpu,rss"]
        
        let pipe = Pipe()
        task.standardOutput = pipe
        
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let output = String(data: data, encoding: .utf8) {
                var cache: [Int32: Int64] = [:]
                var cpuValues: [Int32: Double] = [:]
                let lines = output.components(separatedBy: "\n")
                for (index, line) in lines.enumerated() {
                    if index == 0 || line.isEmpty { continue }
                    
                    let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                    guard parts.count >= 3,
                          let pid = Int32(parts[0]),
                          let cpu = Double(parts[1]),
                          let rssKB = Int64(parts[2]) else { continue }
                    
                    // RSS is in KB, convert to bytes
                    cache[pid] = rssKB * 1024
                    cpuValues[pid] = cpu
                }
                memoryCache = cache
                cpuCache = cpuValues
            }
        } catch {
            print("Error fetching memory usage: \(error)")
            await uiUpdater.batch {
                self.lastError = error.localizedDescription
            }
        }
    }
    
    func terminateProcess(_ item: ProcessItem) {
        if item.isApp {
            // Try nice termination first for Apps
            if let app = NSRunningApplication(processIdentifier: item.pid) {
                app.terminate()
                
                // If not responding ?? Maybe force option later.
                // For now, let's update list after short delay
            }
        } else {
            // Force kill for background processes
            let task = Process()
            task.launchPath = "/bin/kill"
            task.arguments = ["-9", String(item.pid)]
            try? task.run()
        }
        
        // Batch UI removal
        Task {
            await uiUpdater.batch {
                self.processes.removeAll { $0.id == item.id }
                self.processIdSet.remove(item.pid)
            }
        }
    }

    
    func forceTerminateProcess(_ item: ProcessItem) {
        // Always use "kill -9" for force quit
        let task = Process()
        task.launchPath = "/bin/kill"
        task.arguments = ["-9", String(item.pid)]
        try? task.run()
        
        // Batch UI removal
        Task {
            await uiUpdater.batch {
                self.processes.removeAll { $0.id == item.id }
                self.processIdSet.remove(item.pid)
            }
        }
    }

    /// Both shortcuts use a fresh scan. A previous selection in the uninstaller
    /// must never opt shared containers into an automatic reset.
    @MainActor
    func cleanAppData(for app: InstalledApp, process: ProcessItem?,
                      scanner: ResidualFileScanner = ResidualFileScanner(),
                      remover: FileRemover = FileRemover()) async -> AppDataCleanupOutcome {
        guard let id = UninstallTargetPolicy.validatedBundleID(app.bundleIdentifier) else { return .invalidTarget }
        guard !UninstallTargetPolicy.isProtectedApp(app.path, bundleID: id) else { return .protectedApp }
        guard !Task.isCancelled else { return .stopped }
        let target = InstalledApp(name: app.name, path: app.path, bundleIdentifier: id, icon: app.icon, size: app.size)
        let scanned = await scanner.scanResidualFiles(for: target)
        guard !Task.isCancelled else { return .stopped }
        let excluded = Set(app.residualFiles.lazy.filter { !$0.isSelected }.map { $0.path.standardizedFileURL.path })
        target.residualFiles = scanned.filter { !excluded.contains($0.path.standardizedFileURL.path) }
        guard target.residualFiles.contains(where: { $0.isSelected && !UninstallTargetPolicy.requiresExplicitSelection($0) }) else {
            return .empty
        }

        // Recheck the live bundle and process after scanning. A name match or
        // a recycled PID alone does not establish which app the user confirmed.
        guard UninstallTargetPolicy.validatedBundleID(Bundle(url: target.path)?.bundleIdentifier) == id,
              !UninstallTargetPolicy.isProtectedApp(target.path, bundleID: id) else { return .invalidTarget }
        if let process, let running = NSRunningApplication(processIdentifier: process.pid) {
            guard process.isApp, process.pid != ProcessInfo.processInfo.processIdentifier,
                  running.bundleIdentifier == id,
                  running.bundleURL?.standardizedFileURL.path == target.path.standardizedFileURL.path,
                  running.forceTerminate() else { return .stillRunning }
            for _ in 0..<20 where !running.isTerminated {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return .stopped }
            }
            guard running.isTerminated else { return .stillRunning }
        }
        guard !Task.isCancelled else { return .stopped }
        guard !remover.isAppRunning(target) else { return .stillRunning }
        let result = await remover.removeAutomaticResiduals(of: target)
        return .removed(result, stopped: Task.isCancelled)
    }
}

enum AppDataCleanupOutcome {
    case invalidTarget, protectedApp, stillRunning, stopped, empty
    case removed(RemovalResult, stopped: Bool)

    func message(_ loc: LocalizationManager) -> String {
        switch self {
        case .invalidTarget:
            return loc.text("无法确认应用标识，已取消清理。", "Could not verify the application. Cleanup cancelled.")
        case .protectedApp:
            return loc.text("此应用受保护，无法清理。", "This application is protected.")
        case .stillRunning:
            return loc.text("无法确认应用已退出，请退出后重试。", "Could not confirm the app has quit. Quit it and try again.")
        case .stopped:
            return loc.text("清理已停止。", "Cleanup stopped.")
        case .empty:
            return loc.text("没有可自动清理的数据。", "No data eligible for automatic cleanup.")
        case .removed(let result, let stopped):
            if result.successCount == 0 && result.failedCount == 0 {
                return (stopped ? Self.stopped : Self.empty).message(loc)
            }
            let count = result.successCount
            var text = loc.text("已移至废纸篓 \(count) 项。", "Moved \(count) items to Trash.")
            if let first = result.failures.first {
                text += loc.text("失败 \(result.failedCount) 项。", " \(result.failedCount) failed.")
                text += " " + first.path.lastPathComponent + " — " + first.message
            }
            if stopped { text += " " + Self.stopped.message(loc) }
            return text
        }
    }
}
