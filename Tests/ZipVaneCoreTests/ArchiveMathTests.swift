import XCTest
@testable import ZipVaneCore

/// Hostile archive headers must fail with an error, never with a trap.
final class ArchiveMathTests: XCTestCase {

    func testIntConversionRejectsOversizedFields() {
        XCTAssertEqual(try? ArchiveMath.int(42, "尺寸"), 42)
        XCTAssertThrowsError(try ArchiveMath.int(UInt64(Int.max), limit: 1024, "尺寸"))
        XCTAssertThrowsError(try ArchiveMath.int(UInt64.max, "尺寸"))
    }

    func testCountRejectsAbsurdEntryCounts() {
        XCTAssertEqual(try? ArchiveMath.count(7), 7)
        XCTAssertThrowsError(try ArchiveMath.count(UInt64(ArchiveMath.maxEntryCount) + 1))
        XCTAssertThrowsError(try ArchiveMath.count(UInt64.max))
    }

    func testAllocationRejectsBuffersBeyondMemoryBudget() {
        XCTAssertEqual(try? ArchiveMath.allocation(1 << 20, "块"), 1 << 20)
        XCTAssertThrowsError(try ArchiveMath.allocation(ArchiveMath.maxInMemoryBytes + 1, "块"))
    }

    func testTotalSaturatesInsteadOfOverflowing() {
        XCTAssertEqual(ArchiveMath.total([Int64(1), 2, 3]), 6)
        XCTAssertEqual(ArchiveMath.total([Int64.max, Int64.max]), Int64.max)
        XCTAssertEqual(ArchiveMath.total([Int64.max, 10]), Int64.max)
        // Negative sizes are ignored so a broken header cannot shrink the total.
        XCTAssertEqual(ArchiveMath.total([Int64(-5), 8]), 8)
    }

    func testClampedInt64KeepsHugeSizesRepresentable() {
        XCTAssertEqual(ArchiveMath.clampedInt64(0), 0)
        XCTAssertEqual(ArchiveMath.clampedInt64(UInt64(Int64.max)), Int64.max)
        XCTAssertEqual(ArchiveMath.clampedInt64(UInt64.max), Int64.max)
    }

    func testSubtractNeverUnderflows() {
        XCTAssertEqual(ArchiveMath.subtract(10, 4), 6)
        XCTAssertEqual(ArchiveMath.subtract(4, 10), 0)
    }

    /// 7z 头部声明两个 5 EB 的 packSize/子流尺寸时，`reduce(0, +)` 会在校验
    /// 之前就 trap；饱和求和让它走到「超出文件范围」的正常报错路径。
    func testSaturatingSumsNeverTrap() {
        XCTAssertEqual(ArchiveMath.sum([UInt64(1), UInt64(2)]), 3)
        XCTAssertEqual(ArchiveMath.sum([UInt64]()), 0)
        XCTAssertEqual(ArchiveMath.sum([UInt64.max, 1]), UInt64.max)
        XCTAssertEqual(ArchiveMath.add(UInt64.max, 1), UInt64.max)
        XCTAssertEqual(ArchiveMath.add(7, 8), 15)
        XCTAssertEqual(ArchiveMath.sum([UInt64(1 << 40), UInt64(1 << 40)]), 1 << 41)
    }

    func testEntriesTotalSaturates() {
        let entries = [
            ArchiveEntry(index: 0, path: "a.bin", isDirectory: false, uncompressedSize: Int64.max, compressedSize: 1),
            ArchiveEntry(index: 1, path: "b.bin", isDirectory: false, uncompressedSize: Int64.max, compressedSize: 1)
        ]
        XCTAssertEqual(entries.totalUncompressedSize, Int64.max)
    }

    /// A 7z header claiming 4 EB of output used to trap inside `Int(_:)`.
    func testSevenZipHeaderWithHugeNumbersThrows() throws {
        // Header: kHeader(0x01) + FilesInfo(0x05) + count = 0xFF.. (UInt64.max)
        var bytes: [UInt8] = [0x01, 0x05]
        bytes.append(contentsOf: Array(repeating: 0xFF, count: 9))
        let data = Data(bytes)
        XCTAssertThrowsError(try SevenZipParser.parseHeader(data))
    }
}
