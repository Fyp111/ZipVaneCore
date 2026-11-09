import Foundation

/// Table driven CRC-64/XZ (ECMA-182 polynomial), used by the XZ container.
enum CRC64 {
    private static let table: [UInt64] = {
        var table = [UInt64](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt64(i)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (0xC96C_5795_D787_0F42 ^ (crc >> 1)) : (crc >> 1)
            }
            table[i] = crc
        }
        return table
    }()

    /// Incremental update; the accumulator is carried in final (inverted) form,
    /// exactly like `CRC32.update`, so callers can start from 0.
    static func update(_ crc: UInt64, with data: Data) -> UInt64 {
        var value = crc ^ UInt64.max
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                value = table[Int((value ^ UInt64(byte)) & 0xFF)] ^ (value >> 8)
            }
        }
        return value ^ UInt64.max
    }

    static func checksum(_ data: Data) -> UInt64 {
        update(0, with: data)
    }
}
