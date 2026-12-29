import XCTest
@testable import AppUninstaller

final class LargeFileResultsTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/Scan", isDirectory: true)

    private func file(_ path: String, size: Int64, activity: TimeInterval? = nil,
                      allocated: Int64? = nil, large: Bool = true, old: Bool = false) -> FileItem {
        let url = root.appendingPathComponent(path, isDirectory: false)
        return FileItem(url: url, name: url.lastPathComponent, size: size, type: url.pathExtension,
                        accessDate: activity.map { Date(timeIntervalSince1970: $0) },
                        allocatedSize: allocated, isLarge: large, isOld: old)
    }

    func testOldLargeOverlapAndUnknownDatesHaveIndependentTotalsAndStableIDs() {
        let both = file("Clip.MP4", size: 500, activity: 80, old: true)
        let recent = file("Audio.m4a", size: 200, activity: 900)
        let unknown = file("NoDate", size: 150)
        let old = file("Small.mp4", size: 1, activity: 10, large: false, old: true)
        let results = LargeFileResults(revision: 5, files: [both, recent, unknown, old], folders: [])
        XCTAssertEqual(results.summary(.large).count, 3)
        XCTAssertEqual(results.summary(.large, kind: .movie).bytes, 500)
        XCTAssertEqual(results.summary(.old, kind: .movie).bytes, 501)
        XCTAssertEqual(results.summary(.unknown).bytes, 150)
        XCTAssertEqual(results.page(.init(.old), root: root).files.map(\.id), [old.id, both.id])
        XCTAssertEqual(results.page(.init(.unknown), root: root).ids, [unknown.id])
        XCTAssertEqual(results.byID.count, 4)
    }

    func testSearchAndDeselectVisibleKeepSelectionsAcrossFoldersAndViews() {
        let visible = file("Work/Notes.PDF", size: 300, activity: 10)
        let sibling = file("Work2/Notes.pdf", size: 200, activity: 100)
        let hidden = file("Work/Notes.png", size: 100, activity: 200)
        let small = file("Work/Notes.pdf", size: 1, activity: 20, large: false, old: true)
        let results = LargeFileResults(revision: 1, files: [visible, sibling, hidden, small], folders: [])
        var query = LargeFileQuery(.large, folder: root.appendingPathComponent("Work", isDirectory: true))
        query.search = " nOtEs "
        query.kind = .document
        let page = results.page(query, root: root)
        XCTAssertEqual(page.ids, [visible.id])
        let initial: Set<UUID> = [small.id, hidden.id, sibling.id]
        let selected = page.selectingVisible(true, in: initial)
        XCTAssertEqual(selected, initial.union([visible.id]))
        XCTAssertEqual(page.hiddenCount(in: selected), 3)
        XCTAssertEqual(page.selectingVisible(false, in: selected), initial)
    }

    func testAllocationSortKeepsUnknownValuesLastInBothDirections() {
        let a = file("a", size: 30, allocated: 5)
        let b = file("b", size: 25)
        let c = file("c", size: 10, allocated: 10)
        let results = LargeFileResults(revision: 1, files: [a, b, c], folders: [])
        var query = LargeFileQuery()
        query.order = .allocated
        XCTAssertEqual(results.page(query, root: root).files.map(\.id), [c.id, a.id, b.id])
        query.reversed = true
        XCTAssertEqual(results.page(query, root: root).files.map(\.id), [a.id, c.id, b.id])
    }

    func testFolderIndexIncludesSmallFilesAndOnlyShowsDirectChildrenByAllocation() {
        var sparse = LargeFolderSummary(id: "/Scan/Sparse")
        sparse.add(size: 999, allocated: 1, old: false, identity: nil)
        var small = LargeFolderSummary(id: "/Scan/Small")
        var nested = LargeFolderSummary(id: "/Scan/Small/Nested")
        nested.add(size: 2, allocated: 8, old: true, identity: nil)
        small.merge(nested)
        let results = LargeFileResults(revision: 4, files: [], folders: [sparse, nested, small])
        XCTAssertEqual(results.page(.init(.folders), root: root).folders.map(\.id), [small.id, sparse.id])
        XCTAssertEqual(results.largestChild(of: small.url)?.id, nested.id)
        XCTAssertEqual(results.page(.init(.folders, folder: small.url), root: root).folders.first?.oldSize, 2)
        XCTAssertTrue(results.page(.init(.folders), root: root).ids.isEmpty)
    }
}
