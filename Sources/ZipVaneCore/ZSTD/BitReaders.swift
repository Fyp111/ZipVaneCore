import Foundation
import ZipVaneL10n

// MARK: - Bit readers

/// Reads bits starting from the end of the byte array (MSB of last byte
/// first), skipping the final 1-marker and its padding zeros. `read(n)`
/// assembles the value with the first bit read as its most significant bit —
/// exactly matching zstd's BIT_readBits.
struct BackwardBitReader {
    let bytes: [UInt8]
    let totalBits: Int
    var bitsFromEnd: Int

    init(bytes: [UInt8]) throws {
        self.bytes = bytes
        totalBits = bytes.count * 8
        guard let last = bytes.last, last != 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 位流末字节为空"))
        }
        bitsFromEnd = last.leadingZeroBitCount + 1
    }

    var remainingBits: Int { totalBits - bitsFromEnd }

    mutating func read(_ count: Int) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<count {
            value = (value << 1) | UInt32(bit(at: bitsFromEnd))
            bitsFromEnd += 1
        }
        return value
    }

    func peek(_ count: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<count {
            value = (value << 1) | UInt32(bit(at: bitsFromEnd + i))
        }
        return value
    }

    mutating func consume(_ count: Int) {
        bitsFromEnd += count
    }

    private func bit(at position: Int) -> Int {
        guard position < totalBits else { return 0 }   // padding below stream start
        let byteIndex = bytes.count - 1 - position / 8
        let bitIndex = 7 - position % 8
        return Int((bytes[byteIndex] >> bitIndex) & 1)
    }
}

/// Forward reader, LSB-first within little-endian bytes — used only for the
/// FSE table description (matches FSE_readNCount's 32-bit window semantics).
struct ForwardBitReader {
    let data: [UInt8]
    var bitPosition: Int

    init(data: [UInt8], startBit: Int) {
        self.data = data
        bitPosition = startBit
    }

    mutating func read(_ count: Int) -> Int {
        let value = peek(count)
        bitPosition += count
        return value
    }

    func peek(_ count: Int) -> Int {
        var value = 0
        for i in 0..<count {
            value |= bit(at: bitPosition + i) << i
        }
        return value
    }

    mutating func consume(_ count: Int) {
        bitPosition += count
    }

    private func bit(at position: Int) -> Int {
        let byteIndex = position / 8
        guard byteIndex < data.count else { return 0 }
        return Int((data[byteIndex] >> (position % 8)) & 1)
    }
}
