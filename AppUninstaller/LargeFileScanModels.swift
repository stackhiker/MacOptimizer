import Foundation
import Darwin

struct LargeFileScanOptions: Equatable, Sendable {
    var minimumSize: Int64 = 50 * 1024 * 1024
    var oldDays = 180
    var oldMinimumSize: Int64 = 1024 * 1024
    var includeHidden = true

    func cutoff(at date: Date) -> Date {
        Calendar.current.date(byAdding: .day, value: -max(1, oldDays), to: date) ?? .distantPast
    }
}

/// Captured without opening the file. Reading a file, or moving a different
/// link to its inode, must not by itself invalidate another selected link.
struct LargeFileIdentity: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    let key: Key
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let birthSeconds: Int
    let birthNanos: Int
    let isHardLink: Bool
    let isCloudPlaceholder: Bool

    init?(_ url: URL) {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        key = Key(device: info.st_dev, inode: info.st_ino)
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
        isHardLink = info.st_nlink > 1
        isCloudPlaceholder = (info.st_flags & UInt32(SF_DATALESS)) != 0
    }

    func stillMatches(_ url: URL) -> Bool {
        guard let current = LargeFileIdentity(url) else { return false }
        return key == current.key && size == current.size &&
            modifiedSeconds == current.modifiedSeconds && modifiedNanos == current.modifiedNanos &&
            birthSeconds == current.birthSeconds && birthNanos == current.birthNanos
    }
}

struct FileItem: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let name: String
    let size: Int64
    let type: String
    let accessDate: Date?
    let modifiedDate: Date?
    let allocatedSize: Int64?
    let isLarge: Bool
    let isOld: Bool
    let identity: LargeFileIdentity?

    var isHardLink: Bool { identity?.isHardLink == true }
    var isCloudPlaceholder: Bool { identity?.isCloudPlaceholder == true }
    var lastActivity: Date? { Self.latestActivity(accessDate, modifiedDate) }

    static func latestActivity(_ access: Date?, _ modification: Date?) -> Date? {
        guard let access else { return modification }
        guard let modification else { return access }
        return max(access, modification)
    }

    init(url: URL, name: String, size: Int64, type: String, accessDate: Date?,
         modifiedDate: Date? = nil, allocatedSize: Int64? = nil, isLarge: Bool = true,
         isOld: Bool = false, identity: LargeFileIdentity? = nil) {
        self.url = url
        self.name = name
        self.size = size
        self.type = type
        self.accessDate = accessDate
        self.modifiedDate = modifiedDate
        self.allocatedSize = allocatedSize
        self.isLarge = isLarge
        self.isOld = isOld
        self.identity = identity
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// Logical size and counts describe paths. Allocation counts a hard-linked
/// inode once within this subtree, falling back to logical size if unavailable.
struct LargeFolderSummary: Identifiable, Sendable {
    let id: String
    var url: URL { URL(fileURLWithPath: id, isDirectory: true) }
    private(set) var size: Int64 = 0
    private(set) var allocatedSize: Int64 = 0
    private(set) var fileCount = 0
    private(set) var oldSize: Int64 = 0
    private(set) var oldCount = 0
    private var links: [LargeFileIdentity.Key: (count: Int, bytes: Int64)] = [:]

    init(id: String) { self.id = id }

    private mutating func updateLink(_ key: LargeFileIdentity.Key, bytes: Int64, delta: Int) {
        let previous = links[key]
        let count = (previous?.count ?? 0) + delta
        if count > 0 {
            if previous == nil { allocatedSize += bytes }
            links[key] = (count, previous?.bytes ?? bytes)
        } else if let previous {
            allocatedSize -= previous.bytes
            links[key] = nil
        }
    }

    mutating func add(size: Int64, allocated: Int64?, old: Bool, identity: LargeFileIdentity?, delta: Int = 1) {
        let bytes = allocated ?? size
        fileCount += delta
        self.size += Int64(delta) * size
        if old {
            oldCount += delta
            oldSize += Int64(delta) * size
        }
        if let identity, identity.isHardLink {
            updateLink(identity.key, bytes: bytes, delta: delta)
        } else {
            allocatedSize += Int64(delta) * bytes
        }
    }

    mutating func add(_ file: FileItem, delta: Int = 1) {
        add(size: file.size, allocated: file.allocatedSize, old: file.isOld, identity: file.identity, delta: delta)
    }

    mutating func merge(_ other: Self) {
        fileCount += other.fileCount
        size += other.size
        oldCount += other.oldCount
        oldSize += other.oldSize
        allocatedSize += other.allocatedSize
        for (key, link) in other.links {
            allocatedSize -= link.bytes
            updateLink(key, bytes: link.bytes, delta: link.count)
        }
    }
}
