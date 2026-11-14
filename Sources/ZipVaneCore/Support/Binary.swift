import Foundation
import ZipVaneL10n

/// Table driven CRC-32 (IEEE 802.3), used by ZIP, GZIP and 7z containers.
///
/// 每个解出来的字节都要过一遍，所以主路径按 8 字节一组走「切片查表」：
/// 一次折叠 8 个字节，比逐字节快大约 4~6 倍。尾部不足 8 字节仍走单字节表。
/// `zipCryptoUpdate` 是 PKWARE 的密钥调度，它按字节推进，只能保留单字节版本。
public enum CRC32 {
    /// 8 张表：slices[0] 是基础表，slices[n] 由 slices[n-1] 右移 8 位再查基础表得到。
    private static let slices: [[UInt32]] = {
        var base = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
            }
            base[i] = crc
        }
        var tables = [base]
        for _ in 1..<8 {
            let prev = tables[tables.count - 1]
            var next = [UInt32](repeating: 0, count: 256)
            for i in 0..<256 {
                let value = prev[i]
                next[i] = (value >> 8) ^ base[Int(value & 0xFF)]
            }
            tables.append(next)
        }
        return tables
    }()

    public static func checksum(_ data: Data) -> UInt32 {
        update(0, with: data)
    }

    /// Raw (non-inverted) update used by the traditional PKWARE ZipCrypto key
    /// schedule, which keeps CRCs in internal form.
    static func zipCryptoUpdate(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
        slices[0][Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }

    public static func update(_ crc: UInt32, with data: Data) -> UInt32 {
        guard !data.isEmpty else { return crc }
        var value = crc ^ 0xFFFF_FFFF
        let tables = slices
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            let count = bytes.count
            if count >= 8 {
                while index <= count - 8 {
                    let lo = UInt32(bytes[index])
                        | (UInt32(bytes[index + 1]) << 8)
                        | (UInt32(bytes[index + 2]) << 16)
                        | (UInt32(bytes[index + 3]) << 24)
                    let hi = UInt32(bytes[index + 4])
                        | (UInt32(bytes[index + 5]) << 8)
                        | (UInt32(bytes[index + 6]) << 16)
                        | (UInt32(bytes[index + 7]) << 24)
                    let mixed = lo ^ value
                    value = tables[7][Int(mixed & 0xFF)]
                        ^ tables[6][Int((mixed >> 8) & 0xFF)]
                        ^ tables[5][Int((mixed >> 16) & 0xFF)]
                        ^ tables[4][Int((mixed >> 24) & 0xFF)]
                        ^ tables[3][Int(hi & 0xFF)]
                        ^ tables[2][Int((hi >> 8) & 0xFF)]
                        ^ tables[1][Int((hi >> 16) & 0xFF)]
                        ^ tables[0][Int((hi >> 24) & 0xFF)]
                    index += 8
                }
            }
            while index < count {
                value = tables[0][Int((value ^ UInt32(bytes[index])) & 0xFF)] ^ (value >> 8)
                index += 1
            }
        }
        return value ^ 0xFFFF_FFFF
    }
}

/// Cursor over an in-memory buffer with bounds checking. Header parsing in all
/// containers is "read a varint, read a bit vector, read a string", so a tiny
/// cursor keeps the parsers readable.
struct ByteCursor {
    let data: Data
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    var remaining: Int { data.count - offset }
    var isAtEnd: Bool { offset >= data.count }

    mutating func readByte() throws -> UInt8 {
        guard offset < data.count else { throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾")) }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾"))
        }
        defer { offset += count }
        return data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾"))
        }
        offset += count
    }

    mutating func readUInt16LE() throws -> UInt16 {
        guard remaining >= 2 else { throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾")) }
        let i = data.startIndex + offset
        offset += 2
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    mutating func readUInt32LE() throws -> UInt32 {
        guard remaining >= 4 else { throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾")) }
        let i = data.startIndex + offset
        offset += 4
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    mutating func readUInt64LE() throws -> UInt64 {
        guard remaining >= 8 else { throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾")) }
        let i = data.startIndex + offset
        offset += 8
        var value: UInt64 = 0
        for shift in 0..<8 {
            value |= UInt64(data[i + shift]) << (shift * 8)
        }
        return value
    }

    /// 7z "number": 7 bits per byte, high bit means "more bytes follow".
    mutating func readSevenZipNumber() throws -> UInt64 {
        let first = try readByte()
        var mask: UInt8 = 0x80
        var value: UInt64 = 0
        for i in 0..<8 {
            if first & mask == 0 {
                let high = UInt64(first & (mask &- 1))
                return value | (high << (i * 8))
            }
            value |= UInt64(try readByte()) << (i * 8)
            mask >>= 1
        }
        return value
    }
}

/// Sequential reader over a byte range of a file. Used for compressed streams
/// so a 2 GB entry never has to sit in memory.
final class FileSource {
    private let handle: FileHandle
    private var position: UInt64
    private let end: UInt64
    private(set) var bytesRead: UInt64 = 0

    init(handle: FileHandle, offset: UInt64, length: UInt64) throws {
        self.handle = handle
        self.position = offset
        self.end = offset &+ length
        try handle.seek(toOffset: offset)
    }

    convenience init(url: URL, offset: UInt64 = 0, length: UInt64? = nil) throws {
        let handle = try FileHandle(forReadingFrom: url)
        let size = try handle.seekToEnd()
        let start = min(offset, size)
        try self.init(handle: handle, offset: start, length: length ?? (size - start))
    }

    /// Returns `nil` at end of range.
    func read(upTo count: Int) throws -> Data? {
        guard position < end else { return nil }
        let want = Int(min(UInt64(count), end - position))
        guard want > 0 else { return nil }
        guard let data = try handle.read(upToCount: want), !data.isEmpty else { return nil }
        position += UInt64(data.count)
        bytesRead += UInt64(data.count)
        return data
    }

    func readExactly(_ count: Int) throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            guard let chunk = try read(upTo: count - buffer.count) else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("意外的文件结尾"))
            }
            buffer.append(chunk)
        }
        return buffer
    }

    func skip(_ count: UInt64) throws {
        let target = min(end, position &+ count)
        position = target
        try handle.seek(toOffset: target)
    }

    func close() {
        try? handle.close()
    }
}

extension Date {
    /// MS-DOS timestamp used by ZIP: 2 second resolution, 1980 epoch.
    static func fromDOSTime(date: UInt16, time: UInt16) -> Date? {
        let day = Int(date & 0x1F)
        let month = Int((date >> 5) & 0x0F)
        let year = Int((date >> 9) & 0x7F) + 1980
        let second = Int(time & 0x1F) * 2
        let minute = Int((time >> 5) & 0x3F)
        let hour = Int((time >> 11) & 0x1F)
        guard month >= 1, month <= 12, day >= 1, day <= 31 else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = min(second, 59)
        return Calendar(identifier: .gregorian).date(from: components)
    }

    /// 7z stores Windows FILETIME: 100ns ticks since 1601-01-01.
    static func fromWindowsFileTime(_ ticks: UInt64) -> Date? {
        guard ticks > 0 else { return nil }
        let secondsSince1601 = Double(ticks) / 10_000_000
        let unixEpochOffset = 11_644_473_600.0
        let seconds = secondsSince1601 - unixEpochOffset
        guard seconds > -62_135_596_800, seconds < 253_402_300_799 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}
