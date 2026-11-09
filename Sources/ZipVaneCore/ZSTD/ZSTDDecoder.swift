import Foundation
import ZipVaneL10n

/// Pure-Swift Zstandard decoder (RFC 8878 subset, no dictionaries).
///
/// Supports: standard frames, skippable frames, raw/RLE/compressed blocks,
/// raw/RLE/compressed/treeless literals, 1- and 4-stream Huffman coding,
/// predefined/RLE/FSE/repeat sequence tables, repeat offsets and content
/// checksums. Bit-level semantics ported from the reference decoder.
enum ZSTDDecoder {
    static let frameMagic: UInt32 = 0xFD2F_B528
    static let skippableRange: ClosedRange<UInt32> = 0x184D_2A50...0x184D_2A5F
    /// Refuse windows beyond 128 MB — matches the iOS memory budget.
    static let maxWindowLog = 27
    static let maxOutputBytes = 1 << 30
    static let maxBlockSize = 128 * 1024

    // MARK: - Entry point

    static func decode(url: URL, to destination: URL) throws {
        let input = try Data(contentsOf: url, options: .mappedIfSafe)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try decodeFrames([UInt8](input)) { try output.write(contentsOf: $0) }
    }

    /// In-memory entry point: ZIP method 93 hands the frame bytes straight over.
    static func decode(_ input: Data, emit: ([UInt8]) throws -> Void) throws {
        try decodeFrames([UInt8](input), emit: emit)
    }

    private static func decodeFrames(_ bytes: [UInt8], emit: ([UInt8]) throws -> Void) throws {
        var offset = 0
        var produced = 0
        var sawFrame = false

        while offset + 4 <= bytes.count {
            let magic = readU32(bytes, offset)
            if magic == frameMagic {
                sawFrame = true
                let frame = try Frame(input: bytes, start: offset + 4)
                produced += try frame.decode(emit: emit)
                offset = frame.endOffset
            } else if skippableRange.contains(magic) {
                guard offset + 8 <= bytes.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 可跳过帧缺少长度"))
                }
                let size = Int(readU32(bytes, offset + 4))
                offset += 8 + size
            } else if sawFrame {
                break   // tolerate trailing garbage
            } else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("不是 ZSTD 帧数据"))
            }
        }

        // An empty input compresses to a frame that produces zero bytes, which is
        // legal — only a file without any frame at all is an error.
        guard sawFrame else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 未包含有效帧"))
        }
    }

    static func readU32(_ data: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
    }

    // MARK: - Frame

    final class Frame {
        let bytes: [UInt8]
        var offset: Int
        let windowSize: Int
        let hasContentChecksum: Bool
        var endOffset = 0
        let context = FrameContext()

        init(input: [UInt8], start: Int) throws {
            bytes = input
            offset = start
            guard offset < bytes.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 帧头不完整"))
            }
            let descriptor = bytes[offset]
            offset += 1
            let fcsFlag = Int((descriptor >> 6) & 0b11)
            let singleSegment = descriptor & 0b0010_0000 != 0
            guard descriptor & 0b0001_1000 == 0 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 帧描述符保留位非零"))
            }
            hasContentChecksum = descriptor & 0b0000_0100 != 0
            guard descriptor & 0b11 == 0 else {
                throw ArchiveError.unsupportedFeature(L10n.tr("ZSTD 字典压缩"))
            }

            var window: Int
            if singleSegment {
                window = 1 << 23
            } else {
                guard offset < bytes.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 缺少窗口描述符"))
                }
                let windowDescriptor = bytes[offset]
                offset += 1
                let exponent = Int(windowDescriptor >> 3)
                let mantissa = Int(windowDescriptor & 0b111)
                let windowLog = 10 + exponent
                guard windowLog <= ZSTDDecoder.maxWindowLog else {
                    throw ArchiveError.unsupportedFeature(L10n.tr("ZSTD 窗口超过 %@ 字节", String(1 << ZSTDDecoder.maxWindowLog)))
                }
                let base = 1 << windowLog
                window = base + (mantissa * base) / 8
            }

            let fcsBytes: Int
            switch fcsFlag {
            case 0: fcsBytes = singleSegment ? 1 : 0
            case 1: fcsBytes = 2
            case 2: fcsBytes = 4
            default: fcsBytes = 8
            }
            var declared: Int?
            if fcsBytes > 0 {
                guard offset + fcsBytes <= bytes.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 缺少帧内容大小"))
                }
                var value = 0
                for i in (0..<fcsBytes).reversed() {
                    value = (value << 8) | Int(bytes[offset + i])
                }
                offset += fcsBytes
                declared = value
                if singleSegment, let size = declared, size > 0 {
                    window = min(size, 1 << ZSTDDecoder.maxWindowLog)
                }
            }
            windowSize = window
        }

        func decode(emit: ([UInt8]) throws -> Void) throws -> Int {
            var window = [UInt8]()
            var produced = 0
            var checksum = hasContentChecksum ? XXH64.Streaming() : nil

            while true {
                guard offset + 3 <= bytes.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 块头不完整"))
                }
                let header = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) | (Int(bytes[offset + 2]) << 16)
                offset += 3
                let isLast = header & 1 != 0
                let type = (header >> 1) & 0b11
                let size = header >> 3
                let blockLimit = min(windowSize, ZSTDDecoder.maxBlockSize)
                guard size >= 0, size <= blockLimit else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 块大小非法"))
                }

                let blockOut: [UInt8]
                if size == 0 {
                    // A zero-length block is how an empty input is encoded; it
                    // has no payload, so no header of its own to parse.
                    blockOut = []
                } else {
                    switch type {
                    case 0:   // Raw: `size` bytes of plain content
                        guard offset + size <= bytes.count else {
                            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 原始块越界"))
                        }
                        blockOut = Array(bytes[offset..<(offset + size)])
                        offset += size
                    case 1:   // RLE: single payload byte repeated `size` times
                        guard offset < bytes.count else {
                            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD RLE 块缺字节"))
                        }
                        blockOut = [UInt8](repeating: bytes[offset], count: size)
                        offset += 1
                    case 2:   // Compressed
                        guard offset + size <= bytes.count else {
                            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 压缩块越界"))
                        }
                        blockOut = try Block(
                            data: Array(bytes[offset..<(offset + size)]),
                            window: window,
                            context: context
                        ).decode(maxOutput: max(0, ZSTDDecoder.maxOutputBytes - produced))
                        offset += size
                    default:
                        throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 保留块类型"))
                    }
                }

                produced += blockOut.count
                if produced > ZSTDDecoder.maxOutputBytes {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 解压结果超出上限"))
                }
                checksum?.update(blockOut)
                if !blockOut.isEmpty {
                    try emit(blockOut)
                    window.append(contentsOf: blockOut)
                    // Trimming every block would memmove the whole (up to
                    // 128 MB) window per 128 KB block. Back-references index
                    // the window from its end, so a retained prefix is safe;
                    // compact only once the slack grows past half the window.
                    let excess = window.count - windowSize
                    if excess > max(1 << 20, windowSize / 2) {
                        window.removeFirst(excess)
                    }
                }
                if isLast { break }
            }

            if hasContentChecksum {
                guard offset + 4 <= bytes.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 缺少内容校验"))
                }
                let expected = ZSTDDecoder.readU32(bytes, offset)
                offset += 4
                guard var checksum, UInt32(truncatingIfNeeded: checksum.digest()) == expected else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 内容校验失败"))
                }
            }
            endOffset = offset
            return produced
        }
    }

    /// Per-frame table cache (treeless literals + repeat sequence tables).
    final class FrameContext {
        var huffmanTable: HuffmanTable?
        var sequenceTables: [SequenceKind: FSETable] = [:]
        /// Reset per frame (not per block): back-references may point at data
        /// produced by an earlier block, including through the repeat offsets.
        var repeatOffsets = [1, 4, 8]
    }

    // MARK: - Compressed block

    struct Block {
        let data: [UInt8]
        let window: [UInt8]
        let context: FrameContext

        func decode(maxOutput: Int = ZSTDDecoder.maxOutputBytes) throws -> [UInt8] {
            var cursor = 0
            let literals = try Literals(data: data, context: context).read(&cursor)
            let (commands, _) = try Sequences(
                data: data, window: window, context: context
            ).decode(cursor)
            return try execute(literals: literals, commands: commands, maxOutput: maxOutput)
        }

        /// - Parameter maxOutput: 本块允许产出的字节上限。
        ///
        ///   不能只在整帧解完之后检查：一个块里的序列数上限约 13 万、每条
        ///   matchLength 上限约 128 KB，位流耗尽后 `BackwardBitReader` 仍
        ///   静默返回 0 让状态机继续推进——畸形块能在**一块之内**就要求
        ///   十几 GB 内存，帧级检查那时已经来不及（iOS 直接被杀）。
        private func execute(
            literals: [UInt8],
            commands: [SequenceCommand],
            maxOutput: Int
        ) throws -> [UInt8] {
            var out = [UInt8]()
            out.reserveCapacity(min(literals.count + 64, max(maxOutput, 0)))
            var literalCursor = 0

            func appendLiterals(_ count: Int) throws {
                guard count >= 0, literalCursor + count <= literals.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 字面量不足"))
                }
                guard out.count + count <= maxOutput else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 解压结果超出上限"))
                }
                if count > 0 {
                    out.append(contentsOf: literals[literalCursor..<(literalCursor + count)])
                    literalCursor += count
                }
            }

            for command in commands {
                try appendLiterals(command.literalsLength)
                let offset = command.offset
                guard offset >= 1, offset <= out.count + window.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 偏移超出窗口"))
                }
                guard command.matchLength <= maxOutput - out.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 解压结果超出上限"))
                }
                var sourceIndex = out.count + window.count - offset
                let boundary = window.count
                for _ in 0..<command.matchLength {
                    let byte = sourceIndex < boundary ? window[sourceIndex] : out[sourceIndex - boundary]
                    out.append(byte)
                    sourceIndex += 1
                }
            }

            try appendLiterals(literals.count - literalCursor)
            return out
        }
    }

    struct SequenceCommand {
        var literalsLength: Int
        var matchLength: Int
        var offset: Int
    }

}
