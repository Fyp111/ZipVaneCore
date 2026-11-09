import XCTest
@testable import ZipVaneCore

/// RAR extraction over the vendored UnRAR backend.
///
/// No RAR *compressor* can be shipped (proprietary), so the compressed
/// fixtures come from the MIT-licensed Unrar.swift test suite
/// (github.com/mtgto/Unrar.swift) and every expected byte below was captured
/// with the reference `unrar` CLI when the fixtures were added.
final class RarUnrarTests: XCTestCase {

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
            .appendingPathComponent("ZipVaneRar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Extracts and returns relative path → decoded bytes.
    private func extractedTree(_ url: URL, password: String? = nil) throws -> [String: Data] {
        let handle = try Archive(url: url)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try handle.extractSync(to: destination, options: ExtractOptions(password: password))

        var tree: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: destination, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return tree }
        let base = destination.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let relative = url.resolvingSymlinksInPath().standardizedFileURL.path.dropFirst(base.count)
            tree[String(relative)] = try Data(contentsOf: url)
        }
        return tree
    }

    // MARK: - RAR5 compressed

    func testRar5CompressedEntryExtractsExactly() throws {
        let handle = try Archive(url: archive("supported/31_rar5_compressed.rar"))
        XCTAssertEqual(handle.format, .rar)
        let paths = handle.entries.filter { !$0.isDirectory }.map(\.path)
        XCTAssertEqual(paths, ["README.md"])

        let tree = try extractedTree(archive("supported/31_rar5_compressed.rar"))
        XCTAssertEqual(tree["README.md"], Data("# Unrar\n\nA description of this package.\n".utf8))
    }

    /// BLAKE2 hashed entries (RAR5's modern checksum) must survive intact.
    func testRar5Blake2EntriesMatchReference() throws {
        let handle = try Archive(url: archive("supported/32_rar5_blake2.rar"))
        let readme = try XCTUnwrap(handle.entries.first { $0.path == "README.md" })
        let license = try XCTUnwrap(handle.entries.first { $0.path == "LICENSE.txt" })

        let tree = try extractedTree(archive("supported/32_rar5_blake2.rar"))
        XCTAssertEqual(tree["README.md"]?.count, 1282)
        XCTAssertEqual(String(decoding: tree["README.md"]?.prefix(7) ?? Data(), as: UTF8.self), "# Unrar")
        XCTAssertEqual(tree["LICENSE.txt"]?.count, 1062)
        XCTAssertEqual(String(decoding: tree["LICENSE.txt"]?.prefix(11) ?? Data(), as: UTF8.self), "MIT License")
        XCTAssertEqual(readme.crc32, nil, "BLAKE2 entries carry no CRC32; do not misreport one")
        _ = license
    }

    // MARK: - Multibyte names

    func testRar5MultibytePathsAndContent() throws {
        let tree = try extractedTree(archive("supported/33_rar5_multibyte.rar"))
        XCTAssertEqual(Set(tree.keys), [
            "アーカイブ/サンプル.txt",
            "アーカイブ/フォルダ/サンプル.txt",
        ])
        XCTAssertEqual(tree["アーカイブ/サンプル.txt"], Data("こんにちは".utf8))
        XCTAssertEqual(tree["アーカイブ/フォルダ/サンプル.txt"], Data("こんにちは".utf8))
    }

    /// RAR4 with the legacy multibyte flag — names travel through a different
    /// decoder inside UnRAR than RAR5's plain UTF-8.
    func testRar4MultibytePathAndContent() throws {
        let handle = try Archive(url: archive("supported/34_rar4_multibyte.rar"))
        XCTAssertEqual(handle.format, .rar)
        XCTAssertTrue(
            handle.entries.contains { $0.path == "アーカイブ/フォルダ/サンプル.txt" },
            "RAR4 日文文件名解析失败：\(handle.entries.map(\.path))"
        )
        let tree = try extractedTree(archive("supported/34_rar4_multibyte.rar"))
        XCTAssertEqual(tree["アーカイブ/フォルダ/サンプル.txt"], Data("こんにちは".utf8))
    }

    // MARK: - Encryption

    func testRar5EncryptedArchiveFlows() throws {
        let url = archive("supported/35_rar5_encrypted.rar")
        let handle = try Archive(url: url)
        XCTAssertTrue(handle.isEncrypted)

        XCTAssertThrowsError(try handle.extractSync(to: try makeDestination())) { error in
            XCTAssertEqual(error as? ArchiveError, .passwordRequired)
        }
        XCTAssertThrowsError(try handle.extractSync(
            to: try makeDestination(),
            options: ExtractOptions(password: "wrong")
        )) { error in
            XCTAssertEqual(error as? ArchiveError, .wrongPassword)
        }

        let tree = try extractedTree(url, password: "password")
        XCTAssertEqual(tree["README.md"]?.count, 241)
        XCTAssertEqual(String(decoding: tree["README.md"]?.prefix(7) ?? Data(), as: UTF8.self), "# Unrar")
        XCTAssertEqual(tree["LICENSE.txt"]?.count, 1062)
    }

    /// Per-entry reads (used by the preview pipeline) go through the
    /// single-entry UnRAR pass for compressed data.
    func testCompressedEntryReadsThroughDataAPI() throws {
        let handle = try Archive(url: archive("supported/31_rar5_compressed.rar"))
        let entry = try XCTUnwrap(handle.entries.first { $0.path == "README.md" })
        let data = try handle.readData(of: entry, password: nil)
        XCTAssertEqual(data, Data("# Unrar\n\nA description of this package.\n".utf8))
    }
}
