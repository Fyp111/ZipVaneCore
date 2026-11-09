import XCTest
@testable import ZipVaneCore

/// Regression suite for hostile headers.
///
/// Every number in these samples is chosen to break `offset + size`
/// arithmetic: the old code trapped (SIGTRAP, instant crash) on a TAR size of
/// 2^88 and on a ZIP64 local-header offset of 2^64-1. A decoder is allowed to
/// reject these files, or to skip the entry, but never to crash and never to
/// write outside the destination.
final class HostileHeaderTests: XCTestCase {

    private var corpus: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // ZipVaneCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // ZipVaneCore
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("TestArchives")
    }

    private func sample(_ name: String) -> URL {
        corpus.appendingPathComponent(name)
    }

    private func makeDestination(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneHostile-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Opening

    /// None of these may crash while merely opening the file. Extraction
    /// failures are fine; a trap is not.
    func testHostileArchivesOpenWithoutCrashing() throws {
        let names = [
            "broken/94_tar_huge_size.tar",
            "broken/95_tar_size_round_up.tar",
            "broken/96_zip64_bad_offset.zip",
            "broken/97_deflate_bomb.zip",
            "broken/98_tar_symlink_escape.tar",
            "broken/99_tar_special_entries.tar",
            "broken/100_zip_long_name.zip",
        ]
        for name in names {
            let url = sample(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "缺少样本 \(name)")
            do {
                let archive = try Archive(url: url)
                XCTAssertFalse(archive.entries.isEmpty, name)
            } catch {
                // A rejection is acceptable as long as it is a real error.
                XCTAssertTrue(error is ArchiveError, "\(name) 抛出了 \(error)")
            }
        }
    }

    // MARK: - TAR sizes

    /// A TAR header may claim 2^88 bytes. The reader must clamp it to what the
    /// file really holds, list the entry as truncated, and refuse to extract it.
    func testTarHugeSizeIsTreatedAsTruncated() throws {
        for name in ["broken/94_tar_huge_size.tar", "broken/95_tar_size_round_up.tar"] {
            let archive = try Archive(url: sample(name))
            let entry = try XCTUnwrap(archive.entries.first, name)
            // 512 bytes is all that exists behind the header.
            XCTAssertLessThanOrEqual(entry.uncompressedSize, 512, name)

            let destination = try makeDestination("huge")
            defer { try? FileManager.default.removeItem(at: destination) }
            let result = try archive.extractSync(to: destination)
            XCTAssertEqual(result.extractedEntries, 0, name)
            XCTAssertEqual(result.skippedEntries, 1, name)
            XCTAssertTrue(result.warnings.contains { $0.contains("截断") }, "\(name): \(result.warnings)")
            let produced = try FileManager.default.subpathsOfDirectory(atPath: destination.path)
            XCTAssertTrue(produced.isEmpty, "\(name) 不应写出任何文件")
        }
    }

    // MARK: - ZIP64 offsets

    /// A local-header offset of 2^64-1 used to trap inside `Int64(...)`.
    func testZip64AbsurdOffsetIsRejectedNotFatal() throws {
        let archive = try Archive(url: sample("broken/96_zip64_bad_offset.zip"))
        XCTAssertEqual(archive.entries.count, 1)
        let destination = try makeDestination("z64")
        defer { try? FileManager.default.removeItem(at: destination) }

        // Nothing can be extracted, so the run fails with a real reason rather
        // than reporting a hollow success.
        XCTAssertThrowsError(try archive.extractSync(to: destination)) { error in
            guard case ArchiveError.corruptArchive = error else {
                return XCTFail("预期数据损坏错误，实际 \(error)")
            }
        }
        let produced = try FileManager.default.subpathsOfDirectory(atPath: destination.path)
        XCTAssertTrue(produced.isEmpty)
    }

    // MARK: - Expansion

    /// 100 declared bytes that expand to 16 MB. The per-entry ceiling must stop
    /// the write long before the disk fills.
    func testDeflateBombIsStoppedAtTheDeclaredSize() throws {
        let archive = try Archive(url: sample("broken/97_deflate_bomb.zip"))
        let destination = try makeDestination("bomb")
        defer { try? FileManager.default.removeItem(at: destination) }

        let started = Date()
        XCTAssertThrowsError(try archive.extractSync(to: destination))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "炸弹应立刻被拦住")

        let produced = try FileManager.default.subpathsOfDirectory(atPath: destination.path)
        XCTAssertTrue(produced.isEmpty, "失败条目不能留下文件：\(produced)")
    }

    // MARK: - Links and special nodes

    /// A symlink plus a file routed through it. The link must not be created,
    /// the payload must not land in /tmp, and the archive must still extract.
    func testSymlinkEscapeIsNeverMaterialised() throws {
        let outside = URL(fileURLWithPath: "/tmp/zv_pwned.txt")
        try? FileManager.default.removeItem(at: outside)

        let archive = try Archive(url: sample("broken/98_tar_symlink_escape.tar"))
        XCTAssertEqual(archive.entries.count, 2)
        let link = try XCTUnwrap(archive.entries.first { $0.name == "escape" })
        XCTAssertEqual(link.linkTarget, "/tmp", "链接目标应当保留，供界面标注")
        XCTAssertTrue(link.isLink)

        let destination = try makeDestination("symlink")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try archive.extractSync(to: destination)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outside.path),
            "符号链接逃逸：文件被写到了 /tmp"
        )
        // `escape` may exist as a plain directory (the payload was re-rooted
        // into it), but it must never be a symlink.
        let escapePath = destination.appendingPathComponent("escape").path
        if FileManager.default.fileExists(atPath: escapePath) {
            let type = try FileManager.default.attributesOfItem(atPath: escapePath)[.type] as? FileAttributeType
            XCTAssertEqual(type, .typeDirectory, "escape 必须是普通目录，不能是符号链接")
        }
        XCTAssertEqual(result.skippedEntries, 1)
        XCTAssertTrue(result.warnings.contains { $0.contains("链接") }, "\(result.warnings)")
        // The regular file that went through the link is re-rooted safely.
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: destination.appendingPathComponent("escape/zv_pwned.txt").path
            )
        )
    }

    /// fifo / character device entries carry no payload. They must be skipped,
    /// not turned into empty regular files.
    func testSpecialNodesAreSkipped() throws {
        let archive = try Archive(url: sample("broken/99_tar_special_entries.tar"))
        let destination = try makeDestination("special")
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try archive.extractSync(to: destination)

        XCTAssertEqual(result.extractedEntries, 1)
        XCTAssertEqual(result.skippedEntries, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("pipe").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("devnull").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("normal.txt").path))
    }

    // MARK: - Per-entry isolation

    /// A name longer than the filesystem allows used to abort the whole run.
    /// With a single entry that means an error; the point is that the error is
    /// reported and nothing partial is left behind.
    func testOverlongNameFailsTheRunCleanly() throws {
        let archive = try Archive(url: sample("broken/100_zip_long_name.zip"))
        let destination = try makeDestination("longname")
        defer { try? FileManager.default.removeItem(at: destination) }

        XCTAssertThrowsError(try archive.extractSync(to: destination)) { error in
            guard case ArchiveError.io = error else {
                return XCTFail("预期读写错误，实际 \(error)")
            }
        }
        let produced = try FileManager.default.subpathsOfDirectory(atPath: destination.path)
        XCTAssertTrue(produced.isEmpty)
    }
}
