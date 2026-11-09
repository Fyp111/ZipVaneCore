import XCTest
@testable import ZipVaneCore

final class ArchiveTests: XCTestCase {

    private var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
    }

    private func makeDestination() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func assertSampleContents(at root: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let a = root.appendingPathComponent("a.txt")
        let b = root.appendingPathComponent("sub/b.txt")
        let numbers = root.appendingPathComponent("sub/numbers.txt")
        let text = try String(contentsOf: a, encoding: .utf8)
        XCTAssertEqual(text, "hello zipvane\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "中文内容测试\n", file: file, line: line)
        let numberText = try String(contentsOf: numbers, encoding: .utf8)
        XCTAssertEqual(numberText.split(separator: "\n").count, 20_000, file: file, line: line)
        XCTAssertTrue(numberText.hasSuffix("20000\n"), file: file, line: line)
    }

    // MARK: - Detection

    func testFormatDetection() throws {
        XCTAssertEqual(Archive.probe(url: fixtures.appendingPathComponent("sample.zip")), .zip)
        XCTAssertEqual(Archive.probe(url: fixtures.appendingPathComponent("sample.tar")), .tar)
        XCTAssertEqual(Archive.probe(url: fixtures.appendingPathComponent("sample.tar.gz")), .tarGz)
        XCTAssertEqual(Archive.probe(url: fixtures.appendingPathComponent("sample.7z")), .sevenZip)
        XCTAssertEqual(Archive.probe(url: fixtures.appendingPathComponent("lzma2.7z")), .sevenZip)
    }

    // MARK: - ZIP

    func testZipExtraction() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("sample.zip"))
        XCTAssertEqual(archive.format, .zip)
        XCTAssertTrue(archive.entries.contains { $0.path == "sub/b.txt" })
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let result = try archive.extractSync(to: destination)
        XCTAssertGreaterThan(result.extractedEntries, 0)
        try assertSampleContents(at: destination)
    }

    func testZipPassword() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("encrypted.zip"))
        XCTAssertTrue(archive.isEncrypted)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }

        XCTAssertThrowsError(try archive.extractSync(to: destination)) { error in
            XCTAssertEqual(error as? ArchiveError, .passwordRequired)
        }
        XCTAssertThrowsError(try archive.extractSync(
            to: destination,
            options: ExtractOptions(password: "nope")
        )) { error in
            XCTAssertEqual(error as? ArchiveError, .wrongPassword)
        }
        let result = try archive.extractSync(
            to: destination,
            options: ExtractOptions(password: "secret")
        )
        XCTAssertGreaterThan(result.extractedEntries, 0)
        try assertSampleContents(at: destination)
    }

    func testZipSlipIsRejected() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("sample.zip"))
        let entries = archive.entries.filter { $0.path.contains("..") }
        XCTAssertTrue(entries.isEmpty)
        XCTAssertNil(PathSanitizer.sanitize("../../etc/passwd"))
        XCTAssertEqual(PathSanitizer.sanitize("/absolute/path"), "absolute/path")
    }

    // MARK: - TAR / GZIP

    func testTarExtraction() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("sample.tar"))
        XCTAssertEqual(archive.format, .tar)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try archive.extractSync(to: destination)
        try assertSampleContents(at: destination)
    }

    func testTarGzExtraction() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("sample.tar.gz"))
        XCTAssertEqual(archive.format, .tarGz)
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try archive.extractSync(to: destination)
        try assertSampleContents(at: destination)
    }

    // MARK: - 7-Zip

    func testSevenZipVariants() throws {
        for name in ["sample.7z", "lzma2.7z", "lzma1.7z", "copy.7z", "delta.7z"] {
            let url = fixtures.appendingPathComponent(name)
            let archive = try Archive(url: url)
            XCTAssertEqual(archive.format, .sevenZip, name)
            XCTAssertTrue(archive.entries.contains { $0.name == "b.txt" }, name)

            let destination = try makeDestination()
            defer { try? FileManager.default.removeItem(at: destination) }
            _ = try archive.extractSync(to: destination)

            // py7zr stored the payload under a "pack/" prefix, libarchive at the root.
            let candidates = [destination, destination.appendingPathComponent("pack")]
            var verified = false
            for root in candidates {
                if FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path) {
                    try assertSampleContents(at: root)
                    verified = true
                    break
                }
            }
            XCTAssertTrue(verified, "\(name) 未解出预期文件")
        }
    }

    func testSevenZipReadData() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("lzma2.7z"))
        guard let entry = archive.entries.first(where: { $0.name == "b.txt" }) else {
            return XCTFail("缺少 b.txt")
        }
        let data = try archive.readData(of: entry)
        XCTAssertEqual(String(data: data, encoding: .utf8), "中文内容测试\n")
    }

    // MARK: - Progress & cancellation

    func testProgressAndCancellation() throws {
        let archive = try Archive(url: fixtures.appendingPathComponent("sample.zip"))
        let destination = try makeDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        let control = ExtractionControl()
        var updates = 0
        control.cancel()
        XCTAssertThrowsError(try archive.extractSync(to: destination, control: control, progress: { _ in
            updates += 1
        })) { error in
            XCTAssertEqual(error as? ArchiveError, .cancelled)
        }
        XCTAssertEqual(updates, 0)
    }

    // MARK: - Implicit folders

    func testChildrenSynthesizesImplicitFolders() {
        // Zips written without directory entries (e.g. Python's zipfile) must
        // still browse as a folder tree.
        let entries = [
            ArchiveEntry(index: 0, path: "视频/示例视频.mp4", isDirectory: false, uncompressedSize: 10, compressedSize: 10),
            ArchiveEntry(index: 1, path: "文档/嵌套/指南.md", isDirectory: false, uncompressedSize: 5, compressedSize: 5),
            ArchiveEntry(index: 2, path: "readme.txt", isDirectory: false, uncompressedSize: 3, compressedSize: 3),
        ]
        let root = ArchiveEntry.children(of: nil, in: entries)
        XCTAssertEqual(root.filter(\.isDirectory).map(\.name).sorted(), ["文档", "视频"])
        XCTAssertEqual(root.filter { !$0.isDirectory }.map(\.name), ["readme.txt"])

        let video = ArchiveEntry.children(of: "视频", in: entries)
        XCTAssertEqual(video.map(\.name), ["示例视频.mp4"])

        let docs = ArchiveEntry.children(of: "文档", in: entries)
        XCTAssertEqual(docs.filter(\.isDirectory).map(\.name), ["嵌套"])

        let nested = ArchiveEntry.children(of: "文档/嵌套", in: entries)
        XCTAssertEqual(nested.map(\.name), ["指南.md"])

        // Explicit directory entries are not duplicated.
        let explicit = [
            ArchiveEntry(index: 0, path: "视频/", isDirectory: true, uncompressedSize: 0, compressedSize: 0),
            ArchiveEntry(index: 1, path: "视频/示例视频.mp4", isDirectory: false, uncompressedSize: 10, compressedSize: 10),
        ]
        XCTAssertEqual(ArchiveEntry.children(of: nil, in: explicit).count, 1)
    }
}

/// 引擎注册表必须覆盖 `ArchiveFormat` 的每一个 case：新增格式时漏登记
/// 注册表，会在运行时才炸成「无法识别的压缩格式」。
final class EngineRegistryCoverageTests: XCTestCase {
    func testEngineRegistryCoversAllFormats() {
        let missing = ArchiveFormat.allCases.filter { Archive.engineBuilders[$0] == nil }
        XCTAssertTrue(missing.isEmpty, "引擎注册表缺少：\(missing.map(\.rawValue))")
    }
}
