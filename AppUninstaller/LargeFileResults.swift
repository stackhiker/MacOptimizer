import Foundation

/// A query is local to the current scan. Changing filters never mutates the
/// scanner's selection or requires another directory enumeration.
struct LargeFileQuery: Equatable, Sendable {
    enum Scope: CaseIterable, Sendable { case large, old, unknown, folders }
    enum Order: CaseIterable, Sendable { case size, allocated, activity, name }
    enum Kind: CaseIterable, Sendable {
        case all, archive, document, movie, music, picture, other, small, medium, huge

        init(size: Int64) {
            if size > 1_073_741_824 { self = .huge }
            else if size >= 524_288_000 { self = .medium }
            else { self = .small }
        }

        init(_ type: String) {
            switch type.lowercased() {
            case "zip", "rar", "7z", "tar", "gz", "dmg", "iso", "pkg": self = .archive
            case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md": self = .document
            case "mp4", "mov", "avi", "mkv", "m4v": self = .movie
            case "mp3", "wav", "aac", "flac", "m4a": self = .music
            case "jpg", "jpeg", "png", "gif", "heic", "heif", "tiff", "bmp", "svg": self = .picture
            default: self = .other
            }
        }
    }

    var scope: Scope
    var kind: Kind = .all
    var search = ""
    var order: Order
    var reversed = false
    var folder: URL?

    init(_ scope: Scope = .large, folder: URL? = nil) {
        self.scope = scope
        self.folder = folder
        switch scope {
        case .large, .unknown: order = .size
        case .old: order = .activity
        case .folders: order = .allocated
        }
    }

    func precedes(_ lhs: FileItem, _ rhs: FileItem) -> Bool {
        let a = reversed ? rhs : lhs
        let b = reversed ? lhs : rhs
        switch order {
        case .size:
            if a.size != b.size { return a.size > b.size }
        case .allocated:
            if let left = a.allocatedSize, let right = b.allocatedSize {
                if left != right { return left > right }
            } else if lhs.allocatedSize != rhs.allocatedSize {
                return lhs.allocatedSize != nil
            }
        case .activity:
            if let left = a.lastActivity, let right = b.lastActivity {
                if left != right { return left < right }
            } else if lhs.lastActivity != rhs.lastActivity {
                return lhs.lastActivity != nil
            }
        case .name:
            if a.name != b.name { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
        }
        return a.url.path < b.url.path
    }
}

struct LargeFilePage: Sendable {
    var files: [FileItem] = []
    var folders: [LargeFolderSummary] = []
    var ids: Set<UUID> = []

    func selectingVisible(_ select: Bool, in selection: Set<UUID>) -> Set<UUID> {
        select ? selection.union(ids) : selection.subtracting(ids)
    }

    func hiddenCount(in selection: Set<UUID>) -> Int {
        selection.count - selection.intersection(ids).count
    }
}

/// Built once per scan revision off the main actor. Scope totals intentionally
/// overlap. A file may be both large and old, but it has one selection ID.
struct LargeFileResults: Sendable {
    struct Totals: Sendable {
        var count = 0
        var bytes: Int64 = 0
        mutating func add(_ file: FileItem) {
            count += 1
            bytes += min(Int64.max - bytes, max(0, file.size))
        }
    }

    let revision: UInt64
    private var files: [LargeFileQuery.Scope: [FileItem]] = [:]
    private var kinds: [UUID: LargeFileQuery.Kind] = [:]
    private var totals: [LargeFileQuery.Scope: [LargeFileQuery.Kind: Totals]] = [:]
    private var subfolders: [String: [LargeFolderSummary]] = [:]
    private(set) var byID: [UUID: FileItem] = [:]

    init(revision: UInt64, files: [FileItem], folders: [LargeFolderSummary]) {
        self.revision = revision
        for file in files {
            if Task.isCancelled { return }
            byID[file.id] = file
            let kind = LargeFileQuery.Kind(file.type)
            kinds[file.id] = kind
            if file.isLarge { add(file, kind, to: .large) }
            if file.isOld { add(file, kind, to: .old) }
            if file.lastActivity == nil { add(file, kind, to: .unknown) }
        }
        // The scanner already orders candidates by descending logical size.
        self.files[.old]?.sort(by: LargeFileQuery(.old).precedes)
        for folder in folders {
            if Task.isCancelled { return }
            subfolders[folder.url.deletingLastPathComponent().path, default: []].append(folder)
        }
        for parent in Array(subfolders.keys) {
            guard !Task.isCancelled else { return }
            subfolders[parent]?.sort {
                if $0.allocatedSize != $1.allocatedSize { return $0.allocatedSize > $1.allocatedSize }
                if $0.size != $1.size { return $0.size > $1.size }
                return $0.id < $1.id
            }
        }
    }

    private mutating func add(_ file: FileItem, _ kind: LargeFileQuery.Kind, to scope: LargeFileQuery.Scope) {
        files[scope, default: []].append(file)
        totals[scope, default: [:]][.all, default: Totals()].add(file)
        totals[scope, default: [:]][kind, default: Totals()].add(file)
        totals[scope, default: [:]][.init(size: file.size), default: Totals()].add(file)
    }

    func summary(_ scope: LargeFileQuery.Scope, kind: LargeFileQuery.Kind = .all) -> Totals {
        totals[scope]?[kind] ?? Totals()
    }

    func largestChild(of folder: URL) -> LargeFolderSummary? {
        subfolders[folder.path]?.first
    }

    func page(_ query: LargeFileQuery, root: URL) -> LargeFilePage {
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.scope == .folders {
            let children = subfolders[(query.folder ?? root).path] ?? []
            return LargeFilePage(folders: search.isEmpty ? children : children.filter {
                $0.url.lastPathComponent.localizedCaseInsensitiveContains(search)
            })
        }
        let prefix = query.folder.map { $0.path + "/" }
        var matching = files[query.scope] ?? []
        if query.kind != .all || !search.isEmpty || prefix != nil {
            matching = matching.filter { item in
                guard !Task.isCancelled else { return false }
                if query.kind != .all, kinds[item.id] != query.kind,
                   LargeFileQuery.Kind(size: item.size) != query.kind { return false }
                if let prefix, !item.url.path.hasPrefix(prefix) { return false }
                return search.isEmpty || item.name.localizedCaseInsensitiveContains(search)
            }
        }
        if !Task.isCancelled, query.order != LargeFileQuery(query.scope).order || query.reversed {
            matching.sort(by: query.precedes)
        }
        return LargeFilePage(files: matching, ids: Set(matching.map(\.id)))
    }
}
