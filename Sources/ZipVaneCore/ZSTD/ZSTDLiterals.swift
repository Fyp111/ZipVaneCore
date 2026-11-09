import Foundation
import ZipVaneL10n

extension ZSTDDecoder {
    // MARK: - Literals section

    struct Literals {
        let data: [UInt8]
        let context: FrameContext

        func read(_ cursor: inout Int) throws -> [UInt8] {
            guard cursor < data.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 字面量头缺失"))
            }
            let first = data[cursor]
            let type = Int(first & 0b11)
            let sizeFormat = Int((first >> 2) & 0b11)

            func take(_ count: Int) throws -> Int {
                guard cursor + count <= data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 字面量头越界"))
                }
                var value = 0
                for i in (0..<count).reversed() {
                    value = (value << 8) | Int(data[cursor + i])
                }
                cursor += count
                return value
            }

            switch type {
            case 0:   // Raw
                // Raw/RLE headers are 1, 2 or 3 bytes; Size_Format 0 and 2 both
                // mean the 1-byte / 5-bit variant (see ZSTD_decodeLiteralsBlock).
                let headerBytes = [1, 2, 1, 3][sizeFormat]
                guard headerBytes > 0 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 保留的原始字面量格式"))
                }
                let size = try take(headerBytes) >> (headerBytes == 1 ? 3 : 4)
                guard cursor + size <= data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 原始字面量越界"))
                }
                let result = Array(data[cursor..<(cursor + size)])
                cursor += size
                return result
            case 1:   // RLE
                // Raw/RLE headers are 1, 2 or 3 bytes; Size_Format 0 and 2 both
                // mean the 1-byte / 5-bit variant (see ZSTD_decodeLiteralsBlock).
                let headerBytes = [1, 2, 1, 3][sizeFormat]
                guard headerBytes > 0 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 保留的 RLE 字面量格式"))
                }
                let size = try take(headerBytes) >> (headerBytes == 1 ? 3 : 4)
                guard cursor < data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD RLE 字面量缺字节"))
                }
                let byte = data[cursor]
                cursor += 1
                return [UInt8](repeating: byte, count: size)
            case 2, 3:   // Compressed / Treeless
                let headerSizes = [3, 3, 4, 5][sizeFormat]
                let sizeBits = [10, 10, 14, 18][sizeFormat]
                let streamCount = sizeFormat == 0 ? 1 : 4
                guard cursor + headerSizes <= data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 压缩字面量头越界"))
                }
                // The header is a little-endian bit field: 2 bits of block type,
                // 2 bits of Size_Format, then Regenerated_Size and Compressed_Size
                // back to back — so the sizes start at bit 4 and not at the top.
                var packed = 0
                for i in (0..<headerSizes).reversed() {
                    packed = (packed << 8) | Int(data[cursor + i])
                }
                cursor += headerSizes
                let mask = (1 << sizeBits) - 1
                let regen = (packed >> 4) & mask
                let compressedSize = (packed >> (4 + sizeBits)) & mask
                let sectionEnd = cursor + compressedSize
                guard sectionEnd <= data.count, regen > 0, compressedSize > 0 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 压缩字面量大小非法"))
                }
                let section = Array(data[cursor..<sectionEnd])
                cursor = sectionEnd
                return try decodeHuffmanLiterals(
                    section: section,
                    streamCount: streamCount,
                    regeneratedSize: regen,
                    isTreeless: type == 3
                )
            default:
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 字面量类型非法"))
            }
        }

        private func decodeHuffmanLiterals(
            section: [UInt8],
            streamCount: Int,
            regeneratedSize: Int,
            isTreeless: Bool
        ) throws -> [UInt8] {
            var table: HuffmanTable
            var payloadStart: Int
            if isTreeless {
                guard let cached = context.huffmanTable else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD treeless 缺少前一张 Huffman 表"))
                }
                table = cached
                payloadStart = 0
            } else {
                guard !section.isEmpty else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 头缺失"))
                }
                let headerByte = section[0]
                if headerByte >= 128 {
                    let count = Int(headerByte) - 127
                    guard count >= 1, 1 + (count + 1) / 2 <= section.count else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重长度非法"))
                    }
                    var weights = [Int]()
                    weights.reserveCapacity(count)
                    for i in 0..<count {
                        let byte = section[1 + i / 2]
                        weights.append(i % 2 == 0 ? Int(byte >> 4) : Int(byte & 0xF))
                    }
                    table = try HuffmanTable(weights: weights)
                    payloadStart = 1 + (count + 1) / 2
                } else {
                    let fseLength = Int(headerByte)
                    guard fseLength > 0, 1 + fseLength <= section.count else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重长度非法"))
                    }
                    let weights = try FSE.decodeBytes(
                        Array(section[1..<(1 + fseLength)]),
                        maxSymbolValue: 255
                    )
                    table = try HuffmanTable(weights: weights)
                    payloadStart = 1 + fseLength
                }
                context.huffmanTable = table
            }

            let payload = Array(section[payloadStart...])
            guard !payload.isEmpty else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 数据缺失"))
            }

            var output = [UInt8]()
            output.reserveCapacity(regeneratedSize)

            if streamCount == 1 {
                var reader = try BackwardBitReader(bytes: payload)
                for _ in 0..<regeneratedSize {
                    output.append(try table.decode(&reader))
                }
            } else {
                guard payload.count > 6 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 缺少流跳转表"))
                }
                let s1 = Int(payload[0]) | (Int(payload[1]) << 8)
                let s2 = Int(payload[2]) | (Int(payload[3]) << 8)
                let s3 = Int(payload[4]) | (Int(payload[5]) << 8)
                var pos = 6
                guard s1 > 0, s2 > 0, s3 > 0, pos + s1 + s2 + s3 <= payload.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 流跳转表非法"))
                }
                // 4 流只在 ≥6 字节时合法（ZSTD 规范）。少于此值时 `part` 会把
                // 前三流撑满、第四流的目标长度算成负数，`0..<target` 直接
                // fatalError——畸形文件能构造出来，所以先挡掉。
                guard regeneratedSize >= 6 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 字面量四流长度不足"))
                }
                let part = (regeneratedSize + 3) / 4
                let sizes = [s1, s2, s3, payload.count - pos - s1 - s2 - s3]
                for (index, size) in sizes.enumerated() {
                    let stream = Array(payload[pos..<(pos + size)])
                    pos += size
                    var reader = try BackwardBitReader(bytes: stream)
                    let target = index == 3 ? regeneratedSize - 3 * part : part
                    for _ in 0..<target {
                        output.append(try table.decode(&reader))
                    }
                }
            }
            guard output.count == regeneratedSize else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 字面量大小不匹配"))
            }
            return output
        }
    }

    // MARK: - Huffman table

    /// Canonical Huffman decoding table built from 4-bit weights. Longer codes
    /// occupy the low end of the code space (per spec example).
    struct HuffmanTable {
        let peekBits: Int
        private let symbols: [UInt8]
        private let lengths: [UInt8]

        init(weights: [Int]) throws {
            guard !weights.isEmpty, weights.count <= 255, weights.allSatisfy({ $0 >= 0 && $0 <= 11 }) else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重非法"))
            }
            var total = 0
            for w in weights where w > 0 { total += 1 << (w - 1) }
            guard total > 1 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重和非法"))
            }
            // Int is 64-bit here, so the high bit index cannot be derived from a
            // hard-coded 31 — that yields negative shifts.
            let maxBits = total.bitWidth - total.leadingZeroBitCount
            guard maxBits <= 11 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 深度超过 11"))
            }
            let gap = (1 << maxBits) - total
            guard gap >= 1 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重和不完整"))
            }
            let lastWeight = gap.bitWidth - gap.leadingZeroBitCount
            let allWeights = weights + [lastWeight]

            var countPerLength = [Int](repeating: 0, count: maxBits + 2)
            for w in allWeights where w > 0 {
                countPerLength[maxBits + 1 - w] += 1
            }
            // Start code per length, computed from the longest length down.
            var startCode = [Int](repeating: 0, count: maxBits + 2)
            for length in (1...maxBits).reversed() {
                startCode[length] = (startCode[length + 1] + countPerLength[length + 1]) >> 1
            }
            var consumed = 0
            for length in 1...maxBits {
                consumed += countPerLength[length] << (maxBits - length)
            }
            guard consumed == 1 << maxBits else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 编码空间不完整"))
            }

            peekBits = max(1, maxBits)
            var sym = [UInt8](repeating: 0, count: 1 << peekBits)
            var len = [UInt8](repeating: 0, count: 1 << peekBits)
            var nextCode = startCode
            let ordered = allWeights.enumerated()
                .filter { $0.element > 0 }
                .sorted { $0.element != $1.element ? $0.element < $1.element : $0.offset < $1.offset }
            for (symbol, weight) in ordered {
                let length = maxBits + 1 - weight
                let code = nextCode[length]
                nextCode[length] += 1
                let shift = peekBits - length
                for suffix in 0..<(1 << shift) {
                    let pattern = (code << shift) | suffix
                    sym[pattern] = UInt8(symbol)
                    len[pattern] = UInt8(length)
                }
            }
            symbols = sym
            lengths = len
        }

        func decode(_ reader: inout BackwardBitReader) throws -> UInt8 {
            let pattern = Int(reader.peek(peekBits))
            let length = Int(lengths[pattern])
            guard length > 0 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 码字无效"))
            }
            reader.consume(length)
            return symbols[pattern]
        }
    }
}
