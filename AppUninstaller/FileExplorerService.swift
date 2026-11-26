import SwiftUI
import UniformTypeIdentifiers
import Darwin

// MARK: - Models

struct ExplorerFileItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modificationDate: Date?
    let creationDate: Date?
    let isHidden: Bool
    
    var formattedSize: String {
        if isDirectory { return "--" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    
    var formattedDate: String {
        guard let date = modificationDate else { return "--" }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
    
    var fileExtension: String {
        url.pathExtension.lowercased()
    }
    
    var icon: NSImage {
        NSWorkspace.shared.icon(forFile: url.path)
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
    
    static func == (lhs: ExplorerFileItem, rhs: ExplorerFileItem) -> Bool {
        lhs.url == rhs.url
    }
}

struct QuickAccessItem: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    let url: URL
}

// MARK: - Service

class FileExplorerService: ObservableObject {
    @Published var currentPath: URL
    @Published var items: [ExplorerFileItem] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published var navigationHistory: [URL] = []
    @Published var historyIndex = -1
    @Published var showHiddenFiles = false
    
    private let fileManager = FileManager.default
    private let moveToTrash: (URL) throws -> Void
    private let loadDirectory: (URL, Bool) throws -> [ExplorerFileItem]
    private var navigationRequest = 0
    
    // 快捷访问位置
    let quickAccessItems: [QuickAccessItem]
    
    init(moveToTrash: @escaping (URL) throws -> Void = {
        try DeletionLogService.shared.trashItem(at: $0, category: "FileExplorer")
    }, loadDirectory: @escaping (URL, Bool) throws -> [ExplorerFileItem] = FileExplorerService.listDirectory) {
        self.moveToTrash = moveToTrash
        self.loadDirectory = loadDirectory
        let home = FileManager.default.homeDirectoryForCurrentUser
        currentPath = home
        
        quickAccessItems = [
            QuickAccessItem(name: "主目录", icon: "house.fill", url: home),
            QuickAccessItem(name: "桌面", icon: "menubar.dock.rectangle", url: home.appendingPathComponent("Desktop")),
            QuickAccessItem(name: "文稿", icon: "doc.fill", url: home.appendingPathComponent("Documents")),
            QuickAccessItem(name: "下载", icon: "arrow.down.circle.fill", url: home.appendingPathComponent("Downloads")),
            QuickAccessItem(name: "应用程序", icon: "square.grid.2x2.fill", url: URL(fileURLWithPath: "/Applications")),
            QuickAccessItem(name: "磁盘根目录", icon: "externaldrive.fill", url: URL(fileURLWithPath: "/")),
        ]
        
        navigateTo(home, addToHistory: true)
    }
    
    private static func listDirectory(at url: URL, showHidden: Bool) throws -> [ExplorerFileItem] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .isHiddenKey]
        let contents = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys),
            options: showHidden ? [] : [.skipsHiddenFiles]
        )
        let items = contents.compactMap { itemURL -> ExplorerFileItem? in
            guard let values = try? itemURL.resourceValues(forKeys: keys) else { return nil }
            return ExplorerFileItem(
                url: itemURL, name: itemURL.lastPathComponent,
                isDirectory: values.isDirectory ?? false,
                size: Int64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate,
                creationDate: values.creationDate,
                isHidden: values.isHidden ?? false
            )
        }
        return items.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func navigateTo(_ url: URL, addToHistory: Bool = true, historyPosition: Int? = nil) {
        navigationRequest += 1
        let request = navigationRequest
        let showHidden = showHiddenFiles
        let loadDirectory = loadDirectory
        isLoading = true
        error = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try loadDirectory(url, showHidden) }
            DispatchQueue.main.async {
                guard let self, self.navigationRequest == request else { return }
                self.isLoading = false
                switch result {
                case .success(let loadedItems):
                    self.currentPath = url
                    self.items = loadedItems
                    if let historyPosition {
                        self.historyIndex = historyPosition
                    } else if addToHistory {
                        if self.historyIndex < self.navigationHistory.count - 1 {
                            self.navigationHistory.removeSubrange((self.historyIndex + 1)...)
                        }
                        self.navigationHistory.append(url)
                        self.historyIndex = self.navigationHistory.count - 1
                    }
                case .failure(let failure):
                    self.error = LocalizationManager.shared.text(
                        "无法访问此目录：\(failure.localizedDescription)",
                        "Cannot access this folder: \(failure.localizedDescription)"
                    )
                }
            }
        }
    }

    func goBack() {
        guard historyIndex > 0 else { return }
        let position = historyIndex - 1
        navigateTo(navigationHistory[position], addToHistory: false, historyPosition: position)
    }

    func goForward() {
        guard historyIndex < navigationHistory.count - 1 else { return }
        let position = historyIndex + 1
        navigateTo(navigationHistory[position], addToHistory: false, historyPosition: position)
    }
    
    func goUp() {
        let parent = currentPath.deletingLastPathComponent()
        navigateTo(parent)
    }
    
    func refresh() {
        navigateTo(currentPath, addToHistory: false)
    }
    
    // MARK: - File Operations
    
    private func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    func createFolder(name: String) throws {
        try validateName(name)
        let newFolderURL = currentPath.appendingPathComponent(name)
        try fileManager.createDirectory(at: newFolderURL, withIntermediateDirectories: false)
        refresh()
    }

    func createFile(name: String) throws {
        try validateName(name)
        let newFileURL = currentPath.appendingPathComponent(name)
        let descriptor = open(newFileURL.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o666)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        close(descriptor)
        refresh()
    }
    
    func deleteItem(_ item: ExplorerFileItem) throws {
        try moveToTrash(item.url)
        refresh()
    }
    
    func renameItem(_ item: ExplorerFileItem, to newName: String) throws {
        try validateName(newName)
        guard newName != item.name else { return }
        let newURL = item.url.deletingLastPathComponent().appendingPathComponent(newName)
        try fileManager.moveItem(at: item.url, to: newURL)
        refresh()
    }
    
    func copyItem(_ item: ExplorerFileItem, to destination: URL) throws {
        let destURL = destination.appendingPathComponent(item.name)
        try fileManager.copyItem(at: item.url, to: destURL)
    }
    
    func moveItem(_ item: ExplorerFileItem, to destination: URL) throws {
        let destURL = destination.appendingPathComponent(item.name)
        try fileManager.moveItem(at: item.url, to: destURL)
        refresh()
    }
    
    func openItem(_ item: ExplorerFileItem) {
        NSWorkspace.shared.open(item.url)
    }
    
    func revealInFinder(_ item: ExplorerFileItem) {
        NSWorkspace.shared.selectFile(item.url.path, inFileViewerRootedAtPath: item.url.deletingLastPathComponent().path)
    }
    
    // MARK: - Utilities
    
    var canGoBack: Bool {
        historyIndex > 0
    }
    
    var canGoForward: Bool {
        historyIndex < navigationHistory.count - 1
    }
    
    var pathComponents: [(String, URL)] {
        var components: [(String, URL)] = []
        var url = currentPath
        
        while url.path != "/" {
            components.insert((url.lastPathComponent, url), at: 0)
            url = url.deletingLastPathComponent()
        }
        components.insert(("/", URL(fileURLWithPath: "/")), at: 0)
        
        return components
    }
}
