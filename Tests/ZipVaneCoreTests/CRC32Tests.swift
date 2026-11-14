import Foundation
import Testing
@testable import ZipVaneCore

/// CRC32 换成 8 字节切片查表后，这里钉住三件事：标准向量、分块链式更新一致、
/// 与逐字节参考实现在任意长度上完全等价。
@Suite("CRC32")
struct CRC32Tests {

    /// 教科书实现，只用来对照。
    private func reference(_ bytes: [UInt8], seed: UInt32 = 0) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
            }
            table[i] = crc
        }
        var value = seed ^ 0xFFFF_FFFF
        for byte in bytes {
            value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8)
        }
        return value ^ 0xFFFF_FFFF
    }

    @Test("标准向量")
    func knownVector() {
        #expect(CRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926)
        #expect(CRC32.checksum(Data()) == 0)
        #expect(CRC32.checksum(Data("a".utf8)) == 0xE8B7_BE43)
    }

    @Test("任意长度与逐字节实现一致")
    func matchesReference() {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for length in 0...80 {
            var bytes = [UInt8]()
            bytes.reserveCapacity(length)
            for _ in 0..<length {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes.append(UInt8(truncatingIfNeeded: seed >> 33))
            }
            let got = CRC32.update(0, with: Data(bytes))
            #expect(got == reference(bytes), "长度 \(length) 不一致")
        }
    }

    @Test("分块更新等于一次性更新")
    func chaining() {
        let bytes = (0..<1000).map { UInt8($0 % 251) }
        let whole = CRC32.update(0, with: Data(bytes))
        for split in [1, 7, 8, 9, 333, 999] {
            let first = CRC32.update(0, with: Data(bytes[0..<split]))
            let second = CRC32.update(first, with: Data(bytes[split...]))
            #expect(second == whole, "切分点 \(split) 不一致")
        }
    }
}
