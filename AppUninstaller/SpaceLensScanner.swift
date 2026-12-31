import Foundation
import SwiftUI
import Darwin

// MARK: - File Node Model
class FileNode: Identifiable, ObservableObject, Hashable {
    let id = UUID()
    let url: URL
    let name: String
    @Published var size: Int64
    @Published var sizePending = false
    let isDirectory: Bool
    @Published var children: [FileNode] = []
    @Published var childrenLoaded: Bool
    @Published var itemCountHint: Int
    weak var parent: FileNode?
    
    // UI Properties
    @Published var isSelected: Bool = false
    
    init(
        url: URL,
        name: String,
        size: Int64,
        isDirectory: Bool,
        childrenLoaded: Bool? = nil,
        itemCountHint: Int = 0
    ) {
        self.url = url
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.childrenLoaded = childrenLoaded ?? !isDirectory
        self.itemCountHint = itemCountHint
    }
    
    var formattedSize: String {
        (sizePending ? "≥ " : "") + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var itemCount: Int {
        childrenLoaded ? children.count : itemCountHint
    }
    
    static func == (lhs: FileNode, rhs: FileNode) -> Bool {
        lhs.id == rhs.id
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct SpaceLensReadIssue: Identifiable {
    enum Reason: CaseIterable { case restricted, permissionDenied, other }

    let path: String
    let code: Int32
    var id: String { path }

    var reason: Reason {
        switch code {
        case EPERM: return .restricted
        case EACCES: return .permissionDenied
        default: return .other
        }
    }
}

// MARK: - Scanner Service
class SpaceLensScanner: ObservableObject {
    @Published var rootNode: FileNode?
    @Published var isScanning = false
    @Published var scanProgress: Double = 0
    @Published var currentPath = ""
    @Published var totalSize: Int64 = 0
    @Published private(set) var scannedItems = 0
    @Published private(set) var readIssues: [SpaceLensReadIssue] = []
    var inaccessiblePaths: [String] { readIssues.map(\.path) }

    private var index = SpaceLensIndex()
    private var pending = Set<FileNode>()

    @MainActor func stopScan() {
        index.cancel()
        index = SpaceLensIndex()
        pending.removeAll()
        rootNode = nil
        readIssues = []
        if isScanning {
            totalSize = 0
            scannedItems = 0
            scanProgress = 0
            isScanning = false
        }
    }

    @MainActor func scan(targetURL: URL? = nil, onReady: ((FileNode) -> Void)? = nil) async {
        guard !Task.isCancelled else { return }
        stopScan()
        let work = SpaceLensIndex(ignored: ScanResultIgnoreStore.shared.ignoredPaths)
        index = work
        isScanning = true
        scanProgress = 0
        totalSize = 0
        scannedItems = 0
        let url = targetURL ?? FileManager.default.homeDirectoryForCurrentUser
        currentPath = url.path

        // A shallow listing is enough to start browsing. Don't wait for any subtree.
        let listing = await work.list(url, isRoot: true)
        guard index === work, isScanning else { return }
        guard !Task.isCancelled else { stopScan(); return }
        let root = FileNode(url: url, name: FileManager.default.displayName(atPath: url.path),
                            size: listing.bytes, isDirectory: true)
        attach(listing.nodes, to: root)
        scannedItems = listing.count
        totalSize = listing.bytes
        rootNode = root
        onReady?(root)

        let updates = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, index === work, isScanning else { return }
                update(root, initial: listing, work: work)
            }
        }
        await work.measure(listing.directories, prefetch: true)
        updates.cancel()
        guard index === work, isScanning else { return }
        guard !Task.isCancelled else { stopScan(); return }
        update(root, initial: listing, work: work)
        readIssues = work.issues
        scanProgress = 1
        isScanning = false
    }

    @MainActor private func update(_ root: FileNode, initial: SpaceLensIndex.Listing, work: SpaceLensIndex) {
        let progress = work.progress
        totalSize = initial.bytes + progress.bytes
        scannedItems = initial.count + progress.count
        root.size = totalSize
        if !progress.path.isEmpty { currentPath = progress.path }
        resolvePending()
    }

    @MainActor func prioritize(_ node: FileNode) {
        if isScanning { index.prioritize(node.url.path) }
    }

    @MainActor private func attach(_ children: [FileNode], to node: FileNode) {
        for child in children {
            child.parent = node
            if child.sizePending { pending.insert(child) }
        }
        node.children = children
        node.childrenLoaded = true
    }

    // Preserve the actual objects the user navigated into while the scan was running.
    @MainActor private func resolvePending() {
        var changed = Set<FileNode>()
        var queue = Array(pending)
        while let node = queue.popLast() {
            guard let summary = index.summary(node.url.path) else { continue }
            if node.size != summary.bytes {
                node.size = summary.bytes
                if let parent = node.parent { changed.insert(parent) }
            }
            guard summary.complete else { continue }
            pending.remove(node)
            node.sizePending = false
            node.itemCountHint = summary.count
            if node.isDirectory, !node.childrenLoaded, let children = summary.children {
                attach(children, to: node)
                queue.append(contentsOf: children.filter(\.sizePending))
            }
        }
        for parent in changed { parent.children.sort { $0.size > $1.size } }
    }

    @MainActor func loadChildren(for node: FileNode) async {
        guard !Task.isCancelled, node.isDirectory, !node.childrenLoaded else { return }
        let work = index
        let listing = await work.list(node.url)
        guard !Task.isCancelled, index === work, !work.cancelled, !node.childrenLoaded else { return }

        // An active walk owns all recursive work. After explicit invalidation only,
        // rebuild missing summaries rather than re-reading cached subtrees.
        if !isScanning {
            let missing = listing.directories.filter { work.summary($0) == nil }
            if !missing.isEmpty { await work.measure(missing, prefetch: false) }
        }
        guard !Task.isCancelled, index === work, !work.cancelled, !node.childrenLoaded else { return }
        attach(listing.nodes, to: node)
        resolvePending()
        readIssues = work.issues
    }

    @MainActor func invalidateCachedSizes() {
        stopScan()
        index = SpaceLensIndex(ignored: ScanResultIgnoreStore.shared.ignoredPaths)
    }
}

/// One index per scan. Workers read metadata only, never file contents. UI nodes are
/// created only for visible listings and a bounded preview of the first two levels.
private final class SpaceLensIndex: @unchecked Sendable {
    struct Listing {
        var directories: [String] = []
        var nodes: [FileNode] = []
        var bytes: Int64 = 0
        var count = 0
    }

    struct Summary {
        let bytes: Int64
        let count: Int
        let children: [FileNode]?
        var complete = true
    }

    private let lock = NSLock()
    private let ignoredNames: Set<String>
    private var stopped = false
    private var sizes: [String: Summary] = [:]
    private var active: [String: Folder] = [:]
    private var priorityPath: String?
    private var failures: [String: Int32] = [:]
    private var totals = (bytes: Int64(0), count: 0, path: "")

    init(ignored: Set<String> = []) {
        ignoredNames = Set(ignored.map { ($0 as NSString).lastPathComponent })
    }

    var cancelled: Bool { lock.withLock { stopped } }
    func cancel() { lock.withLock { stopped = true } }
    var issues: [SpaceLensReadIssue] {
        let snapshot = lock.withLock { failures }
        return snapshot.map { SpaceLensReadIssue(path: $0.key, code: $0.value) }.sorted { $0.path < $1.path }
    }
    var progress: (bytes: Int64, count: Int, path: String) { lock.withLock { totals } }
    func prioritize(_ path: String) { lock.withLock { priorityPath = path } }

    private func takePriority() -> String? {
        lock.withLock {
            defer { priorityPath = nil }
            return priorityPath
        }
    }

    func summary(_ path: String) -> Summary? {
        lock.withLock {
            if let item = active[path] {
                return Summary(bytes: item.bytes, count: item.count, children: nil, complete: false)
            }
            return sizes[path]
        }
    }

    // Only the task-group owner mutates the parent chain. A folder is complete
    // when its last child finishes, so no global path sort or second walk is needed.
    private final class Folder {
        let path: String
        let parent: Folder?
        var outstanding = 0
        var bytes: Int64 = 0
        var count = 0
        var children: [FileNode]?

        init(_ path: String, parent: Folder? = nil) {
            self.path = path
            self.parent = parent
        }
    }

    func measure(_ directories: [String], prefetch: Bool) async {
        var stack = directories.map { Folder($0) }
        var budget = prefetch ? 2048 : 0
        await withTaskGroup(of: (Folder, Listing).self) { group in
            var running = 0
            while !Task.isCancelled && !cancelled {
                // Reorder outstanding work only when the user changes folders.
                if let preferred = takePriority() {
                    let prefix = preferred + "/"
                    _ = stack.partition {
                        $0.path == preferred || $0.path.hasPrefix(prefix) || preferred.hasPrefix($0.path + "/")
                    }
                }
                while running < 4, let folder = stack.popLast() {
                    let limit = folder.parent?.parent == nil ? min(128, budget) : 0
                    group.addTask(priority: .utility) {
                        (folder, self.read(folder.path, limit: limit))
                    }
                    running += 1
                }
                guard let (folder, listing) = await group.next() else { break }
                running -= 1
                guard !Task.isCancelled, !cancelled else { break }
                folder.count = listing.count
                folder.outstanding = listing.directories.count
                if listing.count == listing.nodes.count, budget >= listing.count {
                    folder.children = listing.nodes.sorted { $0.size > $1.size }
                    budget -= listing.count
                }
                for path in listing.directories { stack.append(Folder(path, parent: folder)) }
                lock.withLock {
                    totals.bytes += listing.bytes
                    totals.count += listing.count
                    totals.path = folder.path
                    // Each listing contributes only its direct files. Expose partial
                    // totals for large ancestors while deeper directories are pending.
                    if folder.outstanding > 0 { active[folder.path] = folder }
                    var ancestor: Folder? = folder
                    while let item = ancestor {
                        item.bytes += listing.bytes
                        ancestor = item.parent
                    }
                    var completed: Folder? = folder
                    while let item = completed, item.outstanding == 0 {
                        active[item.path] = nil
                        sizes[item.path] = Summary(bytes: item.bytes, count: item.count, children: item.children)
                        item.parent?.outstanding -= 1
                        completed = item.parent
                    }
                }
            }
            group.cancelAll()
        }
    }

    func list(_ url: URL, isRoot: Bool = false) async -> Listing {
        var listing = read(url.path, limit: .max, isRoot: isRoot)
        listing.nodes.sort { $0.size > $1.size }
        return listing
    }

    private static let skipped: Set<String> = ["/Volumes", "/dev", "/net", "/home", "/cores", "/.vol", "/System/Volumes"]

    private func recordFailure(_ path: String, code: Int32) {
        lock.withLock { failures[path] = code }
    }

    private func read(_ path: String, limit: Int, isRoot: Bool = false) -> Listing {
        var result = Listing()
        guard path != "/System/Volumes", !path.hasPrefix("/System/Volumes/") else { return result }
        // The selected root may be an alias such as /tmp. Never follow links below it.
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (isRoot ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { recordFailure(path, code: errno); return result }
        guard let handle = fdopendir(fd) else {
            recordFailure(path, code: errno)
            close(fd)
            return result
        }
        defer { closedir(handle) }
        let prefix = path == "/" ? "/" : path + "/"
        let checkMounts = path == "/" || path == "/System"
        var visited = 0
        while true {
            if visited % 128 == 0 && (Task.isCancelled || cancelled) { return result }
            visited += 1
            errno = 0
            guard let entry = readdir(handle) else {
                if errno != 0 { recordFailure(path, code: errno) }
                break
            }
            var info = stat()
            let name = withUnsafePointer(to: &entry.pointee.d_name) { bytes -> String? in
                let raw = UnsafeRawPointer(bytes).assumingMemoryBound(to: CChar.self)
                guard let name = String(validatingUTF8: raw) else { recordFailure(path, code: EILSEQ); return nil }
                guard name != ".", name != ".." else { return nil }
                guard fstatat(fd, raw, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    let code = errno
                    recordFailure(prefix + name, code: code)
                    return nil
                }
                return name
            }
            guard let name else { continue }
            if checkMounts && Self.skipped.contains(prefix + name) { continue }
            if ignoredNames.contains(name), !ScanResultIgnoreStore.shouldInclude(URL(fileURLWithPath: prefix + name)) { continue }
            let type = info.st_mode & S_IFMT
            let directory = type == S_IFDIR
            // Darwin reports allocated blocks in 512-byte units, including sparse files.
            let bytes = type == S_IFREG ? Int64(info.st_blocks) * 512 : 0
            if directory { result.directories.append(prefix + name) }
            result.bytes += bytes
            result.count += 1
            guard result.count <= limit else {
                if !result.nodes.isEmpty { result.nodes.removeAll() }
                continue
            }
            let url = URL(fileURLWithPath: prefix + name, isDirectory: directory)
            let package = directory && !isRoot && (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
            let node = FileNode(url: url, name: name, size: bytes, isDirectory: directory && !package)
            node.sizePending = directory
            result.nodes.append(node)
        }
        return result
    }
}
