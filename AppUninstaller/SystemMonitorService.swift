import Foundation
import Combine
import AppKit
import CoreWLAN
import IOKit

struct HighMemoryApp: Identifiable {
    let id: pid_t
    let name: String
    let usage: Double // GB
    let icon: NSImage?
}

private enum SpeedTestDownloadOutcome {
    case success(bytes: Int64, duration: TimeInterval)
    case failure(String)
    case cancelled
}

private final class SpeedTestDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let expectedBytes: Int64
    private let startedAt = Date()
    private let onProgress: (Int64, Int64, TimeInterval) -> Void
    private let onCompletion: (SpeedTestDownloadOutcome) -> Void
    private var downloadedBytes: Int64 = 0
    private var didFinishDownload = false

    init(
        expectedBytes: Int64,
        onProgress: @escaping (Int64, Int64, TimeInterval) -> Void,
        onCompletion: @escaping (SpeedTestDownloadOutcome) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
        self.onCompletion = onCompletion
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        downloadedBytes = totalBytesWritten
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        onProgress(totalBytesWritten, total, Date().timeIntervalSince(startedAt))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        didFinishDownload = true
        if downloadedBytes == 0,
           let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            downloadedBytes = Int64(size)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error = error as? URLError, error.code == .cancelled {
            onCompletion(.cancelled)
            return
        }
        if let error {
            onCompletion(.failure(error.localizedDescription))
            return
        }
        guard let response = task.response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode),
              didFinishDownload,
              downloadedBytes > 0 else {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            onCompletion(.failure(status.map { "HTTP \($0)" } ?? "No download data received."))
            return
        }
        onCompletion(.success(bytes: downloadedBytes, duration: Date().timeIntervalSince(startedAt)))
    }
}

class SystemMonitorService: ObservableObject {
    static let shared = SystemMonitorService()
    private let metrics = SystemMetricsSampler()
    enum MonitoringScope { case all, overview, network }
    private var monitoringClients: [String: MonitoringScope] = [:]
    private let diskSampler = DiskIOSampler()
    @Published private(set) var cpuUsageHistory: [Double] = []
    @Published private(set) var diskReadSpeed: Double?
    @Published private(set) var diskWriteSpeed: Double?
    @Published var cpuUsage: Double = 0.0
    @Published var memoryUsage: Double = 0.0 // Percentage
    @Published var memoryUsedString: String = "0 GB"
    @Published var memoryTotalString: String = "0 GB"
    
    // High Memory Alert
    @Published var highMemoryApp: HighMemoryApp?
    @Published var showHighMemoryAlert: Bool = false
    // Threshold set to 2GB as requested
    private let memoryThresholdGB: Double = 2.0 
    private var ignoredPids: Set<pid_t> = []
    
    // 新增：定时提醒和永久忽略
    private var snoozedUntil: Date?  // 暂停提醒直到此时间
    private var permanentlyIgnoredApps: Set<String> = []  // 永久忽略的应用名称列表
    private let ignoredAppsKey = "MemoryMonitor.IgnoredApps"
    
    // Network Speed Monitoring
    @Published var downloadSpeed: Double = 0.0 // bytes per second
    @Published var uploadSpeed: Double = 0.0   // bytes per second
    @Published var downloadSpeedHistory: [Double] = Array(repeating: 0, count: 20)
    @Published var uploadSpeedHistory: [Double] = Array(repeating: 0, count: 20)
    
    
    // Battery Monitoring
    @Published var batteryLevel: Double = 0.0
    @Published private(set) var batteryDataAvailable = false
    @Published private(set) var isPowerConnected = false
    @Published var isCharging: Bool = false
    @Published var batteryState: String = "—"
    @Published var batteryTimeRemaining: String = ""
    
    private var timer: Timer?
    private let monitorQueue = DispatchQueue(
        label: "com.macoptimizer.system-monitor",
        qos: .utility
    )
    private var isUpdateInFlight = false
    private var updateCycle = 0
    
    // UI Update Batching
    private let uiUpdater = BatchedUIUpdater(debounceDelay: 0.05)

    // Process Monitoring
    struct AppProcess: Identifiable {
        let id: pid_t
        let name: String
        let icon: NSImage?
        let cpu: Double // Percentage
        let memory: Double // GB
    }

    struct ProcessSample: Equatable {
        let pid: pid_t
        let parentPID: pid_t
        let cpu: Double
        let residentGB: Double
        let command: String
    }
    
    @Published var topMemoryProcesses: [AppProcess] = []
    @Published var topCPUProcesses: [AppProcess] = []
    
    // Speed Test
    @Published var isTestingSpeed: Bool = false
    @Published var speedTestResult: Double = 0.0 // Mbps
    @Published var speedTestProgress: Double = 0.0
    @Published private(set) var speedTestError: String?
    private var speedTestSession: URLSession?
    private var speedTestTask: URLSessionDownloadTask?
    private var speedTestDelegate: SpeedTestDownloadDelegate?
    
    // WiFi Info
    @Published var wifiSSID: String = "Wi-Fi"
    @Published var wifiSecurity: String = "—"
    @Published var wifiSignalStrength: String = "—"
    @Published var connectionDuration: String = "—"
    private var connectionStartTime: Date = Date()
    
    // Total Traffic
    @Published var totalDownload: String = "0 KB"
    @Published var totalUpload: String = "0 KB"
    
    // ... updateStats logic ...
    
    static func parseProcessSnapshot(_ output: String) -> [pid_t: ProcessSample] {
        var snapshot: [pid_t: ProcessSample] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard fields.count == 5,
                  let pid = pid_t(fields[0]),
                  let parentPID = pid_t(fields[1]),
                  let cpu = Double(fields[2]),
                  let rssKB = Double(fields[3]) else { continue }
            let rawCommand = String(fields[4])
            let command = URL(fileURLWithPath: rawCommand).lastPathComponent
            snapshot[pid] = ProcessSample(
                pid: pid,
                parentPID: parentPID,
                cpu: cpu,
                residentGB: rssKB / 1024.0 / 1024.0,
                command: command
            )
        }
        return snapshot
    }

    private func readProcessSnapshot() -> [pid_t: ProcessSample] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-x", "-o", "pid=,ppid=,%cpu=,rss=,comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return [:] }
            return Self.parseProcessSnapshot(output)
        } catch {
            print("User Process Scan Error: \(error)")
            return [:]
        }
    }

    private func refreshApplicationStats() {
        let snapshot = readProcessSnapshot()
        let runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        publishProcessRankings(snapshot: snapshot, runningApps: runningApps)
        publishHighMemoryAlert(snapshot: snapshot, runningApps: runningApps)
    }

    private func publishProcessRankings(
        snapshot: [pid_t: ProcessSample],
        runningApps: [NSRunningApplication]
    ) {
        var children: [pid_t: [pid_t]] = [:]
        for sample in snapshot.values { children[sample.parentPID, default: []].append(sample.pid) }

        func aggregate(_ pid: pid_t, visited: inout Set<pid_t>) -> (cpu: Double, memory: Double) {
            guard visited.insert(pid).inserted else { return (0, 0) }
            var result = (cpu: snapshot[pid]?.cpu ?? 0, memory: snapshot[pid]?.residentGB ?? 0)
            for child in children[pid, default: []] {
                let childResult = aggregate(child, visited: &visited)
                result.cpu += childResult.cpu
                result.memory += childResult.memory
            }
            return result
        }

        let processes = runningApps.map { app -> AppProcess in
            var visited = Set<pid_t>()
            let totals = aggregate(app.processIdentifier, visited: &visited)
            return AppProcess(
                id: app.processIdentifier,
                name: app.localizedName ?? "Unknown",
                icon: app.icon,
                cpu: totals.cpu,
                memory: totals.memory
            )
        }
        let memory = Array(processes.sorted { $0.memory > $1.memory }.prefix(10))
        let cpu = Array(processes.sorted { $0.cpu > $1.cpu }.prefix(10))
        DispatchQueue.main.async {
            self.topMemoryProcesses = memory
            self.topCPUProcesses = cpu
        }
    }
    
    func runSpeedTest() {
        guard !isTestingSpeed else { return }
        isTestingSpeed = true
        speedTestResult = 0
        speedTestProgress = 0
        speedTestError = nil

        let expectedBytes: Int64 = 10_000_000
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(expectedBytes)") else {
            finishSpeedTest(.failure("Invalid speed-test URL."))
            return
        }

        let delegate = SpeedTestDownloadDelegate(
            expectedBytes: expectedBytes,
            onProgress: { [weak self] bytes, total, duration in
                DispatchQueue.main.async {
                    guard let self, self.isTestingSpeed else { return }
                    self.speedTestProgress = Self.speedTestProgress(bytes: bytes, expectedBytes: total)
                    self.speedTestResult = Self.megabitsPerSecond(bytes: bytes, duration: duration)
                }
            },
            onCompletion: { [weak self] outcome in
                DispatchQueue.main.async { self?.finishSpeedTest(outcome) }
            }
        )
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .utility
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
        let task = session.downloadTask(with: url)
        speedTestDelegate = delegate
        speedTestSession = session
        speedTestTask = task
        task.resume()
    }

    func cancelSpeedTest() {
        guard isTestingSpeed else { return }
        speedTestTask?.cancel()
    }

    static func megabitsPerSecond(bytes: Int64, duration: TimeInterval) -> Double {
        guard bytes > 0, duration > 0 else { return 0 }
        return (Double(bytes) * 8 / duration) / 1_000_000
    }

    static func speedTestProgress(bytes: Int64, expectedBytes: Int64) -> Double {
        guard expectedBytes > 0 else { return 0 }
        return min(1, max(0, Double(bytes) / Double(expectedBytes)))
    }

    private func finishSpeedTest(_ outcome: SpeedTestDownloadOutcome) {
        switch outcome {
        case let .success(bytes, duration):
            speedTestResult = Self.megabitsPerSecond(bytes: bytes, duration: duration)
            speedTestProgress = 1
            speedTestError = nil
        case let .failure(message):
            speedTestResult = 0
            speedTestProgress = 0
            speedTestError = message
        case .cancelled:
            speedTestResult = 0
            speedTestProgress = 0
            speedTestError = nil
        }
        isTestingSpeed = false
        speedTestTask = nil
        speedTestDelegate = nil
        speedTestSession?.finishTasksAndInvalidate()
        speedTestSession = nil
    }
    
    // ... add fetchUserProcesses() to updateStats ...
    
    init() {
        // Disable high memory alert for the first 30 seconds after app launch
        snoozedUntil = Date().addingTimeInterval(30)
        
        loadIgnoredApps()
    }

    deinit {
        timer?.invalidate()
        speedTestTask?.cancel()
        speedTestSession?.invalidateAndCancel()
    }
    
    /// 从UserDefaults加载永久忽略的应用列表
    private func loadIgnoredApps() {
        if let savedApps = UserDefaults.standard.array(forKey: ignoredAppsKey) as? [String] {
            permanentlyIgnoredApps = Set(savedApps)
        }
    }
    
    /// 保存永久忽略的应用列表到UserDefaults
    private func saveIgnoredApps() {
        UserDefaults.standard.set(Array(permanentlyIgnoredApps), forKey: ignoredAppsKey)
    }
    
    func startMonitoring(client: String = "default", scope: MonitoringScope = .all) {
        let changedScope = monitoringClients[client] != scope
        monitoringClients[client] = scope
        guard timer == nil else {
            if changedScope { updateCycle = 0; scheduleUpdate() }
            return
        }

        updateCycle = 0
        scheduleUpdate()

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.scheduleUpdate()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    
    func stopMonitoring(client: String = "default") {
        monitoringClients[client] = nil
        guard monitoringClients.isEmpty else { return }
        timer?.invalidate()
        timer = nil
    }

    private func scheduleUpdate() {
        guard !isUpdateInFlight else { return }

        isUpdateInFlight = true
        let cycle = updateCycle
        updateCycle += 1

        let scopes = Array(monitoringClients.values)
        monitorQueue.async { [weak self] in
            guard let self else { return }
            self.updateStats(cycle: cycle, scopes: scopes)

            DispatchQueue.main.async { [weak self] in
                self?.isUpdateInFlight = false
            }
        }
    }
    
    // 格式化网络速度
    func formatSpeed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_000_000_000 {
            return String(format: "%.1f GB/s", bytesPerSecond / 1_000_000_000)
        } else if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        } else if bytesPerSecond >= 1_000 {
            return String(format: "%.1f KB/s", bytesPerSecond / 1_000)
        } else {
            return String(format: "%.0f B/s", bytesPerSecond)
        }
    }
    
    private func updateStats(cycle: Int, scopes: [MonitoringScope]) {
        let needsOverview = scopes.contains(.all) || scopes.contains(.overview)
        let needsBattery = scopes.contains(.all)
        let shouldRefreshApplications = needsOverview && cycle.isMultiple(of: 5)
        let shouldRefreshBatteryDetails = needsBattery && cycle.isMultiple(of: 30)

        if shouldRefreshApplications {
            refreshApplicationStats()
        }
        
        if needsOverview, let usage = metrics.cpuUsage() {
            DispatchQueue.main.async {
                self.cpuUsage = usage
                self.cpuUsageHistory = Array((self.cpuUsageHistory + [usage]).suffix(40))
            }
        }

        if needsOverview, let snapshot = MemorySnapshot.read() {
            DispatchQueue.main.async {
                self.memoryUsage = snapshot.usage
                self.memoryUsedString = ByteCountFormatter.string(fromByteCount: Int64(snapshot.usedBytes), countStyle: .memory)
                self.memoryTotalString = ByteCountFormatter.string(fromByteCount: Int64(snapshot.totalBytes), countStyle: .memory)
                let total = Double(max(1, snapshot.totalBytes))
                self.memoryApp = Double(snapshot.appBytes) / total
                self.memoryWired = Double(snapshot.wiredBytes) / total
                self.memoryCompressed = Double(snapshot.compressedBytes) / total
                self.memoryPressureLevel = snapshot.pressure
                self.memorySwapUsed = snapshot.swapUsedBytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) } ?? "—"
                self.systemUptime = ProcessInfo.processInfo.systemUptime
            }
        }

        if needsOverview {
            let rates = diskSampler.read()
            DispatchQueue.main.async { self.diskReadSpeed = rates?.read; self.diskWriteSpeed = rates?.written }
        }
        if shouldRefreshBatteryDetails {
            updateBatteryDetails()
        }
        
        if let traffic = metrics.networkUsage() {
            DispatchQueue.main.async {
                self.downloadSpeed = traffic.download
                self.uploadSpeed = traffic.upload
                self.totalDownload = ByteCountFormatter.string(fromByteCount: Int64(clamping: traffic.received), countStyle: .file)
                self.totalUpload = ByteCountFormatter.string(fromByteCount: Int64(clamping: traffic.sent), countStyle: .file)
                self.downloadSpeedHistory = Array((self.downloadSpeedHistory + [traffic.download]).suffix(20))
                self.uploadSpeedHistory = Array((self.uploadSpeedHistory + [traffic.upload]).suffix(20))
            }
        }

        if cycle.isMultiple(of: 5) {
            fetchWiFiInfo()
            if needsBattery { updateBatteryStatus() }
        }
        updateConnectionDuration()
    }
    
    private func fetchWiFiInfo() {
        let ssid = CWWiFiClient.shared().interface()?.ssid()
        DispatchQueue.main.async {
            self.wifiSSID = ssid ?? LocalizationManager.shared.text("无法获取 Wi-Fi 信息", "Wi-Fi Information Unavailable")
        }
    }

    private func updateConnectionDuration() {
        let duration = Date().timeIntervalSince(connectionStartTime)
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60
        let seconds = Int(duration) % 60
        
        Task {
            await uiUpdater.batch {
                self.connectionDuration = LocalizationManager.shared.text(
                    simplifiedChinese: "\(hours)小时 \(minutes)分钟 \(seconds)秒",
                    traditionalChinese: "\(hours)小時 \(minutes)分鐘 \(seconds)秒",
                    english: "\(hours) hr \(minutes) min \(seconds) sec",
                    japanese: "\(hours)時間 \(minutes)分 \(seconds)秒",
                    korean: "\(hours)시간 \(minutes)분 \(seconds)초",
                    russian: "\(hours) ч \(minutes) мин \(seconds) с"
                )
            }
        }
    }
    
    private func readBatteryProperties() -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return properties?.takeRetainedValue() as? [String: Any]
    }

    private func updateBatteryStatus() {
        let properties = readBatteryProperties()
        let maxCapacity = (properties?["MaxCapacity"] as? NSNumber)?.doubleValue
        let current = (properties?["CurrentCapacity"] as? NSNumber)?.doubleValue
        let connected = (properties?["ExternalConnected"] as? NSNumber)?.boolValue ?? false
        let charging = (properties?["IsCharging"] as? NSNumber)?.boolValue ?? false
        DispatchQueue.main.async {
            guard let maxCapacity, let current, maxCapacity > 0 else {
                self.batteryDataAvailable = false
                self.batteryLevel = 0
                self.isCharging = false
                self.isPowerConnected = false
                self.batteryState = "—"
                self.batteryTimeRemaining = ""
                return
            }
            self.batteryDataAvailable = true
            self.batteryLevel = min(1, max(0, current / maxCapacity))
            self.isCharging = charging
            self.isPowerConnected = connected
            let loc = LocalizationManager.shared
            self.batteryState = connected ? (charging ? loc.text("正在充电", "Charging") : loc.text("已连接电源", "Power Connected")) : loc.text("使用电池", "On Battery")
            self.batteryTimeRemaining = ""
        }
    }

    func checkHighMemoryApps() {
        let snapshot = readProcessSnapshot()
        let runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        publishHighMemoryAlert(snapshot: snapshot, runningApps: runningApps)
    }

    private func publishHighMemoryAlert(
        snapshot: [pid_t: ProcessSample],
        runningApps: [NSRunningApplication]
    ) {
        // 检查是否在暂停期间
        if let snoozedUntil = snoozedUntil, Date() < snoozedUntil {
            return  // 暂停期间不检测
        }
        
        guard MemorySnapshot.readPressure().isElevated else {
            DispatchQueue.main.async {
                self.highMemoryApp = nil
                self.showHighMemoryAlert = false
            }
            return
        }

        let appsByPID = Dictionary(uniqueKeysWithValues: runningApps.map { ($0.processIdentifier, $0) })
        var candidate: (sample: ProcessSample, app: NSRunningApplication, name: String)?
        for sample in snapshot.values {
            guard sample.residentGB > memoryThresholdGB,
                  sample.pid != ProcessInfo.processInfo.processIdentifier,
                  !ignoredPids.contains(sample.pid),
                  let app = appsByPID[sample.pid],
                  app.bundleIdentifier != "com.apple.finder" else { continue }
            let name = app.localizedName ?? sample.command
            guard !permanentlyIgnoredApps.contains(name) else { continue }
            if candidate == nil || sample.residentGB > candidate!.sample.residentGB {
                candidate = (sample, app, name)
            }
        }

        let alert = candidate.map {
            HighMemoryApp(id: $0.sample.pid, name: $0.name, usage: $0.sample.residentGB, icon: $0.app.icon)
        }
        DispatchQueue.main.async {
            self.highMemoryApp = alert
            self.showHighMemoryAlert = alert != nil
        }
    }
    
    func ignoreCurrentHighMemoryApp() {
        if let app = highMemoryApp {
            ignoredPids.insert(app.id)
            
            Task {
                await uiUpdater.batch {
                    self.highMemoryApp = nil
                    self.showHighMemoryAlert = false
                }
            }
        }
    }
    
    /// 暂停内存警告一段时间（定时提醒）
    /// - Parameter minutes: 暂停的分钟数
    func snoozeAlert(minutes: Int) {
        snoozedUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        
        // 暂时关闭当前警告
        Task {
            await uiUpdater.batch {
                self.highMemoryApp = nil
                self.showHighMemoryAlert = false
            }
        }
        
        print("[MemoryMonitor] Snoozed for \(minutes) minutes until \(snoozedUntil!)")
    }
    
    /// 永久忽略当前高内存应用
    func ignoreAppPermanently() {
        guard let app = highMemoryApp else { return }
        
        // 添加到永久忽略列表
        permanentlyIgnoredApps.insert(app.name)
        saveIgnoredApps()
        
        // 关闭警告
        Task {
            await uiUpdater.batch {
                self.highMemoryApp = nil
                self.showHighMemoryAlert = false
            }
        }
        
        print("[MemoryMonitor] Permanently ignored app: \(app.name)")
    }
    
    /// 移除永久忽略的应用（用于设置界面）
    /// - Parameter appName: 应用名称
    func removeFromIgnoredApps(_ appName: String) {
        permanentlyIgnoredApps.remove(appName)
        saveIgnoredApps()
    }
    
    /// 获取所有永久忽略的应用列表
    func getIgnoredApps() -> [String] {
        return Array(permanentlyIgnoredApps).sorted()
    }
    
    /// 清除所有永久忽略的应用
    func clearAllIgnoredApps() {
        permanentlyIgnoredApps.removeAll()
        saveIgnoredApps()
    }
    
    @MainActor
    func terminateHighMemoryApp() {
        guard let item = highMemoryApp,
              let app = NSRunningApplication(processIdentifier: item.id),
              app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.localizedName == item.name else { return }
        // A normal quit request lets the application present a save dialog.
        // Dismiss this suggestion only if the request was accepted.
        if app.terminate() {
            highMemoryApp = nil
            showHighMemoryAlert = false
            snoozedUntil = Date().addingTimeInterval(60)
        }
    }

    @Published var systemUptime: TimeInterval = 0
    @Published var memoryApp: Double = 0
    @Published var memoryWired: Double = 0
    @Published var memoryCompressed: Double = 0
    @Published var memoryPressureLevel: MemoryPressureLevel = .unknown
    @Published var memorySwapUsed: String = "0 B"
    @Published var memorySwapTotal: String = "0 B"
    @Published var batteryHealth: String = "—"
    @Published var batteryCycleCount: Int = -1
    @Published var batteryCondition: String = "—"
    
    private func updateBatteryDetails() {
        let properties = readBatteryProperties() ?? [:]
        let cycle = (properties["CycleCount"] as? NSNumber)?.intValue
        let design = (properties["DesignCapacity"] as? NSNumber)?.doubleValue
        let maximum = (properties["AppleRawMaxCapacity"] as? NSNumber)?.doubleValue
        let health = properties["BatteryHealth"] as? String
        DispatchQueue.main.async {
            self.batteryCycleCount = cycle ?? -1
            if let design, let maximum, design > 0 {
                self.batteryHealth = String(format: "%.0f%%", min(100, max(0, maximum / design * 100)))
            } else { self.batteryHealth = "—" }
            self.batteryCondition = health ?? "—"
        }
    }

}
