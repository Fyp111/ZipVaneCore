import XCTest
@testable import ZipVaneCore

/// GZIP 容器的回归用例：尾部校验、多成员、截断/损坏必须报错。
///
/// 背景：`GzipWriter` 曾把 CRC32/ISIZE 按**压缩后**字节计算，产出的 `.gz`
/// 被系统 `gzip -t` 判 `crc error`；读取端也从不校验尾部，于是自产自读一直
/// 「正常」。这三条用例把两侧都钉住。
final class GzipPayloadTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zv-gzip-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func writeGzip(_ data: Data, name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try GzipWriter.compress(data, modificationDate: Date()).write(to: url)
        return url
    }

    private func decode(_ url: URL) throws -> Data {
        let out = root.appendingPathComponent("out-\(UUID().uuidString)")
        try GzipPayloadDecoder().decode(url: url, to: out)
        return try Data(contentsOf: out)
    }

    func testTrailerCarriesPlaintextChecksumAndSize() throws {
        let plain = Data(repeating: 0x5A, count: 200_000)
        let url = try writeGzip(plain, name: "plain.gz")
        let bytes = [UInt8](try Data(contentsOf: url))
        XCTAssertGreaterThan(bytes.count, 8)

        let trailer = Array(bytes.suffix(8))
        let crc = UInt32(trailer[0])
            | (UInt32(trailer[1]) << 8)
            | (UInt32(trailer[2]) << 16)
            | (UInt32(trailer[3]) << 24)
        let size = UInt32(trailer[4])
            | (UInt32(trailer[5]) << 8)
            | (UInt32(trailer[6]) << 16)
            | (UInt32(trailer[7]) << 24)

        XCTAssertEqual(crc, CRC32.checksum(plain), "尾部 CRC 必须按明文算")
        XCTAssertEqual(size, UInt32(truncatingIfNeeded: plain.count), "ISIZE 必须是明文长度")
        XCTAssertEqual(try decode(url), plain)
    }

    func testTruncatedGzipIsRejected() throws {
        let url = try writeGzip(Data(repeating: 7, count: 5_000), name: "full.gz")
        var bytes = try Data(contentsOf: url)
        bytes.removeLast(8)   // 砍掉尾部校验
        let truncated = root.appendingPathComponent("truncated.gz")
        try bytes.write(to: truncated)
        XCTAssertThrowsError(try decode(truncated))
    }

    func testCorruptTrailerIsRejected() throws {
        let url = try writeGzip(Data("hello gzip".utf8), name: "crc.gz")
        var bytes = try Data(contentsOf: url)
        let crcIndex = bytes.count - 8
        bytes[crcIndex] ^= 0xFF
        let corrupt = root.appendingPathComponent("corrupt.gz")
        try bytes.write(to: corrupt)
        XCTAssertThrowsError(try decode(corrupt))
    }

    func testConcatenatedMembersAreAllDecoded() throws {
        let first = Data("first member\n".utf8)
        let second = Data("second member\n".utf8)
        let a = try Data(contentsOf: try writeGzip(first, name: "a.gz"))
        let b = try Data(contentsOf: try writeGzip(second, name: "b.gz"))
        let joined = root.appendingPathComponent("joined.gz")
        try (a + b).write(to: joined)

        XCTAssertEqual(try decode(joined), first + second)
    }
}

/// TAR 解析的畸形输入用例：PAX 记录声明长度小于前缀时不得越界切片。
final class TarHeaderRobustnessTests: XCTestCase {

    func testShortPaxRecordDoesNotCrash() {
        // "1 x\n"：长度字段声称整条记录只有 1 字节，连 "1 " 前缀都装不下。
        let payload = Data("1 x\n".utf8)
        let parsed = TarEngine.parsePAX(payload)
        XCTAssertTrue(parsed.isEmpty)
    }

    func testWellFormedPaxRecordIsParsed() throws {
        let record = TarWriter.paxRecord(key: "path", value: "照片/2026/报告.txt")
        let parsed = TarEngine.parsePAX(record)
        XCTAssertEqual(parsed["path"], "照片/2026/报告.txt")
    }
}
