import Foundation
import ZipVaneL10n

/// XZ container (`.xz`): a stream header, one or more LZMA2 blocks, an index and
/// a footer. Only the parts needed for decoding are parsed — the index and
/// footer are skipped because the blocks are self-terminating.
///
/// Block data is decoded by the shared `LZMA2Decoder`; the container layer only
/// handles framing, padding and integrity checks.
final class XZDecoder {

    /// Integrity check stored after every block. `none` is rare but legal.
    enum Check: Int {
        case none = 0
        case crc32 = 1
        case crc64 = 4
        case sha256 = 10

        var byteCount: Int {
            switch self {
            case .none: return 0
            case .crc32: return 4
            case .crc64: return 8
            case .sha256: return 32
            }
        }
    }

    struct BlockFilter {
        var id: UInt64
        var properties: Data
    }

    func decode(url: URL, to destination: URL) throws {
        let source = try FileSource(url: url)
        defer { source.close() }
        let reader = SequentialReader(source: source)

        let check = try readStreamHeader(reader)

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var decodedBlocks = 0
        while true {
            let sizeByte = reader.readByte()
            if sizeByte == 0 {
                // Index indicator: every block has been decoded.
                break
            }
            let block = try readBlockHeader(sizeByte: sizeByte, reader: reader)
            try decodeBlock(block, reader: reader, check: check, to: output)
            decodedBlocks += 1
        }
        guard decodedBlocks > 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 中没有数据块"))
        }
    }

    // MARK: - Stream header

    private func readStreamHeader(_ reader: SequentialReader) throws -> Check {
        var header = Data()
        for _ in 0..<12 { header.append(reader.readByte()) }
        let magic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]
        guard Array(header.prefix(6)) == magic else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 标识不正确"))
        }
        guard header[6] == 0 else {
            throw ArchiveError.unsupportedFeature(L10n.tr("XZ 流头使用了保留位"))
        }
        let flags = header.subdata(in: 6..<8)
        let expected = XZDecoder.littleEndian32(header, at: 8)
        guard CRC32.checksum(flags) == expected else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 流头校验失败"))
        }
        guard let check = Check(rawValue: Int(header[7] & 0x0F)) else {
            throw ArchiveError.unsupportedFeature(L10n.tr("XZ 校验类型 %@", String(header[7] & 0x0F)))
        }
        return check
    }

    // MARK: - Block header

    struct Block {
        var compressedSize: UInt64?
        var uncompressedSize: UInt64?
        var filters: [BlockFilter]
    }

    private func readBlockHeader(sizeByte: UInt8, reader: SequentialReader) throws -> Block {
        let headerSize = (Int(sizeByte) + 1) * 4
        guard headerSize >= 8 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块头长度异常"))
        }
        var header = Data([sizeByte])
        for _ in 1..<headerSize { header.append(reader.readByte()) }
        guard header.count == headerSize else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块头被截断"))
        }
        let body = header.prefix(headerSize - 4)
        let expected = XZDecoder.littleEndian32(header, at: headerSize - 4)
        guard CRC32.checksum(Data(body)) == expected else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块头校验失败"))
        }

        var cursor = XZCursor(data: Data(body))
        try cursor.skip(1)                       // the size byte, already read
        let flags = try cursor.byte()
        guard flags & 0x3C == 0 else {
            throw ArchiveError.unsupportedFeature(L10n.tr("XZ 块头使用了保留位"))
        }
        let filterCount = Int(flags & 0x03) + 1
        var compressedSize: UInt64?
        var uncompressedSize: UInt64?
        if flags & 0x40 != 0 { compressedSize = try cursor.varint() }
        if flags & 0x80 != 0 { uncompressedSize = try cursor.varint() }

        var filters: [BlockFilter] = []
        for _ in 0..<filterCount {
            let id = try cursor.varint()
            let propSize = try cursor.varint()
            guard propSize <= 64 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 过滤器属性过长"))
            }
            let props = try cursor.bytes(Int(propSize))
            filters.append(BlockFilter(id: id, properties: props))
        }
        return Block(
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            filters: filters
        )
    }

    // MARK: - Block data

    private func decodeBlock(
        _ block: Block,
        reader: SequentialReader,
        check: Check,
        to output: FileHandle
    ) throws {
        // The last filter in the chain produces the compressed bytes; everything
        // before it is a post-decompression transform (delta, BCJ …).
        guard let last = block.filters.last, last.id == 0x21 else {
            let ids = block.filters.map { String($0.id, radix: 16) }.joined(separator: ",")
            throw ArchiveError.unsupportedMethod(format: "XZ", method: L10n.tr("过滤器 %@", String(ids)))
        }
        guard let properties = last.properties.first else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ LZMA2 属性缺失"))
        }
        let intermediates = Array(block.filters.dropLast())

        var crc32: UInt32 = 0
        var crc64: UInt64 = 0
        var sha = Sha256Accumulator()

        // Filters need the whole block in memory; a plain LZMA2 block streams.
        var staged = Data()
        let collect: (Data) throws -> Void = { chunk in
            crc32 = CRC32.update(crc32, with: chunk)
            crc64 = CRC64.update(crc64, with: chunk)
            if check == .sha256 { sha.update(chunk) }
            if intermediates.isEmpty {
                try output.write(contentsOf: chunk)
            } else {
                staged.append(chunk)
            }
        }

        let start = reader.consumed
        let decoder = try LZMA2Decoder(
            propertiesByte: properties,
            expectedOutput: 0,
            sink: collect
        )
        try decoder.decode(reader: reader, packedSize: 0, unpackedSize: 0)
        let compressedSize = reader.consumed - start
        guard compressedSize > 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块数据为空"))
        }

        if !intermediates.isEmpty {
            guard staged.count <= 256 * 1024 * 1024 else {
                throw ArchiveError.unsupportedFeature(L10n.tr("超过 256 MB 的 XZ 过滤块"))
            }
            var data = try XZFilters.applyDecoding(intermediates, to: staged)
            // Rewrite the CRC over the post-filter bytes, which is what the
            // container actually checksums.
            crc32 = CRC32.checksum(data)
            crc64 = CRC64.checksum(data)
            if check == .sha256 {
                sha = Sha256Accumulator()
                sha.update(data)
            }
            try output.write(contentsOf: data)
            data.removeAll()
        }

        // Block padding aligns the compressed data to four bytes.
        let padding = (4 - compressedSize % 4) % 4
        for _ in 0..<padding {
            guard reader.readByte() == 0 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块补齐字节非零"))
            }
        }

        switch check {
        case .none:
            break
        case .crc32:
            let stored = XZDecoder.readUInt32(reader)
            guard stored == crc32 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("XZ CRC32 校验失败"))
            }
        case .crc64:
            let stored = XZDecoder.readUInt64(reader)
            guard stored == crc64 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("XZ CRC64 校验失败"))
            }
        case .sha256:
            let stored = XZDecoder.readBytes(reader, count: 32)
            guard stored == sha.finalize() else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("XZ SHA-256 校验失败"))
            }
        }
    }

    // MARK: - Byte helpers

    static func littleEndian32(_ data: Data, at offset: Int) -> UInt32 {
        guard data.count >= offset + 4 else { return 0 }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    static func readUInt32(_ reader: SequentialReader) -> UInt32 {
        var value: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            value |= UInt32(reader.readByte()) << UInt32(shift)
        }
        return value
    }

    static func readUInt64(_ reader: SequentialReader) -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 8) {
            value |= UInt64(reader.readByte()) << UInt64(shift)
        }
        return value
    }

    static func readBytes(_ reader: SequentialReader, count: Int) -> Data {
        var data = Data()
        data.reserveCapacity(count)
        for _ in 0..<count { data.append(reader.readByte()) }
        return data
    }
}

/// Cursor over a block header, with the varint flavour XZ uses (little endian,
/// seven bits per byte, at most nine bytes).
struct XZCursor {
    let data: Data
    private var index = 0

    init(data: Data) {
        self.data = data
    }

    mutating func skip(_ count: Int) throws {
        guard index + count <= data.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块头被截断"))
        }
        index += count
    }

    mutating func byte() throws -> UInt8 {
        guard index < data.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块头被截断"))
        }
        defer { index += 1 }
        return data[data.startIndex + index]
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard index + count <= data.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 块头被截断"))
        }
        defer { index += count }
        return data.subdata(in: (data.startIndex + index)..<(data.startIndex + index + count))
    }

    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        for _ in 0..<9 {
            let byte = try self.byte()
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        throw ArchiveError.corruptArchive(reason: L10n.tr("XZ 变长整数过长"))
    }
}
