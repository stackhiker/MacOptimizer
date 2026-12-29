import SwiftUI
import UniformTypeIdentifiers

struct LargeFileDetailsSplitView: View {
    @ObservedObject var scanner: LargeFileScanner
    @ObservedObject private var loc = LocalizationManager.shared
    @State private var query = LargeFileQuery()
    @State private var results: LargeFileResults?
    @State private var page = LargeFilePage()
    @State private var displayed: Request?
    @State private var selectedBytes: Int64 = 0
    @State private var hiddenCount = 0
    @State private var review: Review?
    @State private var showCoverage = false
    @State private var confirmReset = false

    private struct Request: Equatable {
        let revision: UInt64
        let query: LargeFileQuery
    }

    private struct Review: Identifiable {
        let id = UUID()
        let revision: UInt64
        let files: [FileItem]
        let ids: Set<UUID>
        let visible: Set<UUID>
        let bytes: Int64
    }

    private var request: Request { Request(revision: scanner.resultRevision, query: query) }
    private var isReady: Bool { displayed == request }

    var body: some View {
        let current = request
        VStack(spacing: 12) {
            header
            if let result = scanner.lastDeletionResult { outcome(result) }
            HStack(spacing: 0) {
                sidebar
                Divider()
                VStack(spacing: 8) {
                    toolbar
                    if !isReady {
                        Spacer()
                        ProgressView()
                        Spacer()
                    } else if query.scope == .folders {
                        folderList
                    } else {
                        fileList
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color.black.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
            footer
        }
        .padding(.horizontal, 18)
        .padding(.top, 48)
        .padding(.bottom, 18)
        .task(id: current) { await load(current) }
        .sheet(item: $review) { snapshot in reviewSheet(snapshot) }
        .alert(loc.text("重新选择扫描范围？", "Change the scan folder?"), isPresented: $confirmReset) {
            Button(loc.text("取消", "Cancel"), role: .cancel) {}
            Button(loc.text("重新开始", "Start Over")) { scanner.reset() }
        } message: {
            Text(loc.text("这会清空勾选和当前结果，磁盘上的文件将保留。", "This clears your selection and scan results. Files on disk are kept."))
        }
    }

    @MainActor
    private func load(_ key: Request) async {
        guard key != displayed else { return }
        if !key.query.search.isEmpty {
            do { try await Task.sleep(nanoseconds: 140_000_000) } catch { return }
        }
        guard !Task.isCancelled, key == request else { return }
        let cached = results
        let files = scanner.foundFiles
        let folders = scanner.folders
        let root = scanner.rootURL
        let selected = scanner.selectedFiles
        let worker = Task.detached(priority: .userInitiated) {
            let index: LargeFileResults
            if let cached, cached.revision == key.revision {
                index = cached
            } else {
                index = LargeFileResults(revision: key.revision, files: files, folders: folders)
            }
            let filtered = index.page(key.query, root: root)
            let bytes = selected.reduce(Int64(0)) { $0 + (index.byID[$1]?.size ?? 0) }
            return (index, filtered, filtered.hiddenCount(in: selected), bytes)
        }
        let output = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, key == request else { return }
        results = output.0
        page = output.1
        hiddenCount = output.2
        selectedBytes = output.3
        displayed = key
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                if scanner.selectedFiles.isEmpty { scanner.reset() } else { confirmReset = true }
            } label: {
                Label(loc.text("重新开始", "Start Over"), systemImage: "chevron.left")
            }.buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 4) {
                Text(scanner.rootURL.path).font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(scanner.rootURL.path)
                Text(status).font(.caption).lineLimit(2)
                    .foregroundColor(scanner.isPartial || scanner.isStopped || scanner.scanError != nil ? .orange : .secondary)
            }
            Spacer()
            Button(loc.text("覆盖范围", "Coverage")) { showCoverage = true }
                .popover(isPresented: $showCoverage) { coverage }
        }
    }

    private var status: String {
        if let error = scanner.scanError { return error }
        let checked = scanner.scannedCount
        let unread = scanner.inaccessibleCount
        if scanner.isStopped { return loc.text("已停止 · 仅显示已检查的 \(checked) 项中的结果", "Stopped · Partial results from \(checked) checked items") }
        if scanner.isPartial { return loc.text("部分结果 · \(unread) 项无法读取", "Partial results · \(unread) unreadable items") }
        return loc.text("已检查 \(checked) 项 · \(scanner.foundFiles.count) 个匹配文件", "Checked \(checked) items · \(scanner.foundFiles.count) matching files")
    }

    private var coverage: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(scanner.rootURL.path).font(.headline).textSelection(.enabled)
            Text(status)
            Text(loc.text("匹配项逻辑大小 \(bytes(scanner.totalSize)) · 本地估算 \(bytes(scanner.allocatedSize))",
                          "Matching files: \(bytes(scanner.totalSize)) logical · ≈ \(bytes(scanner.allocatedSize)) on disk"))
            Text(loc.text("隐藏项跳过 \(scanner.skippedHidden) · 程序包 \(scanner.skippedPackages) · 符号链接 \(scanner.skippedLinks)",
                          "Skipped \(scanner.skippedHidden) hidden items · \(scanner.skippedPackages) packages · \(scanner.skippedLinks) symlinks"))
            Text(loc.text("排除目录 \(scanner.skippedExcluded) · 已忽略 \(scanner.skippedIgnored) · 无法读取 \(scanner.inaccessibleCount)",
                          "\(scanner.skippedExcluded) excluded folders · \(scanner.skippedIgnored) ignored · \(scanner.inaccessibleCount) unreadable"))
            Text(loc.text("本地占用按分配字节估算，未知时采用逻辑大小。目录内的硬链接只计一次。列表中的文件大小按路径计算。", "Local usage counts hard links once per folder and falls back to logical size if allocation is unknown. File sizes are per path."))
                .foregroundStyle(.secondary)
            if !scanner.inaccessiblePaths.isEmpty {
                Divider()
                Text(loc.text("未读取的路径样例", "Examples of unreadable paths")).font(.headline)
                ScrollView {
                    Text(scanner.inaccessiblePaths.joined(separator: "\n")).textSelection(.enabled)
                }.frame(maxHeight: 180)
            }
        }.font(.callout).padding(18).frame(width: 400)
    }

    private func outcome(_ result: DeletionResult) -> some View {
        let count = result.successCount
        let size = bytes(result.recoveredSize)
        let message = loc.text("\(count) 项已移至废纸篓 · 逻辑大小 \(size)", "\(count) moved to Trash · Logical size \(size)")
        return HStack {
            VStack(alignment: .leading) {
                if result.wasStopped { Text(loc.text("已停止，未处理的文件已保留。", "Stopped. Pending files were kept.")) }
                Text(message)
                if result.failedCount > 0 {
                    Text(loc.text("\(result.failedCount) 项未移动", "\(result.failedCount) items not moved")
                         + " · " + result.errors.prefix(3).joined(separator: "\n"))
                        .lineLimit(3).help(result.errors.joined(separator: "\n")).foregroundStyle(.orange)
                }
            }
            Spacer()
            Button(loc.text("复制摘要", "Copy Summary")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message, forType: .string)
            }
            Button(loc.text("关闭", "Dismiss")) { scanner.lastDeletionResult = nil }
        }.font(.caption).padding(9).background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(LargeFileQuery.Scope.allCases, id: \.self) { scope in
                    Button {
                        query = LargeFileQuery(scope)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title(scope)).font(.headline)
                            if scope != .folders, let summary = results?.summary(scope) {
                                Text("\(summary.count) · \(bytes(summary.bytes))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                        .background(query.scope == scope ? Color.cyan.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if query.scope != .folders && query.folder == nil {
                    Divider().padding(.vertical, 4)
                    ForEach(LargeFileQuery.Kind.allCases, id: \.self) { kind in
                        if let summary = results?.summary(query.scope, kind: kind), summary.count > 0 {
                            Button {
                                query.kind = kind
                            } label: {
                                HStack {
                                    Text(title(kind))
                                    Spacer()
                                    Text(bytes(summary.bytes)).font(.caption2)
                                }
                                .padding(.horizontal, 8).frame(height: 25)
                                .contentShape(Rectangle())
                                .foregroundColor(query.kind == kind ? .cyan : .secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(10)
        }
        .frame(width: 175)
    }

    private func title(_ scope: LargeFileQuery.Scope) -> String {
        let options = scanner.options
        switch scope {
        case .large: return loc.text("大文件", "Large Files") + " ≥ \(options.minimumSize / 1_048_576) MiB"
        case .old: return loc.text("久未使用", "Inactive") + loc.text(" ≥ \(options.oldDays) 天", " ≥ \(options.oldDays)d")
        case .unknown: return loc.text("日期未知", "Date Unknown")
        case .folders: return loc.text("目录占用", "Folder Usage")
        }
    }

    private func title(_ kind: LargeFileQuery.Kind) -> String {
        switch kind {
        case .all: return loc.text("全部", "All")
        case .archive: return loc.text("存档", "Archives")
        case .picture: return loc.text("图片", "Pictures")
        case .document: return loc.text("文稿", "Documents")
        case .movie: return loc.text("视频", "Movies")
        case .music: return loc.text("音乐", "Music")
        case .other: return loc.text("其他", "Others")
        case .small: return "< 500 MiB"
        case .medium: return "500 MiB–1 GiB"
        case .huge: return "> 1 GiB"
        }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(loc.text("搜索名称", "Search names"), text: $query.search)
                    .textFieldStyle(.roundedBorder)
                if query.scope != .folders {
                    Picker("", selection: $query.order) {
                        Text(loc.text("文件大小", "File size")).tag(LargeFileQuery.Order.size)
                        Text(loc.text("本地占用", "On disk")).tag(LargeFileQuery.Order.allocated)
                        Text(loc.text("最近活动", "Last activity")).tag(LargeFileQuery.Order.activity)
                        Text(loc.text("名称", "Name")).tag(LargeFileQuery.Order.name)
                    }.labelsHidden().fixedSize()
                    Button { query.reversed.toggle() } label: {
                        let ascending = query.order == .activity || query.order == .name
                        Image(systemName: ascending != query.reversed ? "arrow.up" : "arrow.down")
                    }.help(loc.text("反向排序", "Reverse sort"))
                }
            }
            if let folder = query.folder {
                HStack {
                    Button {
                        let parent = query.scope == .folders ? folder.deletingLastPathComponent() : folder
                        query = LargeFileQuery(.folders, folder: parent.path == scanner.rootURL.path ? nil : parent)
                    } label: { Image(systemName: "chevron.left") }
                    Text(folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
                }
            }
            Text(hint).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if query.scope == .folders, query.folder == nil, let root = scanner.rootSummary {
                Text(loc.text("扫描范围合计 \(root.fileCount) 个文件 · 大小 \(bytes(root.size)) · 本地约 \(bytes(root.allocatedSize))",
                              "Entire scan folder: \(root.fileCount) files · Size \(bytes(root.size)) · ≈ \(bytes(root.allocatedSize)) on disk"))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var hint: String {
        switch query.scope {
        case .large: return loc.text("按逻辑大小筛选。每行同时显示最近活动与本地占用。", "Filtered by logical size. Each row includes last activity and local usage.")
        case .old:
            let lower = scanner.options.oldMinimumSize / 1_048_576
            return loc.text("≥ \(lower) MiB · 以访问和修改日期中较晚者为准。请自行确认是否仍需保留。", "≥ \(lower) MiB · Uses the later of access and modification dates. Review before removing.")
        case .unknown: return loc.text("未取得访问或修改日期，无法判断闲置时间。", "No access or modification date is available.")
        case .folders: return loc.text("按本地占用估算排序，含小文件。点目录逐层查看，只有文件可以勾选。", "Estimated local usage includes small files. Open a folder to explore. Only files can be selected.")
        }
    }

    @ViewBuilder private var fileList: some View {
        if page.files.isEmpty {
            empty
        } else {
            List(page.files) { file in
                LargeFileItemRow(file: file, isSelected: scanner.selectedFiles.contains(file.id), onToggle: {
                    guard isReady else { return }
                    if scanner.selectedFiles.remove(file.id) != nil { selectedBytes -= file.size }
                    else { scanner.selectedFiles.insert(file.id); selectedBytes += file.size }
                }, onIgnore: { scanner.ignore(file) })
                .listRowInsets(EdgeInsets(top: 5, leading: 4, bottom: 5, trailing: 4))
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "folder").font(.title)
            Text(loc.text("当前范围没有匹配项", "No matches in this view"))
            if query.scope != .folders && scanner.rootSummary != nil {
                Button(loc.text("查看目录占用", "View Folder Usage")) { query = LargeFileQuery(.folders) }
            }
        }
        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var folderList: some View {
        if page.folders.isEmpty {
            Text(query.search.isEmpty ? loc.text("没有包含文件的子目录", "No subfolders containing files")
                 : loc.text("没有匹配的子目录", "No matching subfolders"))
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(page.folders) { folder in
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill").foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(folder.url.lastPathComponent).lineLimit(1).help(folder.url.path)
                        Text(loc.text("\(folder.fileCount) 个文件 · 大小 \(bytes(folder.size))", "\(folder.fileCount) files · Size \(bytes(folder.size))"))
                        Text(loc.text("久未使用 \(folder.oldCount) 个 · \(bytes(folder.oldSize))", "\(folder.oldCount) old files · \(bytes(folder.oldSize))"))
                            .foregroundStyle(.secondary)
                        if let child = results?.largestChild(of: folder.url) {
                            Text(loc.text("最大子目录 ", "Largest child ") + child.url.lastPathComponent)
                                .lineLimit(1).foregroundStyle(.secondary)
                        }
                    }.font(.caption)
                    Spacer()
                    Text("≈ \(bytes(folder.allocatedSize))").monospacedDigit()
                    Menu {
                        Button(loc.text("查看大文件", "Show Large Files")) { query = LargeFileQuery(.large, folder: folder.url) }
                        Button(loc.text("查看久未使用", "Show Old Files")) { query = LargeFileQuery(.old, folder: folder.url) }
                        Button(loc.text("在访达中显示", "Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([folder.url])
                        }
                    } label: { Image(systemName: "ellipsis.circle") }.fixedSize()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if results?.largestChild(of: folder.url) != nil { query = LargeFileQuery(.folders, folder: folder.url) }
                    else { NSWorkspace.shared.open(folder.url) }
                }
                .listRowBackground(Color.clear)
            }.listStyle(.plain).scrollContentBackground(.hidden)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if query.scope != .folders {
                Button(loc.text("全选可见项", "Select visible")) { setVisible(true) }
                Button(loc.text("取消可见项", "Deselect visible")) { setVisible(false) }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(loc.text("已选 \(scanner.selectedFiles.count) 项", "\(scanner.selectedFiles.count) selected") + " · " + bytes(selectedBytes))
                if hiddenCount > 0 {
                    Text(loc.text("\(hiddenCount) 项在当前筛选外", "\(hiddenCount) outside this filter")).foregroundStyle(.orange)
                }
            }.font(.caption)
            Button(loc.text("复核已选项…", "Review Selection…")) {
                guard let results else { return }
                let selected = scanner.selectedFiles
                review = Review(revision: scanner.resultRevision, files: selected.compactMap { results.byID[$0] },
                                ids: selected, visible: page.ids, bytes: selectedBytes)
            }
            .buttonStyle(.borderedProminent)
            .disabled(scanner.selectedFiles.isEmpty)
        }
        .disabled(!isReady)
    }

    private func setVisible(_ select: Bool) {
        let ids = page.selectingVisible(select, in: scanner.selectedFiles)
        guard let results else { return }
        selectedBytes = ids.reduce(Int64(0)) { $0 + (results.byID[$1]?.size ?? 0) }
        scanner.selectedFiles = ids
    }

    private func reviewSheet(_ snapshot: Review) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(loc.text("复核已选文件", "Review Selected Files")).font(.title2.bold())
            Text(loc.text("共 \(snapshot.files.count) 项，其中 \(hiddenCount) 项在筛选外", "\(snapshot.files.count) files, including \(hiddenCount) outside the filter")
                 + " · " + bytes(snapshot.bytes))
            List(snapshot.files) { file in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if !snapshot.visible.contains(file.id) {
                            Text(loc.text("筛选外", "Outside filter")).foregroundStyle(.orange)
                        }
                        if file.isCloudPlaceholder {
                            Text(loc.text("云端占位文件", "Cloud placeholder")).foregroundStyle(.orange)
                        }
                        Text(file.name).lineLimit(1)
                        Spacer()
                        Text(file.formattedSize)
                    }
                    Text(file.url.path).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(loc.text("文件将移至废纸篓，仍会占用磁盘空间。已更改的文件将跳过。", "Files in Trash still occupy space. Changed files will be skipped."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(loc.text("取消", "Cancel")) { review = nil }.keyboardShortcut(.cancelAction)
                Button(loc.text("移至废纸篓", "Move to Trash"), role: .destructive) {
                    review = nil
                    Task { _ = await scanner.deleteItems(snapshot.ids) }
                }
                .disabled(scanner.resultRevision != snapshot.revision || scanner.selectedFiles != snapshot.ids ||
                          snapshot.files.count != snapshot.ids.count)
            }
        }.padding(22).frame(width: 590, height: 480)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private struct LargeFileItemRow: View {
    let file: FileItem
    let isSelected: Bool
    let onToggle: () -> Void
    let onIgnore: () -> Void
    @ObservedObject private var loc = LocalizationManager.shared

    // File-type icons don't require accessing or downloading file contents.
    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 96
        return cache
    }()

    private var icon: NSImage {
        let key = file.type as NSString
        if let image = Self.icons.object(forKey: key) { return image }
        let type = UTType(filenameExtension: file.type) ?? .data
        let image = NSWorkspace.shared.icon(for: type)
        Self.icons.setObject(image, forKey: key)
        return image
    }

    var body: some View {
        if file.isCloudPlaceholder {
            // Quick Look can request a download for an evicted cloud file.
            row.contextMenu {
                Button(loc.text("在访达中显示", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([file.url])
                }
                Button(loc.text("忽略", "Ignore")) {
                    ScanResultIgnoreStore.shared.ignore(file.url)
                    onIgnore()
                }
            }
        } else {
            row.scanResultContextMenu(isSelected: isSelected, displayName: file.name, url: file.url,
                                      onToggleSelection: onToggle, onIgnore: onIgnore)
        }
    }

    private var row: some View {
        Button(action: onToggle) {
            HStack(spacing: 9) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .cyan : .secondary)
                Image(nsImage: icon).resizable().frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(file.name).font(.callout).lineLimit(1)
                        if file.isHardLink { Image(systemName: "link").help(loc.text("硬链接", "Hard link")) }
                        if file.isCloudPlaceholder { Image(systemName: "icloud").help(loc.text("云端占位文件", "Cloud placeholder")) }
                    }
                    Text(file.url.path).lineLimit(1).truncationMode(.middle)
                    Text(file.type + " · " + activity).lineLimit(1)
                }.font(.caption)
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(file.formattedSize)
                    Text(loc.text("本地 ", "Local ") + (file.allocatedSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"))
                        .font(.caption).foregroundStyle(.secondary)
                }.fixedSize()
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file.url.path)
    }

    private var activity: String {
        guard let date = file.lastActivity else { return loc.text("日期未知", "Date unknown") }
        let label: String
        if file.accessDate == nil { label = loc.text("仅知修改时间", "Modified only") }
        else if file.modifiedDate == date { label = loc.text("上次修改", "Modified") }
        else { label = loc.text("上次访问", "Accessed") }
        return label + " " + date.formatted(date: .abbreviated, time: .omitted)
    }
}
