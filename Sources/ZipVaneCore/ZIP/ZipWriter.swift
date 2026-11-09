import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// ZIP writer with optional encryption.
///
/// Three encryption modes are supported, and the *absence* of encryption is a
/// first-class path: with `.none` no encryption flags, no extra fields and no
/// header bytes are written, so the result is an ordinary ZIP.
///
/// - `.none`      → plain ZIP (store or deflate)
/// - `.zipCrypto` → legacy PKWARE, maximum compatibility, weak by design
/// - `.aes256`    → WinZip AE-2 (method 99), strong, needs a capable reader
final class ZipWriter: PackWriter {

    private struct Entry {
        let name: [UInt8]
        let flags: UInt16
        let method: UInt16
        let realMethod: UInt16
        let dosTime: UInt16
        let dosDate: UInt16
        let crc: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localOffset: UInt64
        let externalAttributes: UInt32
    }

    private let url: URL
    private let options: ArchiveWriteOptions
    private let handle: FileHandle
    private let tempDir: URL
    private var entries: [Entry] = []
    private var offset: UInt64 = 0

    private(set) var entryCount = 0
    private(set) var uncompressedBytes: Int64 = 0
    var archiveBytes: Int64 { Int64(offset) }

    init(url: URL, options: ArchiveWriteOptions) throws {
        self.url = url
        self.options = options
        if options.replaceExisting {
            try? FileManager.default.removeItem(at: url)
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        do {
            self.handle = try FileHandle(forWritingTo: url)
        } catch {
            throw ArchiveError.io(L10n.tr("无法创建 %@：%@", url.lastPathComponent, error.localizedDescription))
        }
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVanePack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Entries

    func addDirectory(path: String, modificationDate: Date) throws {
        try writeEntry(
            name: path.hasSuffix("/") ? path : path + "/",
            isDirectory: true,
            tempPayload: nil,
            crc: 0,
            uncompressed: 0,
            compressedPayload: 0,
            method: 0,
            modificationDate: modificationDate
        )
    }

    func addData(_ data: Data, path: String, modificationDate: Date) throws {
        let payload = try makePayload(from: data)
        defer { try? FileManager.default.removeItem(at: payload.url) }
        try writeEntry(
            name: path,
            isDirectory: false,
            tempPayload: payload.url,
            crc: payload.crc,
            uncompressed: payload.uncompressed,
            compressedPayload: payload.compressed,
            method: payload.method,
            modificationDate: modificationDate
        )
    }

    func addFile(at url: URL, path: String, modificationDate: Date) throws {
        let payload = try makePayload(fromFile: url)
        defer { try? FileManager.default.removeItem(at: payload.url) }
        try writeEntry(
            name: path,
            isDirectory: false,
            tempPayload: payload.url,
            crc: payload.crc,
            uncompressed: payload.uncompressed,
            compressedPayload: payload.compressed,
            method: payload.method,
            modificationDate: modificationDate
        )
    }

    // MARK: - Compression pass

    private struct Payload {
        let url: URL
        let crc: UInt32
        let uncompressed: Int64
        let compressed: Int64
        let method: UInt16
    }

    private func makePayload(from data: Data) throws -> Payload {
        let temp = tempDir.appendingPathComponent("payload-\(UUID().uuidString)")
        let crc = CRC32.checksum(data)
        let compressed = try Deflater.compress(data, level: options.compression.deflateLevel)
        // 压不小就别压：已压缩的媒体文件在 deflate 下只会大几字节，还白花时间。
        if compressed.count < data.count {
            try compressed.write(to: temp)
            return Payload(url: temp, crc: crc, uncompressed: Int64(data.count),
                           compressed: Int64(compressed.count), method: 8)
        }
        try data.write(to: temp)
        return Payload(url: temp, crc: crc, uncompressed: Int64(data.count),
                       compressed: Int64(data.count), method: 0)
    }

    private func makePayload(fromFile source: URL) throws -> Payload {
        let temp = tempDir.appendingPathComponent("payload-\(UUID().uuidString)")
        let mode = options.compression

        // 白名单大文件（1 GB 视频）：任何档都存原样，零点几巴仙的收益不值得
        // 把编码时间翻几倍。
        if IncompressibleContent.skipsCompression(source) {
            let (crc, bytes) = try storeFile(source, to: temp)
            return Payload(url: temp, crc: crc, uncompressed: bytes,
                           compressed: bytes, method: 0)
        }

        let precompressed = IncompressibleContent.isLikelyIncompressible(source)

        // 标准档对已压格式直接存储：deflate 只剩零点几巴仙，不值得等。
        // 这同时给三档拉开了起点——一般、强力的真压收益从这里显出来。
        if mode == .standard, precompressed {
            let (crc, bytes) = try storeFile(source, to: temp)
            return Payload(url: temp, crc: crc, uncompressed: bytes,
                           compressed: bytes, method: 0)
        }

        let (crc, uncompressed) = try deflateFile(source, to: temp, level: mode.deflateLevel)
        var bestSize = fileSize(of: temp)
        var bestMethod: UInt16 = 8
        var bestURL = temp

        // 压不小就存原样：已压缩的媒体文件在 deflate 下只会大几字节。
        if bestSize >= uncompressed {
            bestURL = temp
            // CRC 是同一份未压缩数据的，存储与 deflate 算出来的必然相同；
            // 这里只需要新的字节数，不必再留一份 CRC。
            let (_, storedBytes) = try storeFile(source, to: temp)
            bestSize = storedBytes
            bestMethod = 0
        }

        // 强力档再比一道 BZIP2：对已压内容（图片/音频）它是唯一还能稳定挤出
        // 体积的编码器（实测比 deflate 9 再小 0.3–1%），对文本也赢 deflate 9
        // 一截。只对小于门槛的条目做——大文件上多一遍编码的时间不成比例。
        if mode == .strong, uncompressed <= ZipWriter.bzip2CandidateMaxBytes {
            let bz2 = tempDir.appendingPathComponent("payload-bz2-\(UUID().uuidString)")
            do {
                try BZip2Writer.compress(fileAt: source, to: bz2, blockSize100k: 9)
                let bz2Size = fileSize(of: bz2)
                if bz2Size > 0, bz2Size < bestSize {
                    try? FileManager.default.removeItem(at: bestURL)
                    bestURL = bz2
                    bestSize = bz2Size
                    bestMethod = 12
                } else {
                    try? FileManager.default.removeItem(at: bz2)
                }
            } catch {
                // BZIP2 失败不该毁掉条目：deflate（或存储）结果仍然合法。
                try? FileManager.default.removeItem(at: bz2)
            }
        }

        return Payload(url: bestURL, crc: crc, uncompressed: uncompressed,
                       compressed: bestSize, method: bestMethod)
    }

    /// 强力档 BZIP2 复核的条目尺寸上限：之上只跑 deflate，避免大文件双倍编码时间。
    private static let bzip2CandidateMaxBytes: Int64 = 8 * 1024 * 1024

    private func fileSize(of url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Streams `source` through the deflate encoder into `temp`.
    private func deflateFile(_ source: URL, to temp: URL, level: Int32) throws -> (UInt32, Int64) {
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: temp)
        defer { try? writer.close() }

        var crc: UInt32 = 0
        var uncompressed: Int64 = 0
        try Deflater.deflate(level: level, next: {
            guard let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty else { return nil }
            crc = CRC32.update(crc, with: chunk)
            uncompressed += Int64(chunk.count)
            return chunk
        }, sink: { chunk in
            try writer.write(contentsOf: chunk)
        })
        return (crc, uncompressed)
    }

    /// Copies `source` byte-for-byte into `temp`, returning its CRC and size.
    private func storeFile(_ source: URL, to temp: URL) throws -> (UInt32, Int64) {
        try? FileManager.default.removeItem(at: temp)
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: temp)
        defer { try? writer.close() }

        var crc: UInt32 = 0
        var bytes: Int64 = 0
        while let chunk = try reader.read(upToCount: 512 * 1024), !chunk.isEmpty {
            crc = CRC32.update(crc, with: chunk)
            bytes += Int64(chunk.count)
            try writer.write(contentsOf: chunk)
        }
        return (crc, bytes)
    }

    // MARK: - Entry serialisation

    private func writeEntry(
        name: String,
        isDirectory: Bool,
        tempPayload: URL?,
        crc: UInt32,
        uncompressed: Int64,
        compressedPayload: Int64,
        method: UInt16,
        modificationDate: Date
    ) throws {
        let nameBytes = Array(name.utf8)
        let (dosTime, dosDate) = modificationDate.dosDateTime()

        // Directories are never encrypted; an encrypted archive with empty
        // folders still uses plain directory records (that is what every tool does).
        let encryption: ArchiveEncryption = (isDirectory || !options.isEncrypted) ? .none : options.encryption
        let isAES = { if case .aes256 = encryption { return true } else { return false } }()

        let storedMethod: UInt16 = isAES ? 99 : method
        let storedSize = Int64(compressedPayload) + Int64(encryption.overhead)
        let needsZip64 = storedSize >= 0xFFFF_FFFF || uncompressed >= 0xFFFF_FFFF || offset >= 0xFFFF_FFFF

        var flags: UInt16 = 0
        if nameBytes.contains(where: { $0 > 0x7F }) { flags |= 0x0800 }   // UTF-8 names
        if encryption.isEnabled { flags |= 0x0001 }
        // Bit 2 是 method 8 的「最大压缩」提示位，只有「强力」档才真的成立；
        // 另外两档把这一位留空，免得声明了一个没做的承诺。
        if method == 8 && options.compression == .strong { flags |= 0x0002 }

        var extra: [UInt8] = []
        if needsZip64 {
            extra += ZipWriter.le16(0x0001)
            extra += ZipWriter.le16(16)
            extra += ZipWriter.le64(UInt64(max(0, uncompressed)))
            extra += ZipWriter.le64(UInt64(max(0, storedSize)))
        }
        if isAES {
            extra += ZipWriter.le16(0x9901)
            extra += ZipWriter.le16(7)
            extra += ZipWriter.le16(2)          // AE-2: CRC lives in the MAC
            extra += [0x41, 0x45]               // vendor "AE"
            extra += [3]                        // AES-256
            extra += ZipWriter.le16(method)     // real compression method
        }

        // BZIP2（method 12）由 PKWARE Appnote 4.6 引入，version needed 须 ≥ 4.6。
        let versionNeeded: UInt16 = isAES ? 51
            : (needsZip64 ? 45 : (method == 12 ? 46 : 20))

        var header: [UInt8] = []
        header += ZipWriter.le32(0x0403_4B50)
        header += ZipWriter.le16(versionNeeded)
        header += ZipWriter.le16(flags)
        header += ZipWriter.le16(storedMethod)
        header += ZipWriter.le16(dosTime)
        header += ZipWriter.le16(dosDate)
        header += ZipWriter.le32(isAES ? 0 : crc)
        header += ZipWriter.le32(needsZip64 ? 0xFFFF_FFFF : UInt32(storedSize))
        header += ZipWriter.le32(needsZip64 ? 0xFFFF_FFFF : UInt32(max(0, uncompressed)))
        header += ZipWriter.le16(UInt16(nameBytes.count))
        header += ZipWriter.le16(UInt16(extra.count))
        header += nameBytes
        header += extra

        let localOffset = offset
        try append(Data(header))

        if let tempPayload {
            try writePayload(from: tempPayload, crc: crc, dosTime: dosTime, encryption: encryption)
        }

        entries.append(Entry(
            name: nameBytes,
            flags: flags,
            method: storedMethod,
            realMethod: method,
            dosTime: dosTime,
            dosDate: dosDate,
            crc: isAES ? 0 : crc,
            compressedSize: UInt64(max(0, storedSize)),
            uncompressedSize: UInt64(max(0, uncompressed)),
            localOffset: localOffset,
            externalAttributes: isDirectory
                ? ((0o40755 << 16) | 0x10)
                : (0o100644 << 16)
        ))
        entryCount += 1
        if !isDirectory { uncompressedBytes += uncompressed }
    }

    private func writePayload(
        from temp: URL,
        crc: UInt32,
        dosTime: UInt16,
        encryption: ArchiveEncryption
    ) throws {
        let reader = try FileHandle(forReadingFrom: temp)
        defer { try? reader.close() }

        switch encryption {
        case .none:
            while let chunk = try reader.read(upToCount: 512 * 1024), !chunk.isEmpty {
                try append(chunk)
            }

        case .zipCrypto(let password):
            let crypto = ZipCrypto(password: password)
            try append(crypto.makeHeader(crc: crc, dosTime: dosTime, usesDataDescriptor: false))
            while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try append(crypto.encrypt(chunk))
            }

        case .aes256(let password):
            let salt = WinZipAES.randomSalt()
            let keys = try WinZipAES.deriveKeys(password: password, salt: salt, strength: 3)
            try append(salt)
            try append(Data(keys.verifier))

            let mac = WinZipAES.MACRecorder(key: keys.authentication)
            var counter: UInt64 = 1
            while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
                let (cipher, next) = try WinZipAES.ctr(chunk, key: keys.encryption, counter: counter)
                counter = next
                mac.update(cipher)
                try append(cipher)
            }
            try append(mac.finalize())
        }
    }

    private func append(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
    }

    // MARK: - Finish

    func finish() throws {
        let directoryOffset = offset
        for entry in entries {
            try append(centralRecord(for: entry))
        }
        let directorySize = offset - directoryOffset
        try append(endRecord(directoryOffset: directoryOffset, directorySize: directorySize))
        try handle.close()
    }

    private func centralRecord(for entry: Entry) -> Data {
        let needsZip64Sizes = entry.compressedSize >= 0xFFFF_FFFF || entry.uncompressedSize >= 0xFFFF_FFFF
        let needsZip64Offset = entry.localOffset >= 0xFFFF_FFFF

        var extra: [UInt8] = []
        if needsZip64Sizes || needsZip64Offset {
            var payload: [UInt8] = []
            if entry.uncompressedSize >= 0xFFFF_FFFF { payload += ZipWriter.le64(entry.uncompressedSize) }
            if entry.compressedSize >= 0xFFFF_FFFF { payload += ZipWriter.le64(entry.compressedSize) }
            if needsZip64Offset { payload += ZipWriter.le64(entry.localOffset) }
            extra += ZipWriter.le16(0x0001)
            extra += ZipWriter.le16(UInt16(payload.count))
            extra += payload
        }
        if entry.method == 99 {
            // The AES extra field has to be repeated in the central directory.
            extra += ZipWriter.le16(0x9901)
            extra += ZipWriter.le16(7)
            extra += ZipWriter.le16(2)
            extra += [0x41, 0x45, 3]
            extra += ZipWriter.le16(entry.realMethod)
        }

        var record: [UInt8] = []
        record += ZipWriter.le32(0x0201_4B50)
        record += ZipWriter.le16(0x031E)                       // made by: Unix, 3.0
        record += ZipWriter.le16(entry.method == 99 ? 51
            : (needsZip64Sizes ? 45 : (entry.realMethod == 12 ? 46 : 20)))
        record += ZipWriter.le16(entry.flags)
        record += ZipWriter.le16(entry.method)
        record += ZipWriter.le16(entry.dosTime)
        record += ZipWriter.le16(entry.dosDate)
        record += ZipWriter.le32(entry.crc)
        record += ZipWriter.le32(needsZip64Sizes ? 0xFFFF_FFFF : UInt32(entry.compressedSize))
        record += ZipWriter.le32(needsZip64Sizes ? 0xFFFF_FFFF : UInt32(entry.uncompressedSize))
        record += ZipWriter.le16(UInt16(entry.name.count))
        record += ZipWriter.le16(UInt16(extra.count))
        record += ZipWriter.le16(0)                            // comment length
        record += ZipWriter.le16(0)                            // disk number
        record += ZipWriter.le16(0)                            // internal attributes
        record += ZipWriter.le32(entry.externalAttributes)
        record += ZipWriter.le32(needsZip64Offset ? 0xFFFF_FFFF : UInt32(entry.localOffset))
        record += entry.name
        record += extra
        return Data(record)
    }

    private func endRecord(directoryOffset: UInt64, directorySize: UInt64) -> Data {
        let needsZip64 = entries.count >= 0xFFFF
            || directoryOffset >= 0xFFFF_FFFF
            || directorySize >= 0xFFFF_FFFF

        var data = Data()
        if needsZip64 {
            let recordOffset = offset
            var zip64: [UInt8] = []
            zip64 += ZipWriter.le32(0x0606_4B50)
            zip64 += ZipWriter.le64(44)                        // size of the remaining record
            zip64 += ZipWriter.le16(45)
            zip64 += ZipWriter.le16(45)
            zip64 += ZipWriter.le32(0)                         // this disk
            zip64 += ZipWriter.le32(0)                         // disk with CD
            zip64 += ZipWriter.le64(UInt64(entries.count))
            zip64 += ZipWriter.le64(UInt64(entries.count))
            zip64 += ZipWriter.le64(directorySize)
            zip64 += ZipWriter.le64(directoryOffset)
            data.append(contentsOf: zip64)

            var locator: [UInt8] = []
            locator += ZipWriter.le32(0x0706_4B50)
            locator += ZipWriter.le32(0)
            locator += ZipWriter.le64(recordOffset)
            locator += ZipWriter.le32(1)
            data.append(contentsOf: locator)
        }

        var eocd: [UInt8] = []
        eocd += ZipWriter.le32(0x0605_4B50)
        eocd += ZipWriter.le16(0)
        eocd += ZipWriter.le16(0)
        eocd += ZipWriter.le16(needsZip64 ? 0xFFFF : UInt16(entries.count))
        eocd += ZipWriter.le16(needsZip64 ? 0xFFFF : UInt16(entries.count))
        eocd += ZipWriter.le32(needsZip64 ? 0xFFFF_FFFF : UInt32(directorySize))
        eocd += ZipWriter.le32(needsZip64 ? 0xFFFF_FFFF : UInt32(directoryOffset))
        eocd += ZipWriter.le16(0)                              // comment length
        data.append(contentsOf: eocd)
        return data
    }

    // MARK: - Byte helpers

    static func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
    }

    static func le32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
    }

    static func le64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }
}
