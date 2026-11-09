import XCTest
@testable import ZipVaneCore

/// Regression tests over the generated corpus in `TestArchives/`.
///
/// Unlike the hand-picked fixtures, this suite asserts that *every* supported
/// format produces byte-identical output, so a regression in one decoder cannot
/// hide behind a format-specific test that still happens to pass.
final class TestArchiveCorpusTests: XCTestCase {

    private var corpus: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // ZipVaneCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // ZipVaneCore
            .deletingLastPathComponent()   // repository root
            .appendingPathComponent("TestArchives", isDirectory: true)
    }

    private func archive(_ relative: String) -> URL {
        corpus.appendingPathComponent(relative)
    }

    private func makeDestination() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneCorpus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func readTree(_ root: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [:] }
        // The temp directory is /var/... while the enumerator hands back
        // /private/var/..., so both sides have to be resolved before comparing.
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let full = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard full.hasPrefix(base) else { continue }
            let relative = full.dropFirst(base.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            files[relative] = try Data(contentsOf: url)
        }
        return files
    }

    /// Extracts, then normalises the two conventions the corpus contains:
    /// py7zr's `pack/` prefix and Info-ZIP's `./` prefix.
    private func extractedTree(_ archive: URL, password: String? = nil) throws -> [String: Data] {
        let handle = try Archive(url: archive)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try handle.extractSync(to: destination, options: ExtractOptions(password: password))

        var tree = try readTree(destination)
        let prefixed = tree.keys.allSatisfy { $0.hasPrefix("pack/") }
        if prefixed, !tree.isEmpty {
            tree = Dictionary(uniqueKeysWithValues: tree.map { (String($0.key.dropFirst(5)), $0.value) })
        }
        if tree.keys.allSatisfy({ $0.hasPrefix("./") }), !tree.isEmpty {
            tree = Dictionary(uniqueKeysWithValues: tree.map { (String($0.key.dropFirst(2)), $0.value) })
        }
        return tree
    }

    /// Ground truth: the store-only ZIP is a plain copy of the source tree.
    private func referenceTree() throws -> [String: Data] {
        let tree = try extractedTree(archive("supported/01_zip_store.zip"))
        XCTAssertEqual(tree.count, 8, "参考树应包含 8 个文件")
        XCTAssertEqual(tree["docs/readme.txt"].flatMap { String(data: $0, encoding: .utf8) },
                       "ZipVane 测试文档\n这是一段用于验证解压的 UTF-8 文本。\n")
        XCTAssertEqual(tree["empty/empty.txt"]?.count, 0)
        return tree
    }

    // MARK: - Supported formats

    func testEverySupportedArchiveMatchesTheReferenceTree() throws {
        let reference = try referenceTree()
        let cases: [(String, String?)] = [
            ("supported/02_zip_deflate.zip", nil),
            ("supported/03_zip_zip64.zip", nil),
            ("supported/04_zip_encrypted.zip", "zipvane"),
            ("supported/05_zip_unicode.zip", nil),
            ("supported/08_zip_bzip2.zip", nil),
            ("supported/09_zip_lzma.zip", nil),
            ("supported/10_tar.tar", nil),
            ("supported/11_tar_gz.tar.gz", nil),
            ("supported/12_tgz.tgz", nil),
            ("supported/40_tar_bz2.tar.bz2", nil),
            ("supported/41_tar_xz.tar.xz", nil),
            ("supported/20_7z_lzma2.7z", nil),
            ("supported/21_7z_lzma1.7z", nil),
            ("supported/22_7z_copy.7z", nil),
            ("supported/23_7z_delta.7z", nil),
            ("supported/24_7z_solid_lzma2.7z", nil),
            ("supported/25_7z_bzip2.7z", nil),
            ("supported/26_7z_zstd.7z", nil),
            ("supported/30_rar4_store.rar", nil),
            // Zstandard / LZ4: bare frames and tar payloads.
            ("supported/49_zip_zstd.zip", nil),
            ("supported/53_tar_zst.tar.zst", nil),
            ("supported/56_tar_lz4.tar.lz4", nil),
            // BCJ filters, 7z ids.
            ("supported/44_7z_bcj_x86.7z", nil),
            ("supported/57_7z_bcj_arm.7z", nil),
            ("supported/58_7z_bcj_armthumb.7z", nil),
            ("supported/59_7z_bcj_sparc.7z", nil),
            // BCJ filters, xz ids.
            ("supported/45_xz_bcj_arm.tar.xz", nil),
            ("supported/46_xz_bcj_armthumb.tar.xz", nil),
            ("supported/47_xz_bcj_ppc.tar.xz", nil),
            ("supported/48_xz_bcj_sparc.tar.xz", nil),
        ]

        for (name, password) in cases {
            let tree = try extractedTree(archive(name), password: password)
            XCTAssertEqual(Set(tree.keys), Set(reference.keys), "\(name) 文件列表不一致")
            for (path, expected) in reference {
                XCTAssertEqual(tree[path], expected, "\(name) 中 \(path) 内容不一致")
            }
        }
    }

    /// Single-stream containers (gz / bz2 / xz / zst / lz4) wrap one file, not a
    /// tar. Their decoded bytes must equal the payload they were built from.
    func testSingleStreamSamplesProduceTheirPayload() throws {
        let expected = try XCTUnwrap(try referenceTree()["data/numbers.txt"])
        let cases = [
            "supported/13_single.gz",
            "supported/42_single.bz2",
            "supported/43_single.xz",
            "supported/50_single.zst",       // no content size, window descriptor
            "supported/51_multi_frame.zst",  // two chained frames
            "supported/52_checksum.zst",     // XXH64 content checksum
            "supported/54_single.lz4",       // linked blocks
            "supported/55_indep.lz4",        // independent blocks
        ]
        for name in cases {
            let tree = try extractedTree(archive(name))
            XCTAssertEqual(tree.count, 1, name)
            XCTAssertEqual(tree.values.first, expected, name)
        }
    }


    func testEncryptedArchiveRejectsWrongAndMissingPassword() throws {
        let url = archive("supported/04_zip_encrypted.zip")
        let handle = try Archive(url: url)
        XCTAssertTrue(handle.isEncrypted)

        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }

        XCTAssertThrowsError(try handle.extractSync(to: destination)) { error in
            XCTAssertEqual(error as? ArchiveError, .passwordRequired)
        }
        XCTAssertThrowsError(try handle.extractSync(
            to: destination,
            options: ExtractOptions(password: "wrong")
        )) { error in
            XCTAssertEqual(error as? ArchiveError, .wrongPassword)
        }
    }

    func testEmptyArchiveHasNoEntries() throws {
        let handle = try Archive(url: archive("supported/07_zip_empty.zip"))
        XCTAssertTrue(handle.entries.isEmpty)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try handle.extractSync(to: destination)
        XCTAssertEqual(result.extractedEntries, 0)
    }

    func testManyEntriesArchiveKeepsEveryEntry() throws {
        let handle = try Archive(url: archive("supported/06_zip_many_entries.zip"))
        XCTAssertEqual(handle.entries.count, 2000)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try handle.extractSync(to: destination)
        XCTAssertEqual(try readTree(destination).count, 2000)
    }

    // MARK: - RAR

    func testRar4ListsAndExtractsStoredEntries() throws {
        let handle = try Archive(url: archive("supported/30_rar4_store.rar"))
        XCTAssertEqual(handle.format, .rar)
        XCTAssertTrue(handle.isEncrypted == false)
        let paths = Set(handle.entries.map(\.path))
        XCTAssertTrue(paths.contains("docs/中文 文件名.txt"), "RAR 中文名解析失败：\(paths.sorted())")
        XCTAssertTrue(paths.contains("deep/a/b/c/d/e/f/nested.txt"))
        XCTAssertTrue(handle.entries.contains { $0.isDirectory && $0.path == "empty/empty-dir/" })
    }

    // MARK: - Format coverage

    /// Every format the detector knows about must be decodable — guarded here
    /// so a newly added format cannot silently stay unreadable. RAR rides on
    /// the vendored UnRAR backend since the compressed coders are proprietary.
    func testEveryFormatIsReadable() {
        let unreadable = ArchiveFormat.allCases.filter { !$0.isReadable }
        XCTAssertEqual(Set(unreadable), [])
    }

    func testZstdAndLz4AreDetectedFromMagicAndExtension() {
        let zstd = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x01])
        XCTAssertEqual(ArchiveFormatDetector.detect(header: zstd, fileName: "blob"), .zstd)
        XCTAssertEqual(ArchiveFormatDetector.detectByExtension("log.tar.zst"), .zstd)
        let lz4 = Data([0x04, 0x22, 0x4D, 0x18, 0x64, 0x40])
        XCTAssertEqual(ArchiveFormatDetector.detect(header: lz4, fileName: "blob"), .lz4)
        XCTAssertEqual(ArchiveFormatDetector.detectByExtension("disk.tar.lz4"), .lz4)
        XCTAssertTrue(ArchiveFormat.zstd.isReadable)
        XCTAssertTrue(ArchiveFormat.lz4.isReadable)
    }

    /// 徽标只说格式，不说类别：UI 里「压缩包」这个类别名不能出现在徽标上，
    /// 否则同一屏会出现 ZIP 和「压缩包」两种标签。
    func testArchiveBadgeTextNamesFormatOnly() {
        XCTAssertEqual(ArchiveFormat.zip.badgeText, "ZIP")
        XCTAssertEqual(ArchiveFormat.sevenZip.badgeText, "7Z")
        XCTAssertEqual(ArchiveFormat.tarGz.badgeText, "GZ")
        XCTAssertEqual(ArchiveFormat.tarBz2.badgeText, "BZ2")

        XCTAssertEqual(ArchiveFormatDetector.archiveBadgeText(forFileName: "相册.zip"), "ZIP")
        XCTAssertEqual(ArchiveFormatDetector.archiveBadgeText(forFileName: "备份.tar.gz"), "GZ")
        XCTAssertEqual(ArchiveFormatDetector.archiveBadgeText(forFileName: "包.7z"), "7Z")
        // 认识但解不了的容器退回大写扩展名。
        XCTAssertEqual(ArchiveFormatDetector.archiveBadgeText(forFileName: "镜像.iso"), "ISO")
        XCTAssertNil(ArchiveFormatDetector.archiveBadgeText(forFileName: "没有扩展名"))

        XCTAssertFalse(ArchiveFormat.allCases.contains { $0.badgeText == "压缩包" })
    }

    /// BZIP2 exercises the largest amount of new code (Huffman + MTF + BWT +
    /// two RLE layers), so both the TAR payload and the bare stream are checked.
    func testBzip2MatchesTheReferenceTree() throws {
        let handle = try Archive(url: archive("supported/40_tar_bz2.tar.bz2"))
        XCTAssertEqual(handle.format, .tarBz2)
        XCTAssertEqual(handle.entries.filter { !$0.isDirectory }.count, 8)

        let bare = try Archive(url: archive("supported/42_single.bz2"))
        XCTAssertEqual(bare.format, .bzip2)
        XCTAssertEqual(bare.entries.count, 1)
        let payload = try bare.readData(of: try XCTUnwrap(bare.entries.first))
        XCTAssertEqual(payload.count, 108_894)
    }

    /// XZ reuses the LZMA2 decoder; the container layer only adds framing.
    func testXZMatchesTheReferenceTree() throws {
        let handle = try Archive(url: archive("supported/41_tar_xz.tar.xz"))
        XCTAssertEqual(handle.format, .tarXz)
        XCTAssertEqual(Set(handle.entries.filter { !$0.isDirectory }.map(\.path)).count, 8)
        XCTAssertTrue(ArchiveFormat.tarXz.isReadable)
    }

    /// Every BCJ id we claim to support must survive a round trip. The ids are
    /// container-specific, so 7z and xz are checked separately.
    func testBCJFiltersRoundTripForEveryContainer() throws {
        let reference = try referenceTree()
        for name in [
            "supported/44_7z_bcj_x86.7z", "supported/57_7z_bcj_arm.7z",
            "supported/58_7z_bcj_armthumb.7z", "supported/59_7z_bcj_sparc.7z",
            "supported/45_xz_bcj_arm.tar.xz", "supported/46_xz_bcj_armthumb.tar.xz",
            "supported/47_xz_bcj_ppc.tar.xz", "supported/48_xz_bcj_sparc.tar.xz",
        ] {
            let handle = try Archive(url: archive(name))
            XCTAssertFalse(handle.entries.isEmpty, "\(name) 的目录结构应当可读")
            let tree = try extractedTree(archive(name))
            XCTAssertEqual(tree, reference, "\(name) 经过 BCJ 还原后内容不一致")
        }
    }

    /// The remaining `limited/` samples must fail loudly with a named error — an
    /// unsupported inner codec must never be mistaken for corrupt input. Tar
    /// containers report it while parsing the payload, 7z while extracting.
    func testUnsupportedInnerCodecsFailWithAName() throws {
        for name in [
            "limited/60_xz_bcj_ia64.tar.xz",
            "limited/61_7z_bcj_ia64.7z",
            "limited/62_7z_brotli.7z",
            "limited/63_7z_ppmd.7z",
        ] {
            let destination = try makeDestination()
            defer { try? FileManager.default.removeItem(at: destination) }
            XCTAssertThrowsError(try {
                let handle = try Archive(url: archive(name))
                _ = try handle.extractSync(to: destination)
            }(), name) { error in
                switch error as? ArchiveError {
                case .unsupportedFeature, .unsupportedMethod, .passwordRequired:
                    break
                default:
                    XCTFail("\(name) 应报「暂不支持」，实际是 \(error)")
                }
            }
        }
    }

    // MARK: - Damaged and hostile input

    func testRandomBytesAreNotMistakenForAnArchive() {
        let url = archive("broken/93_random.bin")
        XCTAssertNil(Archive.probe(url: url))
        XCTAssertThrowsError(try Archive(url: url)) { error in
            XCTAssertEqual(error as? ArchiveError, .unrecognizedFormat)
        }
    }

    func testTruncatedArchiveFailsInsteadOfReturningPartialGarbage() throws {
        let url = archive("broken/90_truncated.zip")
        XCTAssertEqual(Archive.probe(url: url), .zip)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        XCTAssertThrowsError(try Archive(url: url).extractSync(to: destination))
    }

    func testCorruptedPayloadIsReportedAndNotWritten() throws {
        let handle = try Archive(url: archive("broken/91_corrupt_crc.zip"))
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        // One entry is damaged; the rest of the archive is fine. The run must
        // succeed, name the bad entry, and leave no wrong bytes on disk — an
        // edited payload that still "extracts" is the worst possible outcome.
        let result = try handle.extractSync(to: destination)
        XCTAssertEqual(result.skippedEntries, 1)
        XCTAssertFalse(result.warnings.isEmpty, "损坏的条目必须出现在警告里")
        XCTAssertTrue(result.warnings.contains { $0.contains("numbers.txt") }, "\(result.warnings)")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.appendingPathComponent("data/numbers.txt").path),
            "校验失败的条目不能留在磁盘上"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: destination.appendingPathComponent("docs/readme.txt").path),
            "其余条目应当正常解压"
        )
    }

    func testZipSlipEntriesNeverEscapeTheDestination() throws {
        let handle = try Archive(url: archive("broken/92_zip_slip.zip"))
        let container = try makeDestination()
        let destination = container.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }

        _ = try handle.extractSync(to: destination)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("safe.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: container.appendingPathComponent("escape.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: container.deletingLastPathComponent()
            .appendingPathComponent("escape.txt").path))
        // Absolute paths are re-rooted inside the destination, never written to "/".
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/absolute.txt"))
        XCTAssertTrue(handle.entries.allSatisfy { !$0.path.contains("..") })
    }
}
