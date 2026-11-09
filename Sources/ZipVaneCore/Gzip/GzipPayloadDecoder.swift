import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// GZIP (RFC 1952): a 10-byte header plus optional name/comment fields, then a
/// raw deflate stream and an 8-byte trailer (CRC32 + ISIZE).
///
/// 一个 `.gz` 文件可以由**多个成员**首尾相接组成（`cat a.gz b.gz`），每个成员
/// 各有自己的头、deflate 流和尾部校验。以前这里只解第一个成员、且完全不读
/// 尾部：截断的包会被当成完整解压，拼接的包会静默丢内容——两者都报成功。
struct GzipPayloadDecoder: PayloadDecoder {

    let tarFormat: ArchiveFormat = .tarGz
    let singleFormat: ArchiveFormat = .gzip

    func singleEntry(for url: URL) throws -> (name: String, date: Date?) {
        let header = try GzipPayloadDecoder.readHeader(url: url)
        return (header.fileName ?? GzipPayloadDecoder.defaultName(for: url), header.modificationDate)
    }

    func decode(url: URL, to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        let file = try FileSource(url: url)
        defer { file.close() }
        let reader = GzipMemberReader(source: file)

        // 逐成员解：每个成员自带 CRC32/ISIZE，校验只覆盖自己那一段。
        repeat {
            _ = try GzipPayloadDecoder.parseHeader(reader)
            var crc: UInt32 = 0
            var size: UInt64 = 0
            let leftover = try RawInflater.inflate(next: {
                try reader.nextChunk()
            }, sink: { chunk in
                crc = CRC32.update(crc, with: chunk)
                size &+= UInt64(chunk.count)
                try handle.write(contentsOf: chunk)
            })
            // deflate 解码器会把成员尾部之后的数据一起读进缓冲，必须还回去，
            // 否则下一个成员的头就被吞掉了。
            reader.unread(leftover)
            try GzipPayloadDecoder.verifyTrailer(reader: reader, crc: crc, size: size)
        } while try reader.hasMore()
    }

    // MARK: - Header

    struct Header {
        var fileName: String?
        var modificationDate: Date?
    }

    static func readHeader(url: URL) throws -> Header {
        let source = try FileSource(url: url)
        defer { source.close() }
        return try parseHeader(GzipMemberReader(source: source))
    }

    static func parseHeader(_ reader: GzipMemberReader) throws -> Header {
        guard let fixed = try reader.read(count: 10) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 文件太小"))
        }
        let bytes = [UInt8](fixed)
        guard bytes[0] == 0x1F, bytes[1] == 0x8B else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 标识不正确"))
        }
        // RFC 1952 只定义了一种压缩方法，其余值不是 DEFLATE。
        guard bytes[2] == 0x08 else {
            throw ArchiveError.unsupportedFeature(L10n.tr("GZIP 压缩方法不受支持"))
        }
        let flags = bytes[3]
        // 高三位是保留位，规范要求必须为 0（Set 了说明不是 GZIP 或已损坏）。
        guard flags & 0xE0 == 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 头损坏"))
        }
        let mtime = UInt32(bytes[4])
            | (UInt32(bytes[5]) << 8)
            | (UInt32(bytes[6]) << 16)
            | (UInt32(bytes[7]) << 24)

        if flags & 0x04 != 0 { // FEXTRA
            guard let lengthBytes = try reader.read(count: 2) else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 头损坏"))
            }
            let length = Int(lengthBytes[lengthBytes.startIndex])
                | (Int(lengthBytes[lengthBytes.startIndex + 1]) << 8)
            guard try reader.skip(count: length) else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 头损坏"))
            }
        }
        var fileName: String?
        if flags & 0x08 != 0 { // FNAME
            fileName = String(bytes: try reader.readCString(), encoding: .utf8)
        }
        if flags & 0x10 != 0 { // FCOMMENT
            _ = try reader.readCString()
        }
        if flags & 0x02 != 0 { // FHCRC
            guard try reader.skip(count: 2) else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 头损坏"))
            }
        }

        return Header(
            fileName: fileName,
            modificationDate: mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(mtime)) : nil
        )
    }

    // MARK: - Trailer

    /// 尾部 8 字节：CRC32(明文) + ISIZE(明文长度 mod 2^32)。
    static func verifyTrailer(reader: GzipMemberReader, crc: UInt32, size: UInt64) throws {
        guard let trailer = try reader.read(count: 8) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 数据不完整"))
        }
        guard littleEndian32(trailer, at: 0) == crc else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 内容校验失败"))
        }
        guard littleEndian32(trailer, at: 4) == UInt32(truncatingIfNeeded: size) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 长度校验失败"))
        }
    }

    private static func littleEndian32(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 {
            value |= UInt32(data[data.startIndex + offset + index]) << (8 * UInt32(index))
        }
        return value
    }

    static func defaultName(for url: URL) -> String {
        let name = url.lastPathComponent
        for suffix in [".gz", ".gzip", ".tgz"] where name.lowercased().hasSuffix(suffix) {
            return String(name.dropLast(suffix.count)) + (suffix == ".tgz" ? ".tar" : "")
        }
        return name + ".out"
    }
}

/// GZIP 成员流的顺序读取器，带一级回推缓冲。
///
/// 存在的理由只有一个：deflate 解码器（`compression_stream`）读到流末尾时
/// 往往已经把后面的字节一起消费了，而 GZIP 的尾部校验、下一个成员的头都紧跟
/// 在那之后。`Inflater.inflateMember` 把余量还回来，这里负责塞回缓冲。
final class GzipMemberReader {
    private let source: FileSource
    private var pending = Data()
    private var atEnd = false

    init(source: FileSource) {
        self.source = source
    }

    /// 给 `Inflater` 的拉取口：先吐回推缓冲，再直读源。
    func nextChunk() throws -> Data? {
        if !pending.isEmpty {
            let chunk = pending
            pending = Data()
            return chunk
        }
        return try source.read(upTo: 256 * 1024)
    }

    func unread(_ data: Data) {
        guard !data.isEmpty else { return }
        pending = pending.isEmpty ? data : data + pending
    }

    /// 读满 `count` 字节；到流尾返回 nil。
    func read(count: Int) throws -> Data? {
        try fill(count)
        guard pending.count >= count else { return nil }
        let slice = Data(pending.prefix(count))
        pending = Data(pending.dropFirst(count))
        return slice
    }

    /// 跳过 `count` 字节；不足返回 false。
    func skip(count: Int) throws -> Bool {
        guard count >= 0 else { return false }
        try fill(count)
        guard pending.count >= count else { return false }
        pending = Data(pending.dropFirst(count))
        return true
    }

    /// 读到 NUL（含）为止，返回不含 NUL 的内容（FNAME / FCOMMENT）。
    func readCString() throws -> [UInt8] {
        var result: [UInt8] = []
        while true {
            guard let byte = try read(count: 1)?.first else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 头损坏"))
            }
            if byte == 0 { return result }
            // 头部字段不可能这么长：挡住没有 NUL 的畸形头无限吃内存。
            guard result.count < 64 * 1024 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("GZIP 头损坏"))
            }
            result.append(byte)
        }
    }

    /// 后面还有没有下一个成员。
    func hasMore() throws -> Bool {
        try fill(1)
        return !pending.isEmpty
    }

    private func fill(_ minimum: Int) throws {
        while pending.count < minimum, !atEnd {
            guard let chunk = try source.read(upTo: 256 * 1024), !chunk.isEmpty else {
                atEnd = true
                return
            }
            pending.append(chunk)
        }
    }
}
