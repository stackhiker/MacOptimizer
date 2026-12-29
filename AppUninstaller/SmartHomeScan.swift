import Foundation

/// Only metadata is read here. File contents are opened by optional checks.
struct SmartHomeScan: Sendable {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tiff"]
    private static let keys: Set<URLResourceKey> = [
        .fileSizeKey, .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey
    ]

    private(set) var large: [CleanerFileItem] = []
    private(set) var photos: [SmartPhotoCandidate] = []
    private(set) var inaccessible = 0

    private mutating func record(_ url: URL, values: URLResourceValues, minimumSize: Int64, includePhotos: Bool) {
        guard values.isSymbolicLink != true, values.isRegularFile == true, let size = values.fileSize else { return }
        if includePhotos && Self.photoExtensions.contains(url.pathExtension.lowercased()),
           ScanResultIgnoreStore.shouldInclude(url) {
            photos.append(SmartPhotoCandidate(url: url, size: Int64(size)))
        }
        guard LargeFileTraversalPolicy.acceptsFile(url, values: values, minimumSize: minimumSize) else { return }
        large.append(CleanerFileItem(
            url: url, name: url.lastPathComponent, size: Int64(size),
            groupId: "large", isDirectory: false, isSelected: false
        ))
    }

    static func collect(
        root: URL, minimumSize: Int64, collectPhotos: Bool,
        stopped: @escaping @Sendable () -> Bool, publish: @escaping @Sendable (String) async -> Void
    ) async -> SmartHomeScan {
        var result = SmartHomeScan()
        let manager = FileManager.default
        guard let children = try? manager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        ) else {
            result.inaccessible = 1
            return result
        }
        var directories: [URL] = []
        for child in children {
            if stopped() { return result }
            guard let values = try? child.resourceValues(forKeys: keys) else {
                result.inaccessible += 1
                continue
            }
            if values.isDirectory == true {
                if !shouldPrune(child, values) { directories.append(child) }
            } else {
                result.record(child, values: values, minimumSize: minimumSize, includePhotos: false)
            }
        }

        await withTaskGroup(of: SmartHomeScan.self) { group in
            var remaining = directories.makeIterator()
            func schedule(_ directory: URL) {
                group.addTask {
                    var partial = SmartHomeScan()
                    let includePhotos = collectPhotos && directory.lastPathComponent == "Pictures"
                    var failures = 0
                    guard let walk = manager.enumerator(
                        at: directory, includingPropertiesForKeys: Array(keys),
                        options: [.skipsHiddenFiles, .skipsPackageDescendants],
                        errorHandler: { _, _ in failures += 1; return !stopped() }
                    ) else {
                        partial.inaccessible = 1
                        return partial
                    }
                    var lastUpdate = Date.distantPast
                    while !stopped(), let url = walk.nextObject() as? URL {
                        if Date().timeIntervalSince(lastUpdate) > 0.15 {
                            await publish(url.path)
                            lastUpdate = Date()
                        }
                        guard let values = try? url.resourceValues(forKeys: keys) else {
                            failures += 1
                            continue
                        }
                        if values.isDirectory == true {
                            if shouldPrune(url, values) { walk.skipDescendants() }
                            continue
                        }
                        partial.record(url, values: values, minimumSize: minimumSize, includePhotos: includePhotos)
                    }
                    partial.inaccessible = failures
                    return partial
                }
            }
            for _ in 0..<min(4, directories.count) {
                if let root = remaining.next() { schedule(root) }
            }
            for await partial in group {
                if stopped() { group.cancelAll(); return }
                result.large.append(contentsOf: partial.large)
                result.photos.append(contentsOf: partial.photos)
                result.inaccessible += partial.inaccessible
                if let root = remaining.next() { schedule(root) }
            }
        }
        result.large.sort { $0.size > $1.size }
        return result
    }

    private static func shouldPrune(_ url: URL, _ values: URLResourceValues) -> Bool {
        LargeFileTraversalPolicy.shouldPrune(url, isDirectory: true,
            isPackage: values.isPackage == true, isSymbolicLink: values.isSymbolicLink == true)
    }
}
