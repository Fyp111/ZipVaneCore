import Foundation
import ZipVaneL10n

/// BZIP2 decoder (Burrows-Wheeler + Huffman + MTF + RLE).
///
/// Decoding a block is the reverse of encoding: Huffman symbols → MTF/RLE2 →
/// move-to-front inverse → inverse BWT → RLE1 → output. Blocks are independent,
/// so each one is decoded in memory (max 900k symbols by design) and appended to
/// the destination, which keeps peak memory flat for multi-block files.
final class BZ2Decoder {

    private static let blockMagic: UInt64 = 0x3141_5926_5359
    private static let endMagic: UInt64 = 0x1772_4538_5090
    private static let maxBlockSymbols = 900_000

    private let bytes: [UInt8]
    private var reader: BZ2BitReader

    init(data: Data) {
        self.bytes = [UInt8](data)
        self.reader = BZ2BitReader(bytes: bytes)
    }

    /// Decodes the whole stream in `url` into `destination`.
    static func decode(url: URL, to destination: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let decoder = BZ2Decoder(data: data)
        try decoder.run { block in
            try output.write(contentsOf: block)
        }
    }

    /// Walks the stream, handing每个解压完成的块 to `sink`.
    func run(sink: (Data) throws -> Void) throws {
        try readHeader()
        while true {
            let magic = try reader.readBits64(48)
            if magic == BZ2Decoder.endMagic {
                _ = try reader.readBits(32)      // combined stream CRC, not enforced
                return
            }
            guard magic == BZ2Decoder.blockMagic else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 块标识错误"))
            }
            let blockCRC = try reader.readBits(32)
            let randomized = try reader.readBits(1)
            guard randomized == 0 else {
                throw ArchiveError.unsupportedFeature(L10n.tr("BZIP2 已弃用的随机化模式"))
            }
            let originPointer = Int(try reader.readBits(24))
            let block = try decodeBlock(originPointer: originPointer)
            guard BZ2CRC32.checksum(block) == blockCRC else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 块 CRC 校验失败"))
            }
            try sink(block)
        }
    }

    // MARK: - Header

    private func readHeader() throws {
        guard bytes.count >= 4 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 文件太小"))
        }
        guard bytes[0] == 0x42, bytes[1] == 0x5A, bytes[2] == 0x68 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 标识不正确"))
        }
        let level = bytes[3]
        guard level >= 0x31, level <= 0x39 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 压缩级别无效"))
        }
        reader.skipBytes(4)
    }

    // MARK: - Block

    private func decodeBlock(originPointer: Int) throws -> Data {
        // 1. Symbol map: which byte values occur in this block.
        var sequenceToByte: [UInt8] = []
        var inUse = [Bool](repeating: false, count: 256)
        let usedGroups = try reader.readBits(16)
        for group in 0..<16 where usedGroups & (1 << UInt32(15 - group)) != 0 {
            let bitmap = try reader.readBits(16)
            for low in 0..<16 where bitmap & (1 << UInt32(15 - low)) != 0 {
                sequenceToByte.append(UInt8(group * 16 + low))
                inUse[group * 16 + low] = true
            }
        }
        let alphabet = sequenceToByte.count
        guard alphabet > 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 块中没有符号"))
        }

        // 2. Huffman tables: one per group, selected per run of 50 symbols.
        let groupCount = Int(try reader.readBits(3))
        guard groupCount >= 2, groupCount <= 6 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 编码组数量异常"))
        }
        let selectorCount = Int(try reader.readBits(15))
        guard selectorCount > 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 缺少选择子"))
        }
        var selectors = [Int]()
        selectors.reserveCapacity(selectorCount)
        for _ in 0..<selectorCount {
            var value = 0
            while try reader.readBits(1) == 1 {
                value += 1
                guard value < groupCount else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 选择子越界"))
                }
            }
            selectors.append(value)
        }
        // Selectors are MTF coded over the group list.
        var groupOrder = Array(0..<groupCount)
        for i in 0..<selectors.count {
            let index = selectors[i]
            let group = groupOrder[index]
            groupOrder.remove(at: index)
            groupOrder.insert(group, at: 0)
            selectors[i] = group
        }

        var tables: [BZ2HuffmanTable] = []
        for _ in 0..<groupCount {
            var lengths = [Int](repeating: 0, count: alphabet + 2)
            var current = Int(try reader.readBits(5))
            for symbol in 0..<lengths.count {
                while try reader.readBits(1) == 1 {
                    if try reader.readBits(1) == 0 {
                        current += 1
                    } else {
                        current -= 1
                    }
                    guard current >= 1, current <= 20 else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 哈夫曼码长越界"))
                    }
                }
                lengths[symbol] = current
            }
            tables.append(try BZ2HuffmanTable(lengths: lengths, alphabet: alphabet + 2))
        }

        // 3. Huffman → MTF + RUNA/RUNB runs.
        var selectorIndex = -1
        var groupRemaining = 0
        var currentGroup = 0

        func nextSymbol() throws -> Int {
            if groupRemaining == 0 {
                selectorIndex += 1
                guard selectorIndex < selectors.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 选择子用尽"))
                }
                currentGroup = selectors[selectorIndex]
                groupRemaining = 50
            }
            groupRemaining -= 1
            return try tables[currentGroup].decode(reader: &reader)
        }

        let runA = 0
        let runB = 1
        // The Huffman alphabet is RUNA, RUNB, the nInUse-1 literal MTF values
        // (index 0 never appears literally — it is always coded as a run) and
        // the end-of-block symbol.
        let endOfBlock = alphabet + 1

        var mtf = Array(0..<alphabet)
        var block = [UInt8]()
        block.reserveCapacity(BZ2Decoder.maxBlockSymbols)
        var counts = [Int](repeating: 0, count: 256)

        var symbol = try nextSymbol()
        while symbol != endOfBlock {
            if symbol == runA || symbol == runB {
                var run = -1
                var weight = 1
                while symbol == runA || symbol == runB {
                    guard weight < 2 * 1024 * 1024 else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 游程过长"))
                    }
                    run += symbol == runA ? weight : weight * 2
                    weight *= 2
                    symbol = try nextSymbol()
                }
                run += 1
                guard let front = mtf.first else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 MTF 表为空"))
                }
                let byte = sequenceToByte[front]
                guard block.count + run <= BZ2Decoder.maxBlockSymbols else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 块超出上限"))
                }
                block.append(contentsOf: repeatElement(byte, count: run))
                counts[Int(byte)] += run
                continue
            }

            // Literal: Huffman symbols 2…nInUse map to MTF indices 1…nInUse-1.
            let index = symbol - 1
            guard index > 0, index < mtf.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 MTF 下标越界"))
            }
            let moved = mtf.remove(at: index)
            mtf.insert(moved, at: 0)
            let byte = sequenceToByte[moved]
            counts[Int(byte)] += 1
            block.append(byte)
            guard block.count <= BZ2Decoder.maxBlockSymbols else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 块超出上限"))
            }
            symbol = try nextSymbol()
        }

        guard !block.isEmpty else { return Data() }
        guard originPointer >= 0, originPointer < block.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 起始指针越界"))
        }
        return try BZ2Decoder.inverseBWT(block, counts: counts, originPointer: originPointer)
    }

    // MARK: - Inverse transforms

    /// Inverts the Burrows-Wheeler transform, then undoes RLE1.
    static func inverseBWT(_ lastColumn: [UInt8], counts: [Int], originPointer: Int) throws -> Data {
        let n = lastColumn.count
        var starts = [Int](repeating: 0, count: 257)
        for byte in 0..<256 {
            starts[byte + 1] = starts[byte] + counts[byte]
        }
        var cursor = starts
        var next = [Int32](repeating: 0, count: n)
        for i in 0..<n {
            let byte = Int(lastColumn[i])
            next[cursor[byte]] = Int32(i)
            cursor[byte] += 1
        }

        // Walk the last-to-first mapping, starting at the row the encoder stored.
        var ordered = [UInt8]()
        ordered.reserveCapacity(n)
        var position = originPointer
        for _ in 0..<n {
            position = Int(next[position])
            ordered.append(lastColumn[position])
        }
        return try undoLRE1(ordered)
    }

    /// RLE1: four equal bytes followed by a byte N stand for 4 + N copies.
    static func undoLRE1(_ data: [UInt8]) throws -> Data {
        var output = Data()
        output.reserveCapacity(data.count + data.count / 4)
        var index = 0
        while index < data.count {
            let byte = data[index]
            index += 1
            var run = 1
            while index < data.count, data[index] == byte, run < 4 {
                run += 1
                index += 1
            }
            if run == 4 {
                guard index < data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 游程计数缺失"))
                }
                let extra = Int(data[index])
                index += 1
                output.append(contentsOf: repeatElement(byte, count: 4 + extra))
            } else {
                output.append(contentsOf: repeatElement(byte, count: run))
            }
        }
        return output
    }
}

// MARK: - Bit reader

struct BZ2BitReader {
    private let bytes: [UInt8]
    private var bitIndex = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func skipBytes(_ count: Int) {
        bitIndex += count * 8
    }

    mutating func readBits(_ count: Int) throws -> UInt32 {
        guard count > 0, count <= 32 else { return 0 }
        var value: UInt32 = 0
        for _ in 0..<count {
            value = (value << 1) | UInt32(try readBit())
        }
        return value
    }

    mutating func readBits64(_ count: Int) throws -> UInt64 {
        guard count > 0, count <= 64 else { return 0 }
        var value: UInt64 = 0
        for _ in 0..<count {
            value = (value << 1) | UInt64(try readBit())
        }
        return value
    }

    mutating func readBit() throws -> UInt8 {
        guard bitIndex < bytes.count * 8 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 数据被截断"))
        }
        let byte = bytes[bitIndex >> 3]
        let bit = (byte >> (7 - UInt8(bitIndex & 7))) & 1
        bitIndex += 1
        return bit
    }
}

// MARK: - Huffman

/// Canonical Huffman table using the limit/base/permutation layout from the
/// reference bzip2 implementation, which decodes a symbol in a handful of
/// shift-and-compare steps.
struct BZ2HuffmanTable {

    private static let maxLength = 23
    private var limit = [Int32](repeating: 0, count: maxLength + 1)
    private var base = [Int32](repeating: 0, count: maxLength + 1)
    private var perm: [UInt16] = []
    private var minLength = 0
    private var maxCodeLength = 0

    init(lengths: [Int], alphabet: Int) throws {
        var minLength = BZ2HuffmanTable.maxLength
        var maxLength = 1
        for symbol in 0..<alphabet {
            let length = lengths[symbol]
            guard length >= 1, length <= BZ2HuffmanTable.maxLength else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 哈夫曼码长无效"))
            }
            minLength = min(minLength, length)
            maxLength = max(maxLength, length)
        }
        self.minLength = minLength
        self.maxCodeLength = maxLength

        var perm = [UInt16]()
        perm.reserveCapacity(alphabet)
        for length in minLength...maxLength {
            for symbol in 0..<alphabet where lengths[symbol] == length {
                perm.append(UInt16(symbol))
            }
        }
        guard perm.count == alphabet else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 哈夫曼表不完整"))
        }
        self.perm = perm

        var base = [Int32](repeating: 0, count: BZ2HuffmanTable.maxLength + 2)
        for symbol in 0..<alphabet {
            base[lengths[symbol] + 1] += 1
        }
        for i in 1...(BZ2HuffmanTable.maxLength + 1) {
            base[i] += base[i - 1]
        }

        var limit = [Int32](repeating: 0, count: BZ2HuffmanTable.maxLength + 2)
        var vector: Int32 = 0
        for length in minLength...maxLength {
            vector += base[length + 1] - base[length]
            limit[length] = vector - 1
            vector <<= 1
        }
        // 全组码长相等时 minLength == maxLength，`(min+1)...max` 是反序闭区间，
        // 会 trap 而不是抛错。畸形流（258 个符号不可能构成等长完备码）可稳定
        // 触发，而块 CRC 在解码之后才校验，所以必须自己挡住。
        if minLength < maxLength {
            for length in (minLength + 1)...maxLength {
                base[length] = ((limit[length - 1] + 1) << 1) - base[length]
            }
        }

        self.base = base
        self.limit = limit
    }

    func decode(reader: inout BZ2BitReader) throws -> Int {
        var length = minLength
        var code = Int32(try reader.readBits(length))
        while length <= maxCodeLength, code > limit[length] {
            length += 1
            guard length <= maxCodeLength else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 哈夫曼码无效"))
            }
            code = (code << 1) | Int32(try reader.readBits(1))
        }
        let index = Int(code - base[length])
        guard index >= 0, index < perm.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("BZIP2 哈夫曼符号越界"))
        }
        return Int(perm[index])
    }
}
