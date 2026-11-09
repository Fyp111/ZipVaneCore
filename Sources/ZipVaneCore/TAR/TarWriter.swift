import Foundation
import ZipVaneL10n

/// TAR writer (POSIX ustar with PAX extensions for long paths).
///
/// TAR has no compression and no encryption of its own — it is a plain
/// concatenation of 512-byte headers and payloads, which is exactly why it
/// streams well and why `.tar.gz` is built by gzipping this output.
final class TarWriter: PackWriter {

    private let url: URL
    private let handle: FileHandle
    private(set) var entryCount = 0
    private(set) var uncompressedBytes: Int64 = 0
    private(set) var archiveBytes: Int64 = 0

    init(url: URL) throws {
        self.url = url
        FileManager.default.createFile(atPath: url.path, contents: nil)
        do {
            self.handle = try FileHandle(forWritingTo: url)
        } catch {
            throw ArchiveError.io(L10n.tr("无法写入 %@：%@", url.lastPathComponent, error.localizedDescription))
        }
    }

    deinit {
        try? handle.close()
    }

    // MARK: - Entries

    func addDirectory(path: String, modificationDate: Date) throws {
        let name = path.hasSuffix("/") ? path : path + "/"
        try writeHeader(name: name, size: 0, type: "5", mode: 0o755, date: modificationDate)
        entryCount += 1
    }

    func addData(_ data: Data, path: String, modificationDate: Date) throws {
        try writeHeader(name: path, size: Int64(data.count), type: "0", mode: 0o644, date: modificationDate)
        try write(data)
        try writePadding(Int64(data.count))
        entryCount += 1
        uncompressedBytes += Int64(data.count)
    }

    func addFile(at url: URL, path: String, modificationDate: Date) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        try writeHeader(name: path, size: size, type: "0", mode: 0o644, date: modificationDate)

        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var remaining = size
        while remaining > 0 {
            guard let chunk = try reader.read(upToCount: Int(min(remaining, 512 * 1024))), !chunk.isEmpty else {
                throw ArchiveError.io(L10n.tr("读取 %@ 失败", path))
            }
            try write(chunk)
            remaining -= Int64(chunk.count)
        }
        try writePadding(size)
        entryCount += 1
        uncompressedBytes += size
    }

    func finish() throws {
        // TAR ends with two zero blocks.
        try write(Data(count: 1024))
        try handle.close()
    }

    // MARK: - Serialisation

    private func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        archiveBytes += Int64(data.count)
    }

    private func writePadding(_ size: Int64) throws {
        let remainder = size % 512
        if remainder != 0 {
            try write(Data(count: Int(512 - remainder)))
        }
    }

    /// Writes a PAX extended header first when the path does not fit in the
    /// 100-byte ustar name field (CJK paths fill it quickly).
    private func writeHeader(name: String, size: Int64, type: Character, mode: Int, date: Date) throws {
        let nameBytes = Array(name.utf8)
        if nameBytes.count > 100 {
            let record = TarWriter.paxRecord(key: "path", value: name)
            let headerName = "PaxHeaders/" + String(name.suffix(30))
            try writeBlock(name: String(headerName.prefix(90)), size: Int64(record.count),
                           type: "x", mode: 0o644, date: date, linkName: "")
            try write(record)
            try writePadding(Int64(record.count))
        }
        try writeBlock(name: name, size: size, type: type, mode: mode, date: date, linkName: "")
    }

    private func writeBlock(name: String, size: Int64, type: Character, mode: Int, date: Date, linkName: String) throws {
        var block = [UInt8](repeating: 0, count: 512)

        func put(_ bytes: [UInt8], at offset: Int) {
            for (index, byte) in bytes.enumerated() where offset + index < block.count {
                block[offset + index] = byte
            }
        }

        put(Array(name.utf8.prefix(100)), at: 0)
        put(TarWriter.octal(Int64(mode), width: 8), at: 100)
        put(TarWriter.octal(0, width: 8), at: 108)          // uid
        put(TarWriter.octal(0, width: 8), at: 116)          // gid
        put(TarWriter.sizeField(size, width: 12), at: 124)
        put(TarWriter.octal(Int64(date.timeIntervalSince1970), width: 12), at: 136)
        put(Array(repeating: UInt8(ascii: " "), count: 8), at: 148)  // checksum placeholder
        put([type.asciiValue ?? 0x30], at: 156)
        put(Array(linkName.utf8.prefix(100)), at: 157)
        put([0x75, 0x73, 0x74, 0x61, 0x72, 0x00], at: 257)   // "ustar\0"
        put([0x30, 0x30], at: 263)                            // "00"
        put(Array("mobile".utf8), at: 265)                    // uname
        put(Array("mobile".utf8), at: 297)                    // gname

        var checksum = 0
        for byte in block { checksum += Int(byte) }
        // The checksum field is 6 octal digits, NUL, space.
        let text = String(checksum, radix: 8)
        let padded = String(repeating: "0", count: max(0, 6 - text.count)) + text
        put(Array(padded.utf8.prefix(6)), at: 148)
        block[154] = 0
        block[155] = 0x20

        try write(Data(block))
    }

    private static func octal(_ value: Int64, width: Int) -> [UInt8] {
        let text = String(max(0, value), radix: 8)
        let digits = String(repeating: "0", count: max(0, width - 1 - text.count)) + text
        var bytes = Array(digits.utf8.prefix(width - 1))
        bytes.append(0)
        return bytes
    }

    /// 八进制放不下时改用 GNU base-256（首字节 0x80 置位）。
    ///
    /// 12 字节字段只有 11 位八进制，≥ 8 GiB 的条目以前会被 `prefix` 截成高位，
    /// 8 GiB 写成 1 GiB，随后整包头部按错误长度错位（下一个条目从文件中间开始）。
    /// 读取端 `TarEngine.parseNumber` 本来就认 base-256，所以写端补上即可。
    private static func sizeField(_ value: Int64, width: Int) -> [UInt8] {
        let text = String(max(0, value), radix: 8)
        guard text.count > width - 1 else { return octal(value, width: width) }
        var bytes = [UInt8](repeating: 0, count: width)
        var remaining = UInt64(bitPattern: value)
        for index in stride(from: width - 1, through: 1, by: -1) {
            bytes[index] = UInt8(truncatingIfNeeded: remaining)
            remaining >>= 8
        }
        bytes[0] = 0x80
        return bytes
    }

    /// PAX record: "<length> path=<value>\n" where the length counts itself.
    static func paxRecord(key: String, value: String) -> Data {
        let body = " \(key)=\(value)\n"
        var length = body.utf8.count
        while true {
            let candidate = String(length) + body
            if candidate.utf8.count == length {
                return Data(candidate.utf8)
            }
            length = candidate.utf8.count
        }
    }
}
