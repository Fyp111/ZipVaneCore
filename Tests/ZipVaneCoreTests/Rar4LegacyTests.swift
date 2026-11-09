import XCTest
@testable import ZipVaneCore

/// Legacy RAR4 surface: hand-built store-mode archives covering the paths
/// real-world files trip over — LHD_DIRECTORY bits, GBK code-page names and
/// UnRAR's private-area name mapping. Samples come from
/// `Tools/make_rar4_samples.py` (RAR compression is proprietary, so store
/// archives are the reproducible build).
final class Rar4LegacyTests: XCTestCase {

    private var corpus: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TestArchives", isDirectory: true)
    }

    private func archive(_ relative: String) -> URL {
        corpus.appendingPathComponent(relative)
    }

    private func makeDestination() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneRar4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func extractedTree(_ url: URL, password: String? = nil) throws -> [String: Data] {
        let handle = try Archive(url: url)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try handle.extractSync(to: destination, options: ExtractOptions(password: password))
        return try Self.tree(at: destination)
    }

    static func tree(at directory: URL) throws -> [String: Data] {
        var tree: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return tree }
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let relative = url.resolvingSymlinksInPath().standardizedFileURL.path.dropFirst(base.count)
            tree[String(relative)] = try Data(contentsOf: url)
        }
        return tree
    }

    // MARK: - Directory bits

    /// A directory entry whose name carries no trailing separator must still
    /// be a directory: unrar tests `flags & 0x00E0 == 0x00E0`, not the name.
    func testRar4DirectoryDetectedThroughFlags() throws {
        let handle = try Archive(url: archive("supported/40_rar4_store_basic.rar"))
        let folder = try XCTUnwrap(handle.entries.first { $0.path == "folder" })
        XCTAssertTrue(folder.isDirectory, "0x00E0 目录位必须识别为目录，而不是 0 字节文件")

        let tree = try extractedTree(archive("supported/40_rar4_store_basic.rar"))
        XCTAssertEqual(tree["folder/hello.txt"], Data("hello zipvane\n".utf8))
    }

    // MARK: - GBK code-page names

    /// Chinese WinRAR of the RAR4 era stored names in GBK. They are not valid
    /// UTF-8; decoding must go through GB18030, not lossy UTF-8.
    func testRar4GbkNamesDecodeAndExtract() throws {
        let handle = try Archive(url: archive("supported/41_rar4_store_gbk.rar"))
        XCTAssertEqual(
            Set(handle.entries.filter { !$0.isDirectory }.map(\.path)),
            ["文档/说明.txt", "说明2.txt"],
            "GBK 名必须解码为正确中文，得到 \(handle.entries.map(\.path))"
        )
        // Directory names may carry a trailing separator ("文档\"); the
        // isDirectory decision comes from the LHD_DIRECTORY bits either way.
        XCTAssertTrue(handle.entries.contains { $0.isDirectory && $0.path.contains("文档") })

        let tree = try extractedTree(archive("supported/41_rar4_store_gbk.rar"))
        XCTAssertEqual(tree["说明2.txt"], Data("plain ascii body\n".utf8))
        XCTAssertEqual(
            String(decoding: tree["文档/说明.txt"] ?? Data(), as: UTF8.self),
            "这是 GBK 编码的旧版 RAR 中文内容。\n"
        )
    }

    /// The vendored UnRAR maps inconvertible GBK bytes into the 0xE000 private
    /// area (our vendor patch keeps extraction alive). The mapping must be
    /// reversible so staged files can be matched back to archive entries.
    func testUnrarGbkExtractionMapsReversibly() throws {
        let url = archive("supported/41_rar4_store_gbk.rar")
        let staging = try makeDestination()
        defer { try? FileManager.default.removeItem(at: staging) }

        // Forced whole-archive UnRAR pass: exercises the C-side name mapping.
        try UnrarBridge.extractAll(archivePath: url.path, destDir: staging.path, password: nil)
        let staged = try Self.tree(at: staging)
        XCTAssertFalse(staged.isEmpty, "UnRAR 必须能解出 GBK 名的 RAR4（vendor patch 生效）")

        let handle = try Archive(url: url)
        for entry in handle.entries where !entry.isDirectory {
            let restored = staged.keys.flatMap { RarEngineTesting.reverseMappedName($0) }
            XCTAssertTrue(
                restored.contains(entry.path),
                "映射名 \(staged.keys) 应能还原出 \(entry.path)，实际 \(restored)"
            )
        }
        // The bytes must survive the roundtrip exactly.
        for (key, data) in staged {
            if RarEngineTesting.reverseMappedName(key).contains("文档/说明.txt") {
                XCTAssertEqual(
                    String(decoding: data, as: UTF8.self),
                    "这是 GBK 编码的旧版 RAR 中文内容。\n"
                )
            }
        }
    }

    /// Single-entry reads (preview pipeline) match by size + CRC instead of
    /// names, so GBK entries preview correctly too.
    func testExtractSingleByIdOnGbkArchive() throws {
        let url = archive("supported/41_rar4_store_gbk.rar")
        let handle = try Archive(url: url)
        let entry = try XCTUnwrap(handle.entries.first { $0.path == "文档/说明.txt" })

        let out = try makeDestination()
        defer { try? FileManager.default.removeItem(at: out) }
        let file = try UnrarBridge.extractSingleById(
            archivePath: url.path,
            destDir: out.path,
            unpackedSize: UInt64(entry.uncompressedSize),
            fileCRC: entry.crc32 ?? 0,
            occurrence: 0,
            password: nil
        )
        XCTAssertEqual(
            String(decoding: try Data(contentsOf: file), as: UTF8.self),
            "这是 GBK 编码的旧版 RAR 中文内容。\n"
        )
    }
}

/// Re-exposes internal helpers to tests without widening the public API.
enum RarEngineTesting {
    static func reverseMappedName(_ key: String) -> [String] {
        RarEngine.reverseMappedNameForTesting(key)
    }
}
