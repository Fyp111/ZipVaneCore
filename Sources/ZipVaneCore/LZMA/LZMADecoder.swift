import Foundation
import ZipVaneL10n

/// LZMA decoder. Implements the classic LZMA1 state machine (12 states, 4 rep
/// distances, literal/length/distance models) and is reused by the LZMA2 chunk
/// layer, which only adds chunk framing on top.
///
/// Layout of the probability table follows the LZMA SDK exactly, so the offsets
/// below can be cross-checked against `LzmaDec.c`.
final class LZMADecoder {

    // Probabilities
    private let table: ProbabilityTable
    private let isMatchOffset = 0
    private let isRepOffset = 12 * 16
    private let isRepG0Offset = 12 * 16 + 12
    private let isRepG1Offset = 12 * 16 + 24
    private let isRepG2Offset = 12 * 16 + 36
    private let isRep0LongOffset = 12 * 16 + 48
    private let posSlotOffset = 12 * 16 + 48 + 12 * 16
    private let specPosOffset = 12 * 16 + 48 + 12 * 16 + 4 * 64
    private let alignOffset = 12 * 16 + 48 + 12 * 16 + 4 * 64 + 114
    private let lengthOffset = 12 * 16 + 48 + 12 * 16 + 4 * 64 + 114 + 16
    /// LZMA keeps a second, independent length model for rep matches. Forgetting
    /// it silently shifts every literal probability by 514 entries.
    private let repLengthOffset = 12 * 16 + 48 + 12 * 16 + 4 * 64 + 114 + 16 + 514
    private let literalOffset = 12 * 16 + 48 + 12 * 16 + 4 * 64 + 114 + 16 + 514 + 514

    let lc: Int
    let lp: Int
    private(set) var pb: Int
    private let dictionarySize: Int

    private var window: [UInt8]
    private let mask: Int
    private var position: Int = 0
    private var state = 0
    private var reps: [UInt32] = [0, 0, 0, 0]

    private var pending: [UInt8] = []
    private let sink: (Data) throws -> Void
    private(set) var totalProduced: Int = 0

    /// - Parameters:
    ///   - properties: 5 bytes (lc/lp/pb + dictionary size) for LZMA1, or the
    ///     1 byte lc/lp/pb descriptor used by LZMA2 chunks.
    ///   - dictionarySize: dictionary from the coder properties.
    ///   - expectedOutput: total bytes this stream will produce, when known.
    ///     The sliding window is sized from it so a 100 MB dictionary does not
    ///     allocate 100 MB on a phone.
    init(
        properties: Data,
        dictionarySize: Int,
        expectedOutput: Int,
        sink: @escaping (Data) throws -> Void
    ) throws {
        guard let first = properties.first else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZMA 属性为空"))
        }
        var propByte = first
        if properties.count >= 5 {
            // LZMA1 properties: d = byte0, then 4-byte little endian dictionary.
            self.dictionarySize = Int(UInt32(properties[properties.startIndex + 1])
                | (UInt32(properties[properties.startIndex + 2]) << 8)
                | (UInt32(properties[properties.startIndex + 3]) << 16)
                | (UInt32(properties[properties.startIndex + 4]) << 24))
        } else {
            self.dictionarySize = dictionarySize
        }
        if propByte >= 9 * 5 * 5 {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZMA 属性无效"))
        }
        self.lc = Int(propByte % 9)
        propByte /= 9
        self.lp = Int(propByte % 5)
        self.pb = Int(propByte / 5)

        let literalCount = 0x300 << (lc + lp)
        let total = literalOffset + literalCount
        self.table = ProbabilityTable(count: total)

        let wanted: Int
        if expectedOutput > 0 {
            wanted = min(max(expectedOutput, 4096), max(self.dictionarySize, 4096))
        } else {
            wanted = min(max(self.dictionarySize, 4096), 1 << 26)
        }
        // Both branches above are fed from header-declared values (a crafted
        // 7z LZMA2 stream can claim a 4 GB dictionary). Never allocate more
        // than the platform-sane ceiling for the sliding window.
        let capped = min(max(wanted, 4096), 1 << 28)   // 256 MiB hard ceiling
        var size = 4096
        while size < capped { size <<= 1 }
        self.window = [UInt8](repeating: 0, count: size)
        self.mask = size - 1
        self.sink = sink
    }

    var propertiesSummary: String { "lc=\(lc) lp=\(lp) pb=\(pb) dict=\(dictionarySize)" }

    // MARK: - Resets

    func resetState() {
        table.reset()
        state = 0
        reps = [0, 0, 0, 0]
    }

    func resetDictionary() {
        position = 0
        for i in 0..<window.count { window[i] = 0 }
    }

    // MARK: - Decoding

    func flush() throws {
        guard !pending.isEmpty else { return }
        let data = Data(pending)
        pending.removeAll(keepingCapacity: true)
        try sink(data)
    }

    /// Decodes exactly `outputSize` bytes. The caller owns the range decoder so
    /// LZMA2 can frame individual chunks.
    func decode(_ rc: RangeDecoder, outputSize: Int) throws {
        let pbMask = (1 << pb) - 1
        let lpMask = (1 << lp) - 1
        var produced = 0
        let p = table.pointer

        while produced < outputSize {
            let posState = position & pbMask
            let index = state << 4 | posState

            if rc.decodeBit(p + isMatchOffset + index) == 0 {
                // ---- literal ----
                let prevByte = position > 0 ? window[(position - 1) & mask] : 0
                let literalState = ((position & lpMask) << lc) + (Int(prevByte) >> (8 - lc))
                let base = literalOffset + literalState * 0x300
                var symbol: UInt32
                if state >= 7 {
                    var matchByte = Int(window[(position - Int(reps[0]) - 1) & mask])
                    symbol = 1
                    while symbol < 0x100 {
                        let matchBit = UInt32((matchByte >> 7) & 1)
                        matchByte <<= 1
                        let bit = rc.decodeBit(p + base + Int((1 + matchBit) << 8) + Int(symbol))
                        symbol = (symbol << 1) | bit
                        if matchBit != bit {
                            while symbol < 0x100 {
                                symbol = (symbol << 1) | rc.decodeBit(p + base + Int(symbol))
                            }
                            break
                        }
                    }
                } else {
                    symbol = 1
                    while symbol < 0x100 {
                        symbol = (symbol << 1) | rc.decodeBit(p + base + Int(symbol))
                    }
                }
                append(UInt8(symbol & 0xFF))
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
                produced += 1
                if pending.count >= 256 * 1024 { try flush() }
            } else {
                // ---- match / rep ----
                var length: Int
                var distance: Int

                if rc.decodeBit(p + isRepOffset + state) == 1 {
                    if rc.decodeBit(p + isRepG0Offset + state) == 0 {
                        if rc.decodeBit(p + isRep0LongOffset + index) == 0 {
                            // Short rep: single byte at rep0.
                            state = state < 7 ? 9 : 11
                            guard Int(reps[0]) + 1 <= position else {
                                throw ArchiveError.corruptArchive(reason: L10n.tr("LZMA 距离越界"))
                            }
                            append(window[(position - Int(reps[0]) - 1) & mask])
                            produced += 1
                            if pending.count >= 256 * 1024 { try flush() }
                            continue
                        }
                        distance = Int(reps[0])
                    } else {
                        if rc.decodeBit(p + isRepG1Offset + state) == 0 {
                            distance = Int(reps[1])
                        } else {
                            if rc.decodeBit(p + isRepG2Offset + state) == 0 {
                                distance = Int(reps[2])
                            } else {
                                distance = Int(reps[3])
                                reps[3] = reps[2]
                            }
                            reps[2] = reps[1]
                        }
                        reps[1] = reps[0]
                        reps[0] = UInt32(distance)
                    }
                    length = decodeLength(rc, posState: posState, isRep: true) + 2
                    state = state < 7 ? 8 : 11
                } else {
                    reps[3] = reps[2]
                    reps[2] = reps[1]
                    reps[1] = reps[0]
                    length = decodeLength(rc, posState: posState, isRep: false) + 2
                    state = state < 7 ? 7 : 10

                    let lenToPosState = min(length - 2, 3)
                    let slot = rc.decodeBitTree(p + posSlotOffset + lenToPosState * 64, bits: 6)
                    if slot < 4 {
                        distance = Int(slot)
                    } else {
                        let directBits = Int(slot >> 1) - 1
                        var base = (2 | (slot & 1)) << UInt32(directBits)
                        if slot < 14 {
                            base += rc.decodeReverseBitTree(
                                p + specPosOffset + Int(base) - Int(slot) - 1,
                                bits: directBits
                            )
                        } else {
                            base += rc.decodeDirectBits(directBits - 4) << 4
                            base += rc.decodeReverseBitTree(p + alignOffset, bits: 4)
                        }
                        distance = Int(base)
                    }
                    if distance == Int(UInt32.max) { // end marker
                        try flush()
                        return
                    }
                    reps[0] = UInt32(distance)
                }

                guard distance + 1 <= position else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("LZMA 距离越界"))
                }
                var sourceIndex = position - distance - 1
                for _ in 0..<length {
                    let byte = window[sourceIndex & mask]
                    append(byte)
                    sourceIndex += 1
                }
                produced += length
                if pending.count >= 256 * 1024 { try flush() }
            }
        }
        try flush()
    }

    @inline(__always)
    func append(_ byte: UInt8) {
        window[position & mask] = byte
        position += 1
        totalProduced += 1
        pending.append(byte)
    }

    func setPositionBits(_ value: Int) {
        guard value >= 0, value <= 4 else { return }
        pb = value
    }

    private func decodeLength(_ rc: RangeDecoder, posState: Int, isRep: Bool) -> Int {
        let p = table.pointer
        let base = isRep ? repLengthOffset : lengthOffset
        if rc.decodeBit(p + base) == 0 {
            return Int(rc.decodeBitTree(p + base + 2 + posState * 8, bits: 3))
        }
        if rc.decodeBit(p + base + 1) == 0 {
            return 8 + Int(rc.decodeBitTree(p + base + 2 + 16 * 8 + posState * 8, bits: 3))
        }
        return 16 + Int(rc.decodeBitTree(p + base + 2 + 16 * 8 + 16 * 8, bits: 8))
    }
}
