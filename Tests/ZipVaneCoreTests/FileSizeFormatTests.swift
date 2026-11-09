import XCTest

@testable import ZipVaneCore

/// 全仓唯一的大小格式化入口。
final class FileSizeFormatTests: XCTestCase {

    /// 回归：千位分隔串是 String，必须用 %@ 占位。曾经的 `%lld` 把字符串
    /// 的字节当整数读，属性页出现「-7,097,916,528,341,378,994 字节」。
    func testDetailedShowsExactBytesWithoutGarbage() {
        let text = FileSizeFormat.detailed(7_097_916_528)

        // 精确字节逐位出现（分隔符随 locale，可能是 , 或别的）。
        let digits = text.filter(\.isNumber)
        XCTAssertTrue(digits.contains("7097916528"), text)
        // 不可能有负号。
        XCTAssertFalse(text.contains("-"), text)
    }

    /// 小于 1KB 时本身已是精确值，不再附括号。
    func testSmallValuesStayReadable() {
        XCTAssertEqual(FileSizeFormat.detailed(512), FileSizeFormat.text(512))
    }
}
