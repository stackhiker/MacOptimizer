import Darwin
import Foundation

/// Matches URLResourceValues.fileSize: count each regular file and the link
/// text of each symlink. Directories contribute only their descendants.
enum AppBundleSize {
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func measure(_ url: URL) -> Int64? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        return measureDirectory(open(url.path, flags), depth: 0)
    }

    private static func measureDirectory(_ fd: Int32, depth: Int) -> Int64? {
        guard fd >= 0 else { return nil }
        guard let directory = fdopendir(fd) else {
            close(fd)
            return nil
        }
        defer { closedir(directory) }

        var total: Int64 = 0
        while !Task.isCancelled {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? total : nil }
            let size = withUnsafePointer(to: &entry.pointee.d_name) { bytes -> Int64? in
                let name = UnsafeRawPointer(bytes).assumingMemoryBound(to: CChar.self)
                if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { return 0 }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    // Bound stack and descriptor use. Unusual trees use the Foundation fallback.
                    guard depth < 64 else { return nil }
                    return measureDirectory(openat(fd, name, flags), depth: depth + 1)
                case S_IFREG, S_IFLNK: return info.st_size
                default: return 0
                }
            }
            guard let size, size >= 0, total <= Int64.max - size else { return nil }
            total += size
        }
        return nil
    }
}
