import Darwin
import Foundation

enum DuplicateScanMode: String, CaseIterable, Sendable {
    case recommended, full

    private static let excludedDirectories: Set<String> = [
        "node_modules", "vendor", "Pods", "DerivedData", "build", "dist", "target", "__pycache__"
    ]

    func skipsDirectory(_ name: String) -> Bool {
        self == .recommended && Self.excludedDirectories.contains(name)
    }

    func includes(size: Int64) -> Bool {
        self == .recommended ? size >= 1_048_576 : size > 1_024
    }
}

enum DuplicateScanPhase: Sendable {
    case enumerating, filtering, verifying, grouping, finished
}

struct DuplicateScanProgress: Sendable {
    var phase: DuplicateScanPhase = .enumerating
    var phaseStartedAt = Date()
    var path = ""
    var enumerated = 0
    var candidates = 0
    var candidateBytes: Int64 = 0
    var processed = 0
    var total = 0
    var skipped = 0
    var failed = 0
    var reused = 0
    var bytesRead: Int64 = 0
    var opens = 0
    var medianOpenMilliseconds: Double = 0
    var p95OpenMilliseconds: Double = 0

    var fraction: Double {
        let part = total > 0 ? Double(processed) / Double(total) : 0
        switch phase {
        case .enumerating: return 0
        case .filtering: return 0.25 + part * 0.23
        case .verifying: return 0.48 + part * 0.47
        case .grouping: return 0.95 + part * 0.05
        case .finished: return 1
        }
    }
}

/// Workers only update counters. UI snapshots are sampled at 5 Hz and at phase
/// boundaries, including when a single large file takes several seconds to read.
private final class DuplicateScanCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var state = DuplicateScanProgress()
    private var lastURL: URL?
    private var openTimes: [Double] = []

    func record(_ url: URL? = nil, _ update: (inout DuplicateScanProgress) -> Void = { _ in }) {
        lock.lock()
        defer { lock.unlock() }
        if let url { lastURL = url }
        update(&state)
    }

    func opened(milliseconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        // Only retain the last 256 open latencies, never the paths.
        if openTimes.count < 256 { openTimes.append(milliseconds) }
        else { openTimes[state.opens % 256] = milliseconds }
        state.opens += 1
    }

    func snapshot() -> DuplicateScanProgress {
        lock.lock()
        var value = state
        let url = lastURL
        let samples = openTimes
        lock.unlock()
        value.path = url?.path ?? ""
        if !samples.isEmpty {
            let sorted = samples.sorted()
            value.medianOpenMilliseconds = sorted[(sorted.count - 1) / 2]
            value.p95OpenMilliseconds = sorted[(sorted.count * 95 - 1) / 100]
        }
        return value
    }

    func begin(_ phase: DuplicateScanPhase, total: Int) {
        lock.lock()
        defer { lock.unlock() }
        state.phase = phase
        state.phaseStartedAt = Date()
        state.total = total
        state.processed = 0
        lastURL = nil
    }
}

private struct DuplicateFileVersion: Hashable, Sendable {
    struct Identity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    let identity: Identity
    let size: Int64
    let modified: Int
    let modifiedNanos: Int
    let changed: Int
    let changedNanos: Int

    init(_ info: stat) {
        identity = Identity(device: info.st_dev, inode: info.st_ino)
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }

    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && self == DuplicateFileVersion(info)
    }
}

private struct DuplicateCandidate: Sendable {
    let url: URL
    let version: DuplicateFileVersion

    func isCurrent() -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && version.matches(info)
    }
}

/// A cached fingerprint may eliminate a non-match. No cache hit can establish
/// that two files are duplicates, even if a previous scan read them in full.
private final class DuplicateFingerprintCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DuplicateFileVersion: Data] = [:]
    private var mode: DuplicateScanMode?

    func prepare(for mode: DuplicateScanMode) {
        lock.lock()
        defer { lock.unlock() }
        if self.mode != mode {
            entries.removeAll()
            self.mode = mode
        }
    }

    subscript(version: DuplicateFileVersion) -> Data? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return entries[version]
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= 8_192 { entries.remove(at: entries.startIndex) }
            entries[version] = newValue
        }
    }
}

struct DuplicateFileScanner: Sendable {
    private let cache = DuplicateFingerprintCache()
    private static let sampleSize = 64 * 1024
    private struct Fingerprint: Hashable, Sendable {
        let size: Int64
        let digest: Data
    }
    private struct Match: Sendable {
        let file: DuplicateCandidate
        let fingerprint: Fingerprint
        let verified: Bool
    }

    /// A cancelled scan returns nil. Results are never partially published.
    func scan(roots: [URL], mode: DuplicateScanMode,
              shouldCancel: @escaping @Sendable () -> Bool = { false },
              progress: @escaping @MainActor (DuplicateScanProgress) -> Void = { _ in }) async -> [DuplicateGroup]? {
        let cancelled: @Sendable () -> Bool = { Task.isCancelled || shouldCancel() }
        guard !cancelled() else { return nil }
        cache.prepare(for: mode)
        let counters = DuplicateScanCounters()
        let reporter = Task { @MainActor in
            while !cancelled() {
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                if !cancelled() { progress(counters.snapshot()) }
            }
        }
        defer { reporter.cancel() }

        let candidates = await collect(roots: roots, mode: mode, counters: counters, cancelled: cancelled)
        guard !cancelled() else { return nil }
        counters.begin(.filtering, total: candidates.count)
        await progress(counters.snapshot())
        let filtered = await hash(candidates, filtering: true, counters: counters, cancelled: cancelled)
        guard !cancelled() else { return nil }

        var verified: [Fingerprint: [DuplicateCandidate]] = [:]
        var pending: [DuplicateCandidate] = []
        for (key, matches) in filtered where matches.count > 1 {
            if cancelled() { return nil }
            for match in matches {
                if cancelled() { return nil }
                if match.verified { verified[key, default: []].append(match.file) }
                else { pending.append(match.file) }
            }
        }

        counters.begin(.verifying, total: pending.count)
        await progress(counters.snapshot())
        let full = await hash(pending, filtering: false, counters: counters, cancelled: cancelled)
        guard !cancelled() else { return nil }
        for (key, matches) in full {
            verified[key, default: []].append(contentsOf: matches.map(\.file))
        }

        counters.begin(.grouping, total: verified.count)
        await progress(counters.snapshot())
        var groups: [DuplicateGroup] = []
        for (key, files) in verified {
            if cancelled() { return nil }
            defer { counters.record { $0.processed += 1 } }
            guard files.count > 1 else { continue }
            let hash = key.digest.map { String(format: "%02x", $0) }.joined()
            var items: [CleanerFileItem] = []
            for file in files {
                if cancelled() { return nil }
                guard file.isCurrent() else {
                    counters.record { $0.failed += 1 }
                    continue
                }
                items.append(CleanerFileItem(url: file.url, name: file.url.lastPathComponent,
                    size: key.size, groupId: hash, isDirectory: false, isSelected: false))
            }
            guard items.count > 1 else { continue }
            // Keep the same first copy regardless of worker completion order.
            items.sort { $0.canonicalPath < $1.canonicalPath }
            groups.append(DuplicateGroup(hash: hash, files: items))
        }
        groups.sort {
            let left = $0.wastedSize
            let right = $1.wastedSize
            return left == right ? $0.hash < $1.hash : left > right
        }
        guard !cancelled() else { return nil }
        counters.begin(.finished, total: 0)
        await progress(counters.snapshot())
        return cancelled() ? nil : groups
    }

    private func collect(roots: [URL], mode: DuplicateScanMode, counters: DuplicateScanCounters,
                         cancelled: @escaping @Sendable () -> Bool) async -> [DuplicateCandidate] {
        var sizes: [Int64: [DuplicateCandidate]] = [:]
        var seen = Set<DuplicateFileVersion.Identity>()
        await withTaskGroup(of: [DuplicateCandidate].self) { group in
            var directories = CleanupFileSystem.uniqueRoots(roots).makeIterator()
            func enqueue() {
                guard !cancelled(), let root = directories.next() else { return }
                group.addTask {
                    var files: [DuplicateCandidate] = []
                    guard !cancelled(), let entries = FileManager.default.enumerator(
                        at: root, includingPropertiesForKeys: [],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants],
                        errorHandler: { url, _ in
                            counters.record(url) { $0.failed += 1 }
                            return !cancelled()
                        }
                    ) else {
                        counters.record(root) { $0.failed += 1 }
                        return []
                    }
                    while let url = entries.nextObject() as? URL {
                        if cancelled() { break }
                        var info = stat()
                        counters.record(url) { $0.enumerated += 1 }
                        guard lstat(url.path, &info) == 0 else {
                            counters.record { $0.failed += 1 }
                            continue
                        }
                        let kind = info.st_mode & S_IFMT
                        if (mode == .recommended && info.st_flags & UInt32(SF_DATALESS) != 0) ||
                            (kind == S_IFDIR && mode.skipsDirectory(url.lastPathComponent)) {
                            if kind == S_IFDIR { entries.skipDescendants() }
                            counters.record { $0.skipped += 1 }
                            continue
                        }
                        guard kind == S_IFREG else { continue }
                        guard mode.includes(size: info.st_size), ScanResultIgnoreStore.shouldInclude(url) else {
                            counters.record { $0.skipped += 1 }
                            continue
                        }
                        files.append(DuplicateCandidate(url: url, version: DuplicateFileVersion(info)))
                    }
                    return files
                }
            }
            for _ in 0..<4 { enqueue() }
            while let files = await group.next() {
                enqueue()
                for file in files {
                    if cancelled() { group.cancelAll(); return }
                    guard seen.insert(file.version.identity).inserted else {
                        counters.record { $0.skipped += 1 }
                        continue
                    }
                    sizes[file.version.size, default: []].append(file)
                }
            }
        }
        var candidates: [DuplicateCandidate] = []
        var bytes: Int64 = 0
        for (size, files) in sizes where files.count > 1 {
            if cancelled() { return [] }
            candidates.append(contentsOf: files)
            bytes = (Int64.max - bytes) / size >= Int64(files.count) ? bytes + size * Int64(files.count) : Int64.max
        }
        counters.record {
            $0.candidates = candidates.count
            $0.candidateBytes = bytes
            $0.skipped += seen.count - candidates.count
        }
        return candidates
    }

    /// Rolling four-worker window. Batch small-file work to reduce task creation.
    private func hash(_ files: [DuplicateCandidate], filtering: Bool, counters: DuplicateScanCounters,
                      cancelled: @escaping @Sendable () -> Bool) async -> [Fingerprint: [Match]] {
        var results: [Fingerprint: [Match]] = [:]
        await withTaskGroup(of: [Match].self) { group in
            var next = 0
            func enqueue() {
                guard next < files.count, !cancelled() else { return }
                let count = files[next].version.size <= 2 * Self.sampleSize ? 16 : 1
                let end = min(files.count, next + count)
                let batch = files[next..<end]
                next = end
                group.addTask {
                    var matches: [Match] = []
                    for file in batch {
                        if cancelled() { break }
                        if let match = fingerprint(file, filtering: filtering, counters: counters, cancelled: cancelled) {
                            matches.append(match)
                        } else if !cancelled() {
                            counters.record(file.url) { $0.failed += 1 }
                        }
                        counters.record(file.url) { $0.processed += 1 }
                    }
                    return matches
                }
            }
            for _ in 0..<4 { enqueue() }
            while let matches = await group.next() {
                if cancelled() { group.cancelAll(); break }
                for match in matches { results[match.fingerprint, default: []].append(match) }
                enqueue()
            }
        }
        return results
    }

    private func fingerprint(_ file: DuplicateCandidate, filtering: Bool, counters: DuplicateScanCounters,
                             cancelled: () -> Bool) -> Match? {
        let size = file.version.size
        if filtering, let cached = cache[file.version] {
            counters.record { $0.reused += 1 }
            return Match(file: file, fingerprint: Fingerprint(size: size, digest: cached), verified: false)
        }
        counters.record(file.url)
        let start = ProcessInfo.processInfo.systemUptime
        let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        counters.opened(milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1_000)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard !cancelled(), fstat(fd, &info) == 0, file.version.matches(info) else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let sample = filtering && size > 2 * Self.sampleSize
        guard let digest = FileHashing.digest(
            handle, size: size, sampleSize: sample ? Self.sampleSize : nil,
            shouldCancel: cancelled, didRead: { count in counters.record { $0.bytesRead += Int64(count) } }
        ), fstat(fd, &info) == 0, file.version.matches(info), !cancelled() else { return nil }
        if filtering { cache[file.version] = digest }
        return Match(file: file, fingerprint: Fingerprint(size: size, digest: digest), verified: !sample)
    }
}
