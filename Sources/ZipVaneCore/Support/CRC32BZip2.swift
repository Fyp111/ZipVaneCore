import Foundation

/// BZIP2's own CRC-32: the same polynomial as ZIP/GZIP but computed MSB-first
/// (non-reflected) and stored complemented. Reusing `CRC32` here would reject
/// every valid stream, so the two live side by side.
enum BZ2CRC32 {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? ((crc << 1) ^ 0x04C1_1DB7) : (crc << 1)
            }
            table[i] = crc
        }
        return table
    }()

    static func update(_ crc: UInt32, with data: Data) -> UInt32 {
        var value = crc ^ UInt32.max
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                value = (value << 8) ^ table[Int((value >> 24) ^ UInt32(byte)) & 0xFF]
            }
        }
        return value ^ UInt32.max
    }

    static func checksum(_ data: Data) -> UInt32 {
        update(0, with: data)
    }
}
