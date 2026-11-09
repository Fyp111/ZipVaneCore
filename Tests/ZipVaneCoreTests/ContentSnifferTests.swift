import XCTest
@testable import ZipVaneCore

/// 文件头判定与「扩展名 vs 内容」的裁决规则。
final class ContentSnifferTests: XCTestCase {

    private let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [0x00, 0x00, 0x00, 0x0D]
    private let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0x20, count: 16)
    private let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04] + Array(repeating: 0x00, count: 28)

    private func content(_ bytes: [UInt8]) -> FileContent {
        ContentSniffer.sniff(header: Data(bytes))
    }

    // MARK: - 内容判定

    func testRecognisesImagesAndArchives() {
        XCTAssertEqual(content(png), .image("PNG"))
        XCTAssertEqual(content(jpeg), .image("JPEG"))
        XCTAssertEqual(content(zip), .archive(.zip))
    }

    func testRecognisesTextAndBinaryAndEmpty() {
        XCTAssertEqual(content(Array("第一行\n第二行\n".utf8)), .text)
        XCTAssertEqual(content([0x00, 0x01, 0x02, 0x00]), .binary)
        XCTAssertEqual(content([]), .empty)
    }

    func testRarAndSevenZipUseMagicNotName() {
        XCTAssertEqual(content([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00]), .archive(.sevenZip))
        XCTAssertEqual(content(Array("Rar!\u{1A}\u{07}\u{01}\u{00}".utf8)), .archive(.rar))
    }

    // MARK: - 裁决

    func testImageRenamedToArchiveConflicts() {
        let verdict = ContentInspector.verdict(declared: .archive, fileName: "照片.zip", content: .image("PNG"))
        XCTAssertEqual(verdict, .conflict)
    }

    func testArchiveRenamedToImageConflicts() {
        let verdict = ContentInspector.verdict(declared: .image, fileName: "包.png", content: .archive(.zip))
        XCTAssertEqual(verdict, .conflict)
    }

    func testSameFamilyIsConsistent() {
        XCTAssertEqual(
            ContentInspector.verdict(declared: .image, fileName: "照片.png", content: .image("JPEG")),
            .consistent
        )
    }

    func testZipBasedDocumentIsConsistent() {
        XCTAssertEqual(
            ContentInspector.verdict(declared: .document, fileName: "报告.docx", content: .archive(.zip)),
            .consistent
        )
        // 同一份内容换个 .txt 名字就说不通了。
        XCTAssertEqual(
            ContentInspector.verdict(declared: .document, fileName: "报告.txt", content: .archive(.zip)),
            .conflict
        )
    }

    func testTextIsWeakEvidence() {
        // SVG / Markdown 本来就是文本，声明成图片不算矛盾。
        XCTAssertEqual(
            ContentInspector.verdict(declared: .image, fileName: "图标.svg", content: .text),
            .consistent
        )
        // 但压缩包不可能是纯文本。
        XCTAssertEqual(
            ContentInspector.verdict(declared: .archive, fileName: "说明.zip", content: .text),
            .conflict
        )
    }

    func testUnreadableContentNeverConflicts() {
        XCTAssertEqual(
            ContentInspector.verdict(declared: .archive, fileName: "a.zip", content: .binary),
            .undetermined
        )
        XCTAssertEqual(
            ContentInspector.verdict(declared: .archive, fileName: "b.zip", content: .empty),
            .undetermined
        )
    }
}
