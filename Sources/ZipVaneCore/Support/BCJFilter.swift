import Foundation
import ZipVaneL10n

/// BCJ x86 branch converter, ported from the LZMA SDK (`Bra86.c`).
///
/// Executables are full of `E8`/`E9` relative call/jump instructions whose
/// 32-bit targets differ from file to file, which ruins compression. BCJ turns
/// them into absolute addresses before compression and back afterwards; this is
/// the decoder direction. The bit mask remembers partially matched instructions
/// so that a byte sequence split across two blocks still converts correctly.
struct BCJX86Filter {

    private var mask: UInt32 = 0
    private var position: UInt32 = 0

    /// Converts in place. Call once per block, in stream order.
    mutating func decode(_ data: inout [UInt8]) {
        let size = data.count
        guard size >= 5 else {
            position &+= UInt32(size)
            return
        }
        var pos = 0
        let end = size - 4
        let ip = position &+ 5

        while true {
            var p = pos
            while p < end && (data[p] & 0xFE) != 0xE8 { p += 1 }
            let distance = p - pos
            pos = p
            if p >= end {
                mask = distance > 2 ? 0 : mask >> UInt32(distance)
                position &+= UInt32(size)
                return
            }
            if distance > 2 {
                mask = 0
            } else {
                mask >>= UInt32(distance)
                if mask != 0, mask > 4 || mask == 3 || BCJX86Filter.isMSByte(data[p + Int(mask >> 1) + 1]) {
                    mask = (mask >> 1) | 4
                    pos += 1
                    continue
                }
            }
            if BCJX86Filter.isMSByte(data[p + 4]) {
                var value = UInt32(data[p + 4]) << 24
                    | UInt32(data[p + 3]) << 16
                    | UInt32(data[p + 2]) << 8
                    | UInt32(data[p + 1])
                let current = ip &+ UInt32(pos)
                pos += 5
                value &-= current
                if mask != 0 {
                    let shift = (mask & 6) << 2
                    if BCJX86Filter.isMSByte(UInt8(truncatingIfNeeded: value >> shift)) {
                        value ^= (UInt32(0x100) << shift) &- 1
                        value &-= current
                    }
                    mask = 0
                }
                data[p + 1] = UInt8(truncatingIfNeeded: value)
                data[p + 2] = UInt8(truncatingIfNeeded: value >> 8)
                data[p + 3] = UInt8(truncatingIfNeeded: value >> 16)
                data[p + 4] = UInt8(truncatingIfNeeded: 0 &- ((value >> 24) & 1))
            } else {
                mask = (mask >> 1) | 4
                pos += 1
            }
        }
    }

    private static func isMSByte(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 0xFF
    }

    static func decode(_ data: Data) -> Data {
        var filter = BCJX86Filter()
        var bytes = [UInt8](data)
        filter.decode(&bytes)
        return Data(bytes)
    }
}

/// The remaining BCJ branch converters, ported from xz-utils `simple/*.c`
/// (decoder direction: relative branch immediates are converted back from
/// absolute form). Each one runs once over a complete solid block.
enum BCJFilters {

    /// ARM (32-bit): BL instructions, byte 3 == 0xEB.
    static func arm(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        let size = bytes.count - bytes.count % 4
        var i = 0
        while i < size {
            if bytes[i + 3] == 0xEB {
                var src = UInt32(bytes[i + 2]) << 16
                    | UInt32(bytes[i + 1]) << 8
                    | UInt32(bytes[i])
                src <<= 2
                let dest = src &- (UInt32(i) &+ 8)
                let value = dest >> 2
                bytes[i + 2] = UInt8(truncatingIfNeeded: value >> 16)
                bytes[i + 1] = UInt8(truncatingIfNeeded: value >> 8)
                bytes[i] = UInt8(truncatingIfNeeded: value)
            }
            i += 4
        }
        return Data(bytes)
    }

    /// ARM Thumb-2: BL pairs (0xF0.. / 0xF8.. halfwords), 2-byte stepping.
    static func armThumb(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        guard bytes.count >= 4 else { return data }
        let limit = bytes.count - 4
        var i = 0
        while i <= limit {
            if (bytes[i + 1] & 0xF8) == 0xF0 && (bytes[i + 3] & 0xF8) == 0xF8 {
                var src = (UInt32(bytes[i + 1]) & 7) << 19
                    | UInt32(bytes[i]) << 11
                    | (UInt32(bytes[i + 3]) & 7) << 8
                    | UInt32(bytes[i + 2])
                src <<= 1
                let dest = (src &- (UInt32(i) &+ 4)) >> 1
                bytes[i + 1] = 0xF0 | UInt8(truncatingIfNeeded: (dest >> 19) & 7)
                bytes[i] = UInt8(truncatingIfNeeded: dest >> 11)
                bytes[i + 3] = 0xF8 | UInt8(truncatingIfNeeded: (dest >> 8) & 7)
                bytes[i + 2] = UInt8(truncatingIfNeeded: dest)
                i += 2
            }
            i += 2
        }
        return Data(bytes)
    }

    /// PowerPC: branch opcodes (0x48/0x49/0x4A/0x4B with Link bit).
    static func powerPC(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        let size = bytes.count - bytes.count % 4
        var i = 0
        while i < size {
            if bytes[i] >> 2 == 0x12 && (bytes[i + 3] & 3) == 1 {
                let src = (UInt32(bytes[i]) & 3) << 24
                    | UInt32(bytes[i + 1]) << 16
                    | UInt32(bytes[i + 2]) << 8
                    | (UInt32(bytes[i + 3]) & 0xFFFF_FFFC)
                let dest = src &- UInt32(i)
                bytes[i] = 0x48 | UInt8(truncatingIfNeeded: (dest >> 24) & 3)
                bytes[i + 1] = UInt8(truncatingIfNeeded: dest >> 16)
                bytes[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                bytes[i + 3] &= 3
                bytes[i + 3] |= UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return Data(bytes)
    }

    /// SPARC: call/branch instructions with 30-bit immediates.
    static func sparc(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        let size = bytes.count - bytes.count % 4
        var i = 0
        while i < size {
            if (bytes[i] == 0x40 && (bytes[i + 1] & 0xC0) == 0)
                || (bytes[i] == 0x7F && (bytes[i + 1] & 0xC0) == 0xC0) {
                var src = UInt32(bytes[i]) << 24
                    | UInt32(bytes[i + 1]) << 16
                    | UInt32(bytes[i + 2]) << 8
                    | UInt32(bytes[i + 3])
                src <<= 2
                var dest = (src &- UInt32(i)) >> 2
                dest = (((0 &- ((dest >> 22) & 1)) << 22) & 0x3FFF_FFFF)
                    | (dest & 0x3F_FFFF)
                    | 0x4000_0000
                bytes[i] = UInt8(truncatingIfNeeded: dest >> 24)
                bytes[i + 1] = UInt8(truncatingIfNeeded: dest >> 16)
                bytes[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                bytes[i + 3] = UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return Data(bytes)
    }

    /// ARM64: BL (full 26-bit immediate) and ADRP (page-relative) instructions.
    static func arm64(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        let size = bytes.count - bytes.count % 4
        var i = 0
        while i < size {
            let pc = UInt32(i)
            let instr = UInt32(bytes[i])
                | UInt32(bytes[i + 1]) << 8
                | UInt32(bytes[i + 2]) << 16
                | UInt32(bytes[i + 3]) << 24

            if instr >> 26 == 0x25 {
                // BL: full 26-bit immediate.
                let src = instr
                let pcShifted = 0 &- (pc >> 2)
                let converted = 0x9400_0000 | ((src &+ pcShifted) & 0x03FF_FFFF)
                writeLE(converted, to: &bytes, at: i)
            } else if (instr & 0x9F00_0000) == 0x9000_0000 {
                // ADRP: page-relative immediate, ±512 MiB range.
                let src = ((instr >> 29) & 3) | ((instr >> 3) & 0x001F_FFFC)
                if (src &+ 0x0002_0000) & 0x001C_0000 != 0 {
                    i += 4
                    continue
                }
                let pcShifted = 0 &- (pc >> 12)
                let dest = src &+ pcShifted
                var converted = instr & 0x9000_001F
                converted |= (dest & 3) << 29
                converted |= (dest & 0x0003_FFFC) << 3
                converted |= (0 &- (dest & 0x0002_0000)) & 0x00E0_0000
                writeLE(converted, to: &bytes, at: i)
            }
            i += 4
        }
        return Data(bytes)
    }

    private static func writeLE(_ value: UInt32, to bytes: inout [UInt8], at index: Int) {
        bytes[index] = UInt8(truncatingIfNeeded: value)
        bytes[index + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[index + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[index + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }
}

/// XZ post-decompression filters (the entries before LZMA2 in a filter chain).
enum XZFilters {

    /// Applies the chain in reverse: the encoder ran them left to right, so the
    /// decoder has to unwind from the right.
    static func applyDecoding(_ filters: [XZDecoder.BlockFilter], to data: Data) throws -> Data {
        var result = data
        for filter in filters.reversed() {
            switch filter.id {
            case 0x03:
                guard let distanceByte = filter.properties.first else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("XZ Delta 属性缺失"))
                }
                result = applyDelta(result, distance: Int(distanceByte) + 1)
            case 0x04:
                result = BCJX86Filter.decode(result)
            case 0x05:
                result = BCJFilters.powerPC(result)
            case 0x07:
                result = BCJFilters.arm(result)
            case 0x08:
                result = BCJFilters.armThumb(result)
            case 0x09:
                result = BCJFilters.sparc(result)
            case 0x0A:
                result = BCJFilters.arm64(result)
            case 0x06:
                throw ArchiveError.unsupportedFeature(L10n.tr("XZ BCJ IA64 过滤器"))
            default:
                throw ArchiveError.unsupportedMethod(
                    format: "XZ",
                    method: "过滤器 \(String(filter.id, radix: 16))"
                )
            }
        }
        return result
    }

    static func applyDelta(_ data: Data, distance: Int) -> Data {
        guard distance > 0, data.count > distance else { return data }
        var bytes = [UInt8](data)
        for i in distance..<bytes.count {
            bytes[i] = bytes[i] &+ bytes[i - distance]
        }
        return Data(bytes)
    }
}
