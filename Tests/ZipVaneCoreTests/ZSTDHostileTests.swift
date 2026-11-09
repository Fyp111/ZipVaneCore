import XCTest
@testable import ZipVaneCore

/// 畸形 ZSTD 帧必须抛 `ArchiveError`，绝不能 trap。
///
/// 这些用例原先会让整个测试进程直接死掉（`0..<负数` 的区间构造 / 切片越界），
/// 而不是测试失败——所以它们同时充当「解码器边界检查还在」的守门测试。
final class ZSTDHostileTests: XCTestCase {

    /// 4 流字面量 + regeneratedSize 小于 6。
    ///
    /// `part = (size + 3) / 4` 在 size=5 时是 2，第 4 流目标长度 = 5 - 3×2 = -1，
    /// `for _ in 0..<target` 直接 fatalError。规范要求 4 流只在 ≥6 字节时出现，
    /// 解码器必须拒绝这种组合。
    func testFourStreamLiteralsWithImpossibleSizeThrows() {
        var frame: [UInt8] = []
        frame += [0x28, 0xB5, 0x2F, 0xFD]        // 帧魔数
        frame += [0x40]                          // fcsFlag=1（2 字节帧内容大小），非单段
        frame += [0x00]                          // 窗口描述符 → 1 KB 窗口
        frame += [0x10, 0x00]                    // 帧内容大小 = 16
        frame += [0x9D, 0x00, 0x00]              // 块头：last=1、type=2（压缩）、size=19
        // 字面量头（3 字节）：type=2 压缩、sizeFormat=1（4 流）
        // regeneratedSize = 5（bit4..13）、compressedSize = 16（bit14..23）
        frame += [0x56, 0x00, 0x04]
        frame += [0x81, 0x11]                    // Huffman 权重：2 个符号，权重 1/1
        frame += [0x02, 0x00, 0x02, 0x00, 0x02, 0x00]   // 流跳转表：3 段各 2 字节
        frame += [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

        XCTAssertThrowsError(try ZSTDDecoder.decode(Data(frame), emit: { _ in })) { error in
            // 必须**恰好**被这条前置条件拦下：如果只是「别的检查先报错」，
            // 说明构造的字节没走到 4 流那段，这个用例就守不住回归了。
            guard case let ArchiveError.corruptArchive(reason) = error else {
                return XCTFail("应该是 corruptArchive，实际是 \(error)")
            }
            XCTAssertTrue(reason.contains("四流"), "应命中四流长度检查，实际：\(reason)")
        }
    }
}
