import XCTest
@testable import ZipVaneCore

final class ArchiveEntryIndexTests: XCTestCase {

    private func entry(_ path: String, size: Int64 = 10, dir: Bool = false) -> ArchiveEntry {
        ArchiveEntry(
            index: Int.random(in: 0..<1_000_000),
            path: path,
            isDirectory: dir,
            uncompressedSize: size,
            compressedSize: 1
        )
    }

    func testImplicitFoldersAreMaterialisedOnce() {
        let index = ArchiveEntryIndex(entries: [
            entry("视频/示例.mp4"),
            entry("视频/第二段.mp4"),
            entry("文档/说明.txt")
        ])
        let root = index.children(of: nil)
        XCTAssertEqual(Set(root.map(\.name)), ["文档", "视频"])
        XCTAssertTrue(root.allSatisfy(\.isDirectory))
        XCTAssertEqual(Set(index.children(of: "视频").map(\.name)), ["第二段.mp4", "示例.mp4"])
        XCTAssertEqual(index.children(of: "文档").count, 1)
    }

    func testDeepNestingBuildsEveryLevel() {
        let index = ArchiveEntryIndex(entries: [entry("a/b/c/d.txt")])
        XCTAssertEqual(index.children(of: nil).map(\.name), ["a"])
        XCTAssertEqual(index.children(of: "a").map(\.name), ["b"])
        XCTAssertEqual(index.children(of: "a/b").map(\.name), ["c"])
        XCTAssertEqual(index.children(of: "a/b/c").map(\.name), ["d.txt"])
    }

    func testExplicitDirectoryIsNotDuplicated() {
        let explicit = entry("视频/", dir: true)
        let index = ArchiveEntryIndex(entries: [explicit, entry("视频/示例.mp4")])
        let root = index.children(of: nil)
        XCTAssertEqual(root.count, 1)
        XCTAssertEqual(root.first?.index, explicit.index)
    }

    /// Synthetic folders used to borrow indices like 1_000_000+n, which could
    /// collide with real entries and break `ForEach` identity.
    func testIdentifiersAreUnique() {
        let entries = [
            entry("a/1.txt"), entry("b/2.txt"), entry("c/d/3.txt"),
            ArchiveEntry(index: 1, path: "x/", isDirectory: true, uncompressedSize: 0, compressedSize: 0)
        ]
        let index = ArchiveEntryIndex(entries: entries)
        let ids = index.children(of: nil).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testCountsTotalsAndEncryption() {
        let index = ArchiveEntryIndex(entries: [
            entry("a.txt", size: 100),
            entry("b.txt", size: 200),
            entry("dir/", size: 0, dir: true),
            ArchiveEntry(index: 9, path: "c.txt", isDirectory: false,
                         uncompressedSize: 5, compressedSize: 5, crc32: nil, isEncrypted: true)
        ])
        XCTAssertEqual(index.fileCount, 3)
        XCTAssertEqual(index.directoryCount, 1)
        XCTAssertEqual(index.totalUncompressedSize, 305)
        XCTAssertTrue(index.isEncrypted)
    }

    func testSearchIsCaseInsensitiveAndSorted() {
        let index = ArchiveEntryIndex(entries: [
            entry("图片/Photo.JPG"),
            entry("文档/photo-notes.md"),
            entry("video/clip.mp4")
        ])
        XCTAssertEqual(Set(index.search("PHOTO").map(\.name)), ["Photo.JPG", "photo-notes.md"])
        XCTAssertTrue(index.search("   ").isEmpty)
    }

    func testTotalsSaturateForHostileSizes() {
        let index = ArchiveEntryIndex(entries: [
            ArchiveEntry(index: 0, path: "a", isDirectory: false,
                         uncompressedSize: Int64.max, compressedSize: 0),
            ArchiveEntry(index: 1, path: "b", isDirectory: false,
                         uncompressedSize: Int64.max, compressedSize: 0)
        ])
        XCTAssertEqual(index.totalUncompressedSize, Int64.max)
    }
}
