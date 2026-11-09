import XCTest
@testable import ZipVaneCore

/// 三档压缩对**真实内容**的体积单调性。
///
/// 伪装随机字节的「假 JPEG」三档都回退存储、大小相同；只有真 JPEG 才能验证
/// 「标准 ≥ 一般 ≥ 强力」这条用户看得见的排序。资源是一张 431 KB 的实拍
/// 照片（NASA 公有领域影像，与 Tools/demo-assets 同源）。
final class CompressionTiersTests: XCTestCase {

    private var workRoot: URL!
    private var jpegURL: URL!

    override func setUpWithError() throws {
        workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneTiers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)

        // SPM 在 `swift test` 下的资源 bundle 查找不稳定，直接从源码树定位：
        // 本文件与 Resources/ 同目录。
        let sourceFile = URL(fileURLWithPath: #filePath)
        let resource = sourceFile.deletingLastPathComponent()
            .appendingPathComponent("Resources/earth.jpg")
        guard FileManager.default.fileExists(atPath: resource.path) else {
            XCTFail("缺少测试资源 earth.jpg：\(resource.path)")
            return
        }
        jpegURL = workRoot.appendingPathComponent("earth.jpg")
        try FileManager.default.copyItem(at: resource, to: jpegURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workRoot)
    }

    private func pack(_ mode: CompressionMode, name: String) throws -> ArchiveWriteResult {
        let target = workRoot.appendingPathComponent(name)
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .zip, compression: mode)
        )
        try writer.add(jpegURL)
        return try writer.finish()
    }

    /// 真 JPEG 三档严格递减：标准（store）> 一般（deflate 6）> 强力（BZIP2 -9）。
    func testTiersAreMonotonicOnRealJpeg() throws {
        let sourceBytes = try Data(contentsOf: jpegURL)

        let standard = try pack(.standard, name: "std.zip")
        let normal = try pack(.normal, name: "normal.zip")
        let strong = try pack(.strong, name: "strong.zip")

        XCTAssertLessThan(normal.archiveBytes, standard.archiveBytes,
                          "一般档必须比标准档小（一般=\(normal.archiveBytes) 标准=\(standard.archiveBytes)）")
        XCTAssertLessThan(strong.archiveBytes, normal.archiveBytes,
                          "强力档必须比一般档小（强力=\(strong.archiveBytes) 一般=\(normal.archiveBytes)）")
        XCTAssertLessThanOrEqual(strong.archiveBytes, Int64(sourceBytes.count),
                                 "三档都不应比原文件大")
    }

    /// 强力档的 BZIP2 条目（method 12）必须能被自己的解压器还原。
    func testStrongTierBzip2EntryRoundTrips() throws {
        let sourceBytes = try Data(contentsOf: jpegURL)
        let target = workRoot.appendingPathComponent("strong.zip")
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .zip, compression: .strong)
        )
        try writer.add(jpegURL, as: "earth.jpg")
        _ = try writer.finish()

        // 先确认条目确实走了 BZIP2（真 JPEG 上它必须赢过 deflate）：
        // 本地文件头 PK\x03\x04 的第 8–9 字节是 compression method。
        let bytes = try Data(contentsOf: target)
        XCTAssertEqual(bytes.prefix(4), Data([0x50, 0x4B, 0x03, 0x04]))
        let method = UInt16(bytes[bytes.startIndex + 8]) | (UInt16(bytes[bytes.startIndex + 9]) << 8)
        XCTAssertEqual(method, 12, "真 JPEG 在强力档应写成 BZIP2 条目")

        let archive = try Archive(url: target)
        let destination = workRoot.appendingPathComponent("out")
        try archive.extractSync(to: destination, options: ExtractOptions())
        let restored = try Data(contentsOf: destination.appendingPathComponent("earth.jpg"))
        XCTAssertEqual(restored, sourceBytes, "BZIP2 条目解出的字节必须与源一致")
    }

    /// 白名单大文件（≥ 64 MB 的已压格式）三档全部直接存储。
    func testLargePrecompressedFileAlwaysStores() throws {
        // 不真的造 64 MB 文件：直接走 IncompressibleContent 的判定单测足够，
        // 打包路径与「小文件标准档 store」共用同一分支。
        XCTAssertTrue(IncompressibleContent.skipsCompression(
            URL(fileURLWithPath: "/x/movie.mp4"),
            byteCount: 65 * 1024 * 1024
        ))
        XCTAssertFalse(IncompressibleContent.skipsCompression(
            URL(fileURLWithPath: "/x/photo.jpg"),
            byteCount: 695 * 1024
        ))
        XCTAssertFalse(IncompressibleContent.skipsCompression(
            URL(fileURLWithPath: "/x/notes.txt"),
            byteCount: 100 * 1024 * 1024
        ))
    }
}
