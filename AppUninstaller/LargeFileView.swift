import SwiftUI
import AppKit

struct LargeFileView: View {
    @Binding var selectedModule: AppModule
    @ObservedObject private var scanner = ScanServiceManager.shared.largeFileScanner
    @ObservedObject private var loc = LocalizationManager.shared
    @State private var root = FileManager.default.homeDirectoryForCurrentUser
    @State private var options = LargeFileScanOptions()
    @State private var largeMiB = "50"
    @State private var showRootWarning = false

    private let mib: Int64 = 1_048_576
    private var threshold: Int64? {
        guard let value = Int64(largeMiB), value > 0, value <= Int64.max / mib else { return nil }
        return value * mib
    }

    var body: some View {
        Group {
            if scanner.isScanning || scanner.isCleaning {
                progressPage
            } else if scanner.hasCompletedScan || scanner.isStopped || scanner.isPartial ||
                        scanner.scanError != nil || !scanner.foundFiles.isEmpty || !scanner.folders.isEmpty {
                LargeFileDetailsSplitView(scanner: scanner)
            } else {
                initialPage
            }
        }
        .onAppear {
            OperationTrackingBridge.shared.attachLarge(scanner)
            root = scanner.rootURL
            options = scanner.options
            largeMiB = String(options.minimumSize / mib)
        }
        .alert(loc.text("请选择文件夹", "Choose a folder"), isPresented: $showRootWarning) {
            Button(loc.text("好", "OK")) {}
        } message: {
            Text(loc.text("不支持扫描整个启动卷。请选择个人文件夹或其他目录。", "The entire startup volume is unavailable. Choose your home folder or another directory."))
        }
    }

    private var initialPage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 42)
            HStack(spacing: 26) {
                VStack(alignment: .leading, spacing: 15) {
                    Text(loc.text("大型和旧文件", "Large and Old Files"))
                        .font(.system(size: 23, weight: .bold))
                    Text(loc.text("一次扫描，分别查看大文件、久未使用的文件和目录占用。", "Scan once to review large files, old files and folder usage."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill").font(.title2).foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(loc.text("扫描范围", "Scan folder")).font(.caption).foregroundStyle(.secondary)
                            Text(root.path).lineLimit(1).truncationMode(.middle).help(root.path)
                        }
                        Spacer()
                        folderMenu
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    filters
                    Text(loc.text("跳过 Library、.git、.Trash、程序包和符号链接。目录统计包含小文件。", "Skips Library, .git, .Trash, packages and symbolic links. Folder totals include small files."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 340)
                artwork.frame(maxWidth: 310, maxHeight: 310)
            }
            .padding(.horizontal, 26)
            Spacer(minLength: 124)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            CleanMyMacBottomActionSlot {
                CircularActionButton(title: loc.text("扫描", "Scan"), gradient: GradientStyles.largeFiles) {
                    guard let threshold else { return }
                    options.minimumSize = threshold
                    let request = options
                    let selected = root
                    Task { await scanner.scan(at: selected, options: request) }
                }
                .disabled(threshold == nil)
            }
        }
    }

    private var folderMenu: some View {
        Menu {
            let home = FileManager.default.homeDirectoryForCurrentUser
            Button(loc.text("个人文件夹", "Home")) { root = home }
            Button(loc.text("下载", "Downloads")) { root = home.appendingPathComponent("Downloads") }
            Button(loc.text("桌面", "Desktop")) { root = home.appendingPathComponent("Desktop") }
            Button(loc.text("文稿", "Documents")) { root = home.appendingPathComponent("Documents") }
            Divider()
            Button(loc.text("选择文件夹或外置卷…", "Choose a Folder or External Volume…")) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.prompt = loc.text("选择", "Select")
                guard panel.runModal() == .OK, let url = panel.url else { return }
                if url.standardizedFileURL.path == "/" { showRootWarning = true }
                else { root = url }
            }
        } label: {
            Text(loc.text("更改", "Change"))
        }
        .fixedSize()
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack {
                Text(loc.text("大文件下限", "Large file minimum"))
                Spacer()
                TextField("MiB", text: $largeMiB).frame(width: 64)
                Menu("MiB") {
                    ForEach([50, 100, 500, 1024], id: \.self) { size in
                        Button("\(size) MiB") { largeMiB = String(size) }
                    }
                }.fixedSize()
            }
            if threshold == nil {
                Text(loc.text("请输入有效的正整数。", "Enter a valid positive whole number."))
                    .foregroundColor(.orange).font(.caption)
            }
            HStack {
                Text(loc.text("久未使用", "Inactive for"))
                Spacer()
                Picker("", selection: $options.oldDays) {
                    ForEach([7, 30, 90, 180, 365], id: \.self) { days in
                        Text(loc.text("≥ \(days) 天", "≥ \(days) days")).tag(days)
                    }
                }.labelsHidden().fixedSize()
                Picker("", selection: $options.oldMinimumSize) {
                    Text(loc.text("不限大小", "Any size")).tag(Int64(0))
                    ForEach([1, 10, 50], id: \.self) { size in
                        Text("≥ \(size) MiB").tag(Int64(size) * mib)
                    }
                }.labelsHidden().fixedSize()
            }
            Toggle(loc.text("包含隐藏项目", "Include hidden items"), isOn: $options.includeHidden)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }

    private var progressPage: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 42)
            artwork.frame(width: 220, height: 220)
            Text(progressTitle).font(.title2.bold())
            Text(scanner.rootURL.path).lineLimit(1).truncationMode(.middle)
            if scanner.isScanning {
                let count = scanner.scannedCount
                let matches = scanner.foundCount
                Text(loc.text("已检查 \(count) 项 · 命中 \(matches) 个文件", "Checked \(count) items · \(matches) matching files")
                     + " · " + ByteCountFormatter.string(fromByteCount: scanner.totalSize, countStyle: .file))
                    .monospacedDigit()
                Text(scanner.scanProgress?.currentPath ?? " ")
                    .lineLimit(1).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView(value: scanner.cleaningProgress).frame(width: 300)
            }
            Spacer(minLength: 126)
        }
        .frame(maxWidth: 550, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .overlay {
            CleanMyMacBottomActionSlot {
                CircularActionButton(title: loc.text("停止", "Stop"), gradient: CircularActionButton.stopGradient) {
                    if scanner.isCleaning { scanner.stopCleaning() }
                    else { scanner.stopScan() }
                }.disabled(scanner.isScanning && scanner.isStopped)
            }
        }
    }

    private var progressTitle: String {
        if scanner.isCleaning { return loc.text("正在移至废纸篓…", "Moving to Trash…") }
        if scanner.isStopped { return loc.text("正在停止…", "Stopping…") }
        return loc.text("正在寻找大型和旧文件…", "Finding Large and Old Files…")
    }

    private var artwork: some View {
        (ScanArtwork.image("large_files_module").map { Image(nsImage: $0) } ?? Image(systemName: "folder.fill"))
            .resizable().scaledToFit()
    }
}
