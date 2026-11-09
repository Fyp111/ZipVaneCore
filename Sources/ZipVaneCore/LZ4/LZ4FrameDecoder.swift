import Foundation
import ZipVaneL10n

/// Pure-Swift LZ4 frame decoder (LZ4 Frame Format 1.6.x).
/// Supports independent/dependent blocks, content size, block and content
/// checksums, skippable frames and the legacy frame magic.
enum LZ4FrameDecoder {
    static let maxPayloadBytes = 1 << 30
    private static let frameMagic: UInt32 = 0x184D2204
    private static let legacyMagic: UInt32 = 0x184C2102
    private static let skippableRange: ClosedRange<UInt32> = 0x184D2A50...0x184D2A5F

    /// Decodes an LZ4 frame file into `destination`.
    static func decode(url: URL, to destination: URL) throws {
        let input = try Data(contentsOf: url, options: .mappedIfSafe)
        let bytes = [UInt8](input)
        if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var produced = 0
        var sawFrame = false
        var offset = 0

        while offset + 4 <= bytes.count {
            let magic = readU32(bytes, offset)
            offset += 4
            if magic == frameMagic {
                sawFrame = true
                offset = try decodeFrame(bytes, offset: offset, output: output, produced: &produced)
            } else if magic == legacyMagic {
                sawFrame = true
                offset = try decodeLegacyFrame(bytes, offset: offset, output: output, produced: &produced)
            } else if skippableRange.contains(magic) {
                guard offset + 4 <= bytes.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 可跳过帧缺少长度"))
                }
                let size = Int(readU32(bytes, offset))
                offset += 4 + size
            } else {
                if sawFrame { break }   // tolerate trailing garbage
                throw ArchiveError.corruptArchive(reason: L10n.tr("不是 LZ4 帧数据"))
            }
        }

        guard sawFrame, produced > 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 未包含有效帧"))
        }
    }

    // MARK: - Frame parsing

    private static func decodeFrame(
        _ input: [UInt8],
        offset start: Int,
        output: FileHandle,
        produced: inout Int
    ) throws -> Int {
        // 内容校验和是**每帧独立**的（覆盖该帧解压后的全部字节）。以前三个
        // 参数共用一个累加器，第二个帧起必然对不上，报「内容校验失败」。
        var checksum = StreamingXXH32()
        var offset = start
        guard offset + 3 <= input.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 帧头不完整"))
        }
        let flg = input[offset]
        let bd = input[offset + 1]
        // FLG: Version(7..6)=01, B.Indep(5), B.Checksum(4), C.Size(3),
        // C.Checksum(2), Reserved(1)=0, DictID(0)
        guard (flg >> 6) == 0b01, (flg >> 1) & 1 == 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 帧版本不支持"))
        }
        let blockIndependence = (flg >> 5) & 1 == 1
        let hasBlockChecksum = (flg >> 4) & 1 == 1
        let hasContentSize = (flg >> 3) & 1 == 1
        let hasContentChecksum = (flg >> 2) & 1 == 1
        let hasDictID = flg & 1 == 1

        let blockMaxSize: Int
        switch (bd >> 4) & 0b111 {
        case 4: blockMaxSize = 64 * 1024
        case 5: blockMaxSize = 256 * 1024
        case 6: blockMaxSize = 1024 * 1024
        case 7: blockMaxSize = 4 * 1024 * 1024
        default: throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 块大小字段非法"))
        }

        offset += 2
        if hasContentSize { offset += 8 }
        if hasDictID { offset += 4 }
        guard offset < input.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 帧头缺少校验字节"))
        }
        offset += 1   // HC byte

        var history = [UInt8]()   // previous block output for dependent blocks

        while true {
            guard offset + 4 <= input.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 块头不完整"))
            }
            let raw = readU32(input, offset)
            offset += 4
            if raw == 0 { break }   // EndMark
            let isUncompressed = raw & 0x8000_0000 != 0
            let size = Int(raw & 0x7FFF_FFFF)
            guard size > 0, size <= blockMaxSize, offset + size <= input.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 块大小非法"))
            }
            let block = Array(input[offset..<(offset + size)])
            offset += size
            if hasBlockChecksum {
                guard offset + 4 <= input.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 块缺少校验"))
                }
                let expected = readU32(input, offset)
                offset += 4
                guard XXH32.checksum(block) == expected else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 块校验失败"))
                }
            }

            let decoded: [UInt8]
            if isUncompressed {
                decoded = block
            } else if blockIndependence {
                decoded = try LZ4BlockDecompressor.decompress(block)
            } else {
                decoded = try LZ4BlockDecompressor.decompress(block, seedHistory: history)
            }

            produced += decoded.count
            checksum.update(decoded)
            try output.write(contentsOf: decoded)
            if !blockIndependence {
                history = decoded
            }
            if produced > maxPayloadBytes {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 解压结果超出上限"))
            }
        }

        if hasContentChecksum {
            guard offset + 4 <= input.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 缺少内容校验"))
            }
            let expected = readU32(input, offset)
            offset += 4
            guard checksum.digest() == expected else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 内容校验失败"))
            }
        }
        return offset
    }

    /// Legacy frames: sequence of raw LZ4 blocks compressed independently at
    /// 8 MB granularity but decompressed against previous output.
    private static func decodeLegacyFrame(
        _ input: [UInt8],
        offset start: Int,
        output: FileHandle,
        produced: inout Int
    ) throws -> Int {
        var offset = start
        var history = [UInt8]()
        while offset + 4 <= input.count {
            let size = Int(readU32(input, offset))
            offset += 4
            guard size > 0, size < 8 * 1024 * 1024, offset + size <= input.count else {
                break
            }
            let block = Array(input[offset..<(offset + size)])
            offset += size
            let decoded = try LZ4BlockDecompressor.decompress(block, seedHistory: history)
            produced += decoded.count
            // legacy 帧的块数没有上限：只靠「每块 ≤8 MB 输入」挡不住整包
            // 放大，1 GB 输入能写出上百 GB。这里与 frame 路径用同一个上限。
            if produced > maxPayloadBytes {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 解压结果超出上限"))
            }
            try output.write(contentsOf: decoded)
            history = decoded
        }
        return offset
    }

    private static func readU32(_ data: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
    }
}

/// LZ4 block format (no frame): tokens, extended lengths, literals, matches.
enum LZ4BlockDecompressor {
    /// Upper bound for any single block's decompressed size.
    static let maxPayloadBytes = 1 << 30

    static func decompress(_ data: [UInt8]) throws -> [UInt8] {
        try decompress(data, seedHistory: [])
    }

    /// `seedHistory` holds the previous block's decoded output; matches may
    /// reach into it, but only bytes after it are returned.
    static func decompress(_ data: [UInt8], seedHistory: [UInt8]) throws -> [UInt8] {
        var output = seedHistory
        output.reserveCapacity(seedHistory.count + max(4096, data.count * 4))
        var position = 0

        while position < data.count {
            let token = data[position]
            position += 1

            // Literal length (4 bits + 255-extensions)
            var literalLength = Int(token >> 4)
            if literalLength == 15 {
                var more = 0
                repeat {
                    guard position < data.count else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 字面量长度越界"))
                    }
                    more = Int(data[position])
                    position += 1
                    literalLength += more
                } while more == 255
            }
            guard literalLength == 0 || position + literalLength <= data.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 字面量越界"))
            }
            if literalLength > 0 {
                output.append(contentsOf: data[position..<(position + literalLength)])
                position += literalLength
            }
            if position == data.count { break }   // last literals, no match

            // Match offset (2 bytes LE; 0 is invalid)
            guard position + 2 <= data.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 匹配偏移越界"))
            }
            let rawOffset = Int(data[position]) | (Int(data[position + 1]) << 8)
            position += 2
            guard rawOffset >= 1, rawOffset <= output.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 偏移超出窗口"))
            }

            // Match length (4 bits + 255-extensions); token stores ML - 4
            var matchLength = Int(token & 0x0F) + 4
            if token & 0x0F == 15 {
                var more = 0
                repeat {
                    guard position < data.count else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 匹配长度越界"))
                    }
                    more = Int(data[position])
                    position += 1
                    matchLength += more
                } while more == 255
            }

            var source = output.count - rawOffset
            for _ in 0..<matchLength {
                output.append(output[source])
                source += 1
            }
            if output.count > maxPayloadBytes {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZ4 解压结果超出上限"))
            }
        }
        return Array(output.dropFirst(seedHistory.count))
    }
}

/// True streaming XXH32 (needed for LZ4/ZSTD content checksums of any size).
struct StreamingXXH32 {
    private var acc1: UInt32 = 0
    private var acc2: UInt32 = 0
    private var acc3: UInt32 = 0
    private var acc4: UInt32 = 0
    private var stripeBuffer: [UInt8] = []
    private var totalLength = 0
    private var seeded = false

    mutating func update(_ bytes: [UInt8]) {
        if !seeded {
            acc1 = XXH32Prime.p1 &+ XXH32Prime.p2
            acc2 = XXH32Prime.p2
            acc3 = 0
            acc4 = 0 &- XXH32Prime.p1
            seeded = true
        }
        totalLength += bytes.count
        var data = bytes
        if !stripeBuffer.isEmpty {
            let needed = 16 - stripeBuffer.count
            let take = min(needed, data.count)
            stripeBuffer.append(contentsOf: data.prefix(take))
            data = Array(data.dropFirst(take))
            if stripeBuffer.count == 16 {
                consumeStripe(stripeBuffer, 0)
                stripeBuffer.removeAll(keepingCapacity: true)
            }
        }
        var offset = 0
        while offset + 16 <= data.count {
            consumeStripe(data, offset)
            offset += 16
        }
        if offset < data.count {
            stripeBuffer.append(contentsOf: data[offset...])
        }
    }

    mutating func digest() -> UInt32 {
        let bytes = stripeBuffer
        // Whatever is left over after the 16-byte stripes is the tail.
        var hash: UInt32
        if totalLength >= 16 {
            // No merge step: that belongs to XXH64 only.
            hash = rotl32(acc1, 1) &+ rotl32(acc2, 7)
                &+ rotl32(acc3, 12) &+ rotl32(acc4, 18)
        } else {
            hash = 0 &+ XXH32Prime.p5
        }
        hash &+= UInt32(truncatingIfNeeded: totalLength)
        var offset = 0
        while offset + 4 <= bytes.count {
            let word = UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
            hash &+= word &* XXH32Prime.p3
            hash = rotl32(hash, 17) &* XXH32Prime.p4
            offset += 4
        }
        while offset < bytes.count {
            hash &+= UInt32(bytes[offset]) &* XXH32Prime.p5
            hash = rotl32(hash, 11) &* XXH32Prime.p1
            offset += 1
        }
        // Final avalanche (same constants as XXH32)
        var value = hash
        value ^= value >> 15
        value &*= XXH32Prime.p2
        value ^= value >> 13
        value &*= XXH32Prime.p3
        value ^= value >> 16
        return value
    }

    private mutating func consumeStripe(_ data: [UInt8], _ offset: Int) {
        func word(_ base: Int) -> UInt32 {
            UInt32(data[base])
                | UInt32(data[base + 1]) << 8
                | UInt32(data[base + 2]) << 16
                | UInt32(data[base + 3]) << 24
        }
        acc1 = rotl32(acc1 &+ word(offset) &* XXH32Prime.p2, 13) &* XXH32Prime.p1
        acc2 = rotl32(acc2 &+ word(offset + 4) &* XXH32Prime.p2, 13) &* XXH32Prime.p1
        acc3 = rotl32(acc3 &+ word(offset + 8) &* XXH32Prime.p2, 13) &* XXH32Prime.p1
        acc4 = rotl32(acc4 &+ word(offset + 12) &* XXH32Prime.p2, 13) &* XXH32Prime.p1
    }
}

enum XXH32Prime {
    static let p1: UInt32 = 0x9E3779B1
    static let p2: UInt32 = 0x85EBCA77
    static let p3: UInt32 = 0xC2B2AE3D
    static let p4: UInt32 = 0x27D4EB2F
    static let p5: UInt32 = 0x165667B1
}

private func rotl32(_ value: UInt32, _ amount: UInt32) -> UInt32 {
    (value << amount) | (value >> (32 - amount))
}
