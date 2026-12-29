import SwiftUI
import AppKit

/// The packaged app and SwiftPM use different resource locations.
@MainActor
enum ScanArtwork {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(_ name: String) -> NSImage? {
        if let cached = cache.object(forKey: name as NSString) { return cached }
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(image, forKey: name as NSString)
        return image
    }
}

/// A deep scan can be scheduled with the routine checks or run on its own.
struct SmartScanOptionsSheet: View {
    @ObservedObject var service: SmartCleanerService
    let canRunNow: Bool
    @ObservedObject private var loc = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(loc.text("扫描选项", "Scan options")).font(.title2.bold())
                Spacer()
                if !canRunNow {
                    Button(loc.text("全部开启", "Enable all")) {
                        service.optionalChecks = Set(SmartCleanerService.fileChecks)
                    }
                    Button(loc.text("仅日常检查", "Routine only")) { service.optionalChecks = [] }
                }
            }
            Text(canRunNow
                 ? loc.text("单独分析文件，保留本轮其他结果。", "Run a file check without losing other results.")
                 : loc.text("默认检查系统垃圾、可疑项、启动项、内存和更新。可选分析会在之后执行。", "Routine checks cover junk, suspicious items, startup, memory and updates. Optional checks run afterwards."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(SmartCleanerService.fileChecks, id: \.self) { category in
                Divider()
                HStack {
                    let title = category.localizedName(for: loc.currentLanguage)
                    if canRunNow {
                        Text(title).fontWeight(.semibold)
                        Spacer()
                        Button(service.scannedCategories.contains(category)
                               ? loc.text("重新分析", "Run again") : loc.text("开始分析", "Analyze")) {
                            dismiss()
                            Task { await service.scanAdditional(category) }
                        }
                    } else {
                        Toggle(title, isOn: Binding(
                            get: { service.optionalChecks.contains(category) },
                            set: { enabled in
                                if enabled { service.optionalChecks.insert(category) }
                                else { service.optionalChecks.remove(category) }
                            }
                        )).fontWeight(.semibold)
                    }
                }
                if category == .duplicates {
                    duplicateOptions
                } else {
                    Text(category == .largeFiles
                         ? loc.text("个人文件夹中至少 100 MiB 的文件，跳过隐藏项、应用包和资源库。", "Home folder, at least 100 MiB. Excludes hidden items, packages and Library.")
                         : loc.text("对图片文件夹中的照片进行内容比对，可能需要较长时间。", "Compare photos in Pictures. Large collections can take time."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(loc.text("文件分析仅展示结果，默认不选中。", "File results are for review and start unselected."))
                    .foregroundStyle(.secondary).font(.caption)
                Spacer()
                Button(loc.text("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 576)
    }

    private var duplicateOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(loc.text("查重方式", "Comparison"), selection: $service.duplicateScanMode) {
                Text(loc.text("推荐 ≥ 1 MiB", "Recommended ≥ 1 MiB")).tag(DuplicateScanMode.recommended)
                Text(loc.text("完整 > 1 KiB", "Full > 1 KiB")).tag(DuplicateScanMode.full)
            }.pickerStyle(.segmented).labelsHidden()
            Text(service.duplicateScanMode == .recommended
                 ? loc.text("跳过常见项目依赖、构建目录及未下载的云端文件。", "Skips common dependencies, build folders and cloud placeholders.")
                 : loc.text("包含项目依赖和小文件，可能需要较长时间。", "Includes project dependencies and small files. This can take longer."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(service.duplicateScanRoots.isEmpty
                     ? loc.text("下载、文稿、桌面、图片", "Downloads, Documents, Desktop, Pictures")
                     : service.duplicateScanRoots.map(\.lastPathComponent).joined(separator: ", "))
                    .lineLimit(1).truncationMode(.middle)
                    .help(service.duplicateScanRoots.map(\.path).joined(separator: "\n"))
                Spacer()
                if !service.duplicateScanRoots.isEmpty {
                    Button(loc.text("恢复默认", "Reset")) { service.duplicateScanRoots = [] }
                }
                Button(loc.text("选择文件夹…", "Choose folders…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { service.duplicateScanRoots = panel.urls }
                }
            }
        }
    }
}

struct SmartScanProgressLabel: View {
    @ObservedObject var service: SmartCleanerService
    @ObservedObject private var loc = LocalizationManager.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let title = service.currentCategory.localizedName(for: loc.currentLanguage)
            let time = elapsed(from: service.scanStartedAt, to: context.date)
            let stage = elapsed(from: service.stageStartedAt, to: context.date)
            VStack(spacing: 7) {
                Text("\(title)  ·  \(loc.text("本项", "Stage")) \(stage)  ·  \(loc.text("总计", "Total")) \(time)")
                    .foregroundStyle(.white.opacity(0.82))
                if service.currentCategory == .duplicates {
                    let p = service.duplicateScanProgress
                    HStack(spacing: 9) {
                        Text(phase(p.phase))
                        if p.total > 0 {
                            Text("\(p.processed) / \(p.total)")
                        } else {
                            Text("\(loc.text("已检查", "Checked")) \(p.enumerated)")
                        }
                        Text(loc.text("已读 ", "Read ") + ByteCountFormatter.string(fromByteCount: p.bytesRead, countStyle: .file))
                        Button(service.isSkippingDuplicates ? loc.text("正在跳过…", "Skipping…") : loc.text("跳过查重", "Skip duplicates")) {
                            service.skipDuplicates()
                        }
                        .disabled(service.isSkippingDuplicates)
                    }
                    .help("\(loc.text("候选", "Candidates")) \(p.candidates) · \(loc.text("跳过", "Skipped")) \(p.skipped) · \(loc.text("失败", "Failed")) \(p.failed)")
                }
            }
            .font(.system(size: 13).monospacedDigit())
        }
    }

    private func elapsed(from start: Date?, to now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(start ?? now)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func phase(_ value: DuplicateScanPhase) -> String {
        switch value {
        case .enumerating: return loc.text("遍历文件", "Listing files")
        case .filtering: return loc.text("快速筛选", "Filtering")
        case .verifying: return loc.text("完整校验", "Verifying")
        case .grouping: return loc.text("整理分组", "Grouping")
        case .finished: return loc.text("已完成", "Finished")
        }
    }
}

/// Read-only snapshot. Opening it cannot change cleanup selections mid-scan.
struct SmartScanReviewSheet: View {
    let service: SmartCleanerService
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var loc = LocalizationManager.shared
    @State private var category: CleanerCategory = .systemJunk
    @State private var files = [CleanerFileItem]()
    @State private var groups = [DuplicateGroup]()
    @State private var categories = [CleanerCategory]()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(loc.text("已完成的检查", "Completed checks")).font(.title2.bold())
                Spacer()
                Button(loc.text("关闭", "Close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if !categories.isEmpty {
                Picker("", selection: $category) {
                    ForEach(categories, id: \.self) { item in
                        Text(item.localizedName(for: loc.currentLanguage)).tag(item)
                    }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            if category == .duplicates {
                let p = service.duplicateScanProgress
                Text("\(loc.text("候选", "Candidates")) \(p.candidates) · \(loc.text("复用", "Reused")) \(p.reused) · \(loc.text("跳过", "Skipped")) \(p.skipped) · \(loc.text("失败", "Failed")) \(p.failed) · \(loc.text("已读", "Read")) \(ByteCountFormatter.string(fromByteCount: p.bytesRead, countStyle: .file))")
                    .font(.caption)
                    .help("\(loc.text("打开次数", "Opens")) \(p.opens) · P50 \(String(format: "%.1f", p.medianOpenMilliseconds)) ms · P95 \(String(format: "%.1f", p.p95OpenMilliseconds)) ms")
            }
            if category == .largeFiles && service.unreadableLargeFilePaths > 0 {
                Text("\(loc.text("无法读取的路径", "Unreadable paths")) \(service.unreadableLargeFilePaths)").foregroundStyle(.orange)
            }
            if files.isEmpty && groups.isEmpty {
                Text(loc.text("未发现匹配的项目", "No matches found"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(files) { file in itemRow(file) }
                    ForEach(groups) { group in
                        DisclosureGroup {
                            ForEach(group.files) { file in itemRow(file) }
                        } label: {
                            Text("\(group.files.count) \(loc.text("个文件", "files"))  ·  \(group.files.first?.name ?? "")")
                                .lineLimit(1)
                        }
                    }
                }.listStyle(.inset)
            }
            Text(loc.text("此处仅预览，可在访达中核对原文件。", "Review only. Reveal files in Finder to inspect them."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(22).frame(width: 665, height: 472)
        .onAppear {
            categories = ([CleanerCategory.systemJunk] + SmartCleanerService.fileChecks).filter(service.scannedCategories.contains)
            category = categories.first(where: { $0 != .systemJunk }) ?? .systemJunk
            loadCategory()
        }
        .onChange(of: category) { _ in loadCategory() }
    }

    @MainActor
    private func loadCategory() {
        groups = []
        files = []
        switch category {
        case .systemJunk:
            files = [CleanerCategory.systemCache, .userCache, .oldUpdates, .systemLogs, .userLogs].flatMap { service.filesFor(category: $0) }
        case .duplicates: groups = service.duplicateGroups
        case .similarPhotos: groups = service.similarPhotoGroups
        case .largeFiles: files = service.largeFiles
        default: break
        }
    }

    private func itemRow(_ file: CleanerFileItem) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(file.name).lineLimit(1)
                Text(file.url.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(file.url.path)
            }
            Spacer()
            Text(file.formattedSize).monospacedDigit()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            } label: {
                Image(systemName: "folder")
            }.buttonStyle(.borderless).help(loc.text("在访达中显示", "Reveal in Finder"))
        }
    }
}
