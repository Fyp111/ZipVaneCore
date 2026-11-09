import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// ZIP reader: central directory parsing (with ZIP64), stored/deflate decoding,
/// traditional PKWARE decryption and unicode name extras.
final class ZipEngine: ArchiveEngine {

    let format: ArchiveFormat = .zip
    private(set) var entries: [ArchiveEntry] = []
    private(set) var isEncrypted = false

    private let url: URL
    private let fileSize: UInt64
    private var records: [Record] = []
    /// Self-extracting archives prepend bytes, shifting every offset. The
    /// difference between the recorded CD offset and where it really sits is
    /// applied to every local header lookup.
    private var offsetShift: Int64 = 0

    private struct Record {
        let method: UInt16
        let flags: UInt16
        let crc: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let rawName: String
        let externalAttributes: UInt32
        let modDate: Date?
        let dosTime: UInt16
        let encrypted: Bool
        let aesStrength: Int?
        let aesMethod: UInt16?
    }

    init(url: URL) throws {
        self.url = url
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.fileSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ArchiveError.unreadable(error.localizedDescription)
        }
        defer { try? handle.close() }
        try parseCentralDirectory(handle: handle)

        var encrypted = false
        entries = records.enumerated().map { index, record in
            let isDirectory = record.rawName.hasSuffix("/")
                || (record.externalAttributes >> 16) & 0xF000 == 0x4000
            if record.encrypted { encrypted = true }
            return ArchiveEntry(
                index: index,
                path: record.rawName,
                isDirectory: isDirectory,
                uncompressedSize: ArchiveMath.clampedInt64(record.uncompressedSize),
                compressedSize: ArchiveMath.clampedInt64(record.compressedSize),
                modificationDate: record.modDate,
                crc32: record.crc,
                isEncrypted: record.encrypted
            )
        }
        // Drop records we cannot safely materialise (absolute paths, `..`).
        let safeIndices = Set(entries.filter { PathSanitizer.sanitize($0.path) != nil }.map(\.index))
        if safeIndices.count != entries.count {
            entries = entries.filter { safeIndices.contains($0.index) }
        }
        isEncrypted = encrypted
    }

    // MARK: - Central directory

    private func parseCentralDirectory(handle: FileHandle) throws {
        guard fileSize >= 22 else { throw ArchiveError.corruptArchive(reason: L10n.tr("文件太小")) }

        let tailLength = Int(min(fileSize, 66_000))
        try handle.seek(toOffset: fileSize - UInt64(tailLength))
        guard let tail = try handle.read(upToCount: tailLength), tail.count == tailLength else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("无法读取目录尾部"))
        }

        // End Of Central Directory: 0x06054b50，从尾部往前找（注释长度可变）。
        // `options: .backwards` 就是「最后一个出现的位置」，正是规范要求的扫法：
        // 底层 memmem 一次过，不必逐字节比四个字节（旧写法最多要造 6.6 万个
        // 四字节数组，只为看一眼相等）。
        let needle = Data([0x50, 0x4B, 0x05, 0x06])
        guard let signature = tail.range(of: needle, options: .backwards) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("找不到 ZIP 目录"))
        }
        let eocdOffset = tail.distance(from: tail.startIndex, to: signature.lowerBound)

        var cursor = ByteCursor(tail, offset: eocdOffset)
        try cursor.skip(4)
        _ = try cursor.readUInt16LE() // disk number
        _ = try cursor.readUInt16LE() // cd start disk
        _ = try cursor.readUInt16LE() // entries on disk
        var entryCount = UInt64(try cursor.readUInt16LE())
        var cdSize = UInt64(try cursor.readUInt32LE())
        var cdOffset = UInt64(try cursor.readUInt32LE())

        let eocdAbsolute = fileSize - UInt64(tailLength) + UInt64(eocdOffset)

        // ZIP64 locator sits 20 bytes before the EOCD.
        if eocdAbsolute >= 20 {
            try handle.seek(toOffset: eocdAbsolute - 20)
            if let locator = try handle.read(upToCount: 20), locator.count == 20 {
                var lc = ByteCursor(locator)
                if try lc.readUInt32LE() == 0x07064B50 {
                    _ = try lc.readUInt32LE()
                    let zip64Offset = try lc.readUInt64LE()
                    try handle.seek(toOffset: zip64Offset)
                    if let record = try handle.read(upToCount: 56), record.count >= 56 {
                        var rc = ByteCursor(record)
                        if try rc.readUInt32LE() == 0x06064B50 {
                            _ = try rc.readUInt64LE() // size of record
                            _ = try rc.readUInt16LE() // version made by
                            _ = try rc.readUInt16LE() // version needed
                            _ = try rc.readUInt32LE() // disk
                            _ = try rc.readUInt32LE() // cd disk
                            _ = try rc.readUInt64LE() // entries on disk
                            entryCount = try rc.readUInt64LE()
                            cdSize = try rc.readUInt64LE()
                            cdOffset = try rc.readUInt64LE()
                        }
                    }
                }
            }
        }

        guard cdSize <= fileSize, entryCount < 5_000_000 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("目录尺寸异常"))
        }

        func readDirectory(at offset: UInt64) throws -> Data? {
            // A legal empty archive ends right after the EOCD record.
            if cdSize == 0 { return Data() }
            guard offset <= fileSize, cdSize <= fileSize - offset else { return nil }
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: Int(cdSize))
        }

        var directory = try readDirectory(at: cdOffset)
        if directory == nil {
            // Offsets are wrong (prepended stub) — locate the CD by signature.
            try handle.seek(toOffset: ArchiveMath.subtract(eocdAbsolute, cdSize))
            if let candidate = try handle.read(upToCount: Int(cdSize)) {
                directory = candidate
                offsetShift = ArchiveMath.clampedInt64(ArchiveMath.subtract(eocdAbsolute, cdSize))
                    - ArchiveMath.clampedInt64(cdOffset)
            }
        }
        guard let directory else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("无法读取 ZIP 目录"))
        }

        var cursor2 = ByteCursor(directory)
        var parsed: [Record] = []
        while cursor2.remaining >= 46 {
            guard try cursor2.readUInt32LE() == 0x02014B50 else {
                // Trailing signature/comment data — stop instead of failing hard.
                break
            }
            _ = try cursor2.readUInt16LE() // version made by
            _ = try cursor2.readUInt16LE() // version needed
            let flags = try cursor2.readUInt16LE()
            let method = try cursor2.readUInt16LE()
            let dosTime = try cursor2.readUInt16LE()
            let dosDate = try cursor2.readUInt16LE()
            let crc = try cursor2.readUInt32LE()
            var compressed = UInt64(try cursor2.readUInt32LE())
            var uncompressed = UInt64(try cursor2.readUInt32LE())
            let nameLength = Int(try cursor2.readUInt16LE())
            let extraLength = Int(try cursor2.readUInt16LE())
            let commentLength = Int(try cursor2.readUInt16LE())
            _ = try cursor2.readUInt16LE() // disk start
            _ = try cursor2.readUInt16LE() // internal attributes
            let externalAttributes = try cursor2.readUInt32LE()
            var localOffset = UInt64(try cursor2.readUInt32LE())

            let nameData = try cursor2.readBytes(nameLength)
            let extra = try cursor2.readBytes(extraLength)
            if commentLength > 0 { try cursor2.skip(commentLength) }

            var aesStrength: Int?
            var aesMethod: UInt16?
            var unicodeName: String?
            var z64Uncompressed: UInt64?
            var z64Compressed: UInt64?
            var z64Offset: UInt64?

            var extraCursor = ByteCursor(extra)
            while extraCursor.remaining >= 4 {
                guard let headerID = try? extraCursor.readUInt16LE(),
                      let size = try? extraCursor.readUInt16LE() else { break }
                guard let payload = try? extraCursor.readBytes(Int(size)) else { break }
                switch headerID {
                case 0x0001: // ZIP64 extended information
                    var pc = ByteCursor(payload)
                    if uncompressed == 0xFFFF_FFFF, let v = try? pc.readUInt64LE() { z64Uncompressed = v }
                    if compressed == 0xFFFF_FFFF, let v = try? pc.readUInt64LE() { z64Compressed = v }
                    if localOffset == 0xFFFF_FFFF, let v = try? pc.readUInt64LE() { z64Offset = v }
                case 0x7075: // Info-ZIP Unicode Path
                    var pc = ByteCursor(payload)
                    if let version = try? pc.readByte(), version == 1,
                       (try? pc.readUInt32LE()) != nil,
                       let rest = try? pc.readBytes(pc.remaining),
                       let text = String(data: rest, encoding: .utf8) {
                        unicodeName = text
                    }
                case 0x9901: // WinZip AES: version(2) vendor(2) strength(1) method(2)
                    var pc = ByteCursor(payload)
                    _ = try? pc.readUInt16LE()
                    _ = try? pc.readUInt16LE()
                    if let strength = try? pc.readByte() { aesStrength = Int(strength) }
                    if let method = try? pc.readUInt16LE() { aesMethod = method }
                default:
                    break
                }
            }

            compressed = z64Compressed ?? compressed
            uncompressed = z64Uncompressed ?? uncompressed
            localOffset = z64Offset ?? localOffset

            let name = unicodeName ?? ZipEngine.decodeName(nameData, flags: flags)
            let record = Record(
                method: method,
                flags: flags,
                crc: crc,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset,
                rawName: name,
                externalAttributes: externalAttributes,
                modDate: Date.fromDOSTime(date: dosDate, time: dosTime),
                dosTime: dosTime,
                encrypted: (flags & 0x0001) != 0,
                aesStrength: aesStrength,
                aesMethod: aesMethod
            )
            parsed.append(record)
        }

        guard !parsed.isEmpty || entryCount == 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("目录为空"))
        }
        records = parsed
    }

    /// ZIP stores names as UTF-8 when bit 11 is set, otherwise CP437. We try
    /// UTF-8 first because plenty of writers set the wrong bit, then fall back
    /// to Latin-1 which is a decent CP437 approximation for western names.
    static func decodeName(_ data: Data, flags: UInt16) -> String {
        if let name = String(data: data, encoding: .utf8) { return name }
        if flags & 0x0800 != 0 { return String(decoding: data, as: UTF8.self) }
        return String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    // MARK: - Extraction

    func extract(
        _ targets: [ArchiveEntry],
        to destination: URL,
        options: ExtractOptions,
        control: ExtractionControl,
        progress: @escaping (ExtractProgress) -> Void
    ) throws -> EngineReport {
        let writer = ExtractionWriter(
            destination: destination,
            options: options,
            entries: targets,
            control: control,
            onProgress: progress
        )
        var report = EngineReport()

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ArchiveError.unreadable(error.localizedDescription)
        }
        defer { try? handle.close() }

        for entry in targets {
            try control.checkCancellation()
            guard entry.index < records.count else { continue }
            let record = records[entry.index]

            if entry.isDirectory {
                do {
                    try writer.createDirectory(for: entry)
                } catch let error as ArchiveError {
                    if case .cancelled = error { throw error }
                    report.warnings.append("\(TextClamp.name(entry.path))：\(TextClamp.name(error.localizedDescription))")
                }
                continue
            }

            guard let sink = try openSinkSkippingFailures(
                for: entry,
                writer: writer,
                report: &report
            ) else {
                continue
            }
            do {
                try extractRecord(record, entry: entry, sink: sink, handle: handle, options: options, control: control)
            } catch {
                sink.abort()
                guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                    throw error
                }
                // Keep going: a single corrupt entry (or a name this filesystem
                // refuses) should not discard everything already extracted.
                report.noteFailure(archiveError, entry: entry)
                writer.addSkipped(entry)
            }
        }
        writer.report(currentEntry: nil, force: true)
        report.warnings.append(contentsOf: writer.warnings)
        report.writtenBytes = writer.actualBytesWritten
        report.extractedFiles = writer.finishedFiles
        report.writtenURLs = writer.writtenURLs
        return report
    }

    /// Opens the output sink, turning a per-entry filesystem error (a name
    /// longer than 255 bytes, a permission problem) into a warning instead of
    /// aborting the whole archive.
    private func openSinkSkippingFailures(
        for entry: ArchiveEntry,
        writer: ExtractionWriter,
        report: inout EngineReport
    ) throws -> EntrySink? {
        do {
            guard let sink = try writer.openSink(for: entry) else {
                report.skippedEntries += 1
                return nil
            }
            return sink
        } catch {
            guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                throw error
            }
            report.noteFailure(archiveError, entry: entry)
            writer.addSkipped(entry)
            return nil
        }
    }

    private func extractRecord(
        _ record: Record,
        entry: ArchiveEntry,
        sink: EntrySink,
        handle: FileHandle,
        options: ExtractOptions,
        control: ExtractionControl
    ) throws {
        // Offsets come straight from the header (ZIP64 ones are 64-bit), so a
        // hostile value must be rejected, never converted blindly: `Int64(2^64-1)`
        // traps the process.
        //
        // `offsetShift` corrects archives that were prepended with a stub. When
        // the shift would push the offset below zero it is meaningless (the
        // directory offset itself was garbage), so fall back to the raw value.
        let base = Int64(clamping: record.localHeaderOffset)
        let (shifted, shiftOverflow) = base.addingReportingOverflow(offsetShift)
        let localOffset: UInt64
        if !shiftOverflow, shifted >= 0, UInt64(shifted) < fileSize {
            localOffset = UInt64(shifted)
        } else if record.localHeaderOffset < fileSize {
            localOffset = record.localHeaderOffset
        } else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 头部偏移越界", entry.path))
        }
        guard localOffset + 30 <= fileSize else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 头部偏移越界", entry.path))
        }
        try handle.seek(toOffset: localOffset)
        guard let header = try handle.read(upToCount: 30), header.count == 30 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 头部读取失败", entry.path))
        }
        var hc = ByteCursor(header)
        guard try hc.readUInt32LE() == 0x04034B50 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 缺少本地文件头", entry.path))
        }
        try hc.skip(22)
        let nameLength = Int(try hc.readUInt16LE())
        let extraLength = Int(try hc.readUInt16LE())
        let dataOffset = localOffset + 30 + UInt64(nameLength) + UInt64(extraLength)

        let password = options.password
        var streamStart = dataOffset
        var streamLength = record.compressedSize
        var crypto: ZipCrypto?
        var aesStream: AESStream?

        if let strength = record.aesStrength {
            // WinZip AE-2: salt(8/12/16，按密钥长度) + verifier(2) + 密文 + mac(10)。
            guard let password, !password.isEmpty else { throw ArchiveError.passwordRequired }
            let saltLength = WinZipAES.saltLength(forStrength: strength)
            let overhead = WinZipAES.overhead(forStrength: strength)
            guard streamLength >= UInt64(overhead) else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("%@ AES 数据不完整", entry.path))
            }
            let headerLength = saltLength + WinZipAES.verifierLength
            try handle.seek(toOffset: dataOffset)
            guard let prefix = try handle.read(upToCount: headerLength), prefix.count == headerLength else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 缺少 AES 头", entry.path))
            }
            let salt = prefix.prefix(saltLength)
            let verifier = Array(prefix.suffix(WinZipAES.verifierLength))
            let keys = try WinZipAES.deriveKeys(password: password, salt: salt, strength: strength)
            guard keys.verifier == verifier else { throw ArchiveError.wrongPassword }

            aesStream = AESStream(keys: keys)
            streamStart = dataOffset + UInt64(headerLength)
            streamLength = streamLength - UInt64(overhead)
            if record.encrypted == false { isEncrypted = true }
        } else if record.encrypted {
            guard let password, !password.isEmpty else { throw ArchiveError.passwordRequired }
            let source = try FileSource(handle: handle, offset: dataOffset, length: min(12, streamLength))
            let headerBytes = try source.readExactly(12)
            let decryptor = ZipCrypto(password: password)
            let decrypted = decryptor.decrypt(headerBytes)
            // The 12th header byte is either the CRC high byte (no data
            // descriptor) or the DOS time high byte.
            // Header byte 11 is the CRC high byte, or the DOS time high byte
            // when a data descriptor is used.
            let check = (record.flags & 0x0008) != 0
                ? UInt8(truncatingIfNeeded: record.dosTime >> 8)
                : UInt8(truncatingIfNeeded: record.crc >> 24)
            if decrypted[11] != check {
                throw ArchiveError.wrongPassword
            }
            crypto = decryptor
            streamStart = dataOffset + 12
            streamLength = record.compressedSize >= 12 ? record.compressedSize - 12 : 0
        }

        guard streamStart <= fileSize, streamLength <= fileSize - streamStart else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 数据越界", entry.path))
        }
        let source = try FileSource(handle: handle, offset: streamStart, length: streamLength)

        func decryptedChunk(_ data: Data) throws -> Data {
            if let aesStream { return try aesStream.decrypt(data) }
            return crypto?.decrypt(data) ?? data
        }

        let method = record.aesMethod ?? record.method
        switch method {
        case 0: // stored
            while let chunk = try source.read(upTo: 256 * 1024) {
                try control.checkCancellation()
                try sink.write(try decryptedChunk(chunk))
            }
        case 8: // deflate
            var buffer = Data()
            try Inflater.inflate(next: {
                guard let chunk = try source.read(upTo: 128 * 1024) else {
                    if !buffer.isEmpty {
                        let rest = buffer
                        buffer.removeAll(keepingCapacity: false)
                        return rest
                    }
                    return nil
                }
                return try decryptedChunk(chunk)
            }, sink: { data in
                try control.checkCancellation()
                try sink.write(data)
            })
        case 12: // BZIP2 — the entry holds a complete bzip2 stream
            let packed = try ZipEngine.readFully(source: source, transform: decryptedChunk)
            let decoder = BZ2Decoder(data: packed)
            try decoder.run { block in
                try control.checkCancellation()
                try sink.write(block)
            }
        case 14: // LZMA — 2-byte version, 2-byte property size, properties, stream
            let packed = try ZipEngine.readFully(source: source, transform: decryptedChunk)
            guard packed.count >= 9 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 的 LZMA 头不完整", entry.path))
            }
            let base = packed.startIndex
            let propertiesSize = Int(packed[base + 2]) | (Int(packed[base + 3]) << 8)
            guard propertiesSize == 5, packed.count >= 4 + propertiesSize else {
                throw ArchiveError.unsupportedMethod(format: "ZIP", method: L10n.tr("LZMA（属性长度 %@）", String(propertiesSize)))
            }
            let properties = packed.subdata(in: (base + 4)..<(base + 4 + propertiesSize))
            let payload = packed.subdata(in: (base + 4 + propertiesSize)..<packed.endIndex)
            let outputSize = try ArchiveMath.int(record.uncompressedSize, L10n.tr("ZIP LZMA 解压尺寸"))
            let reader = SequentialReader(data: payload)
            let limited = LimitedReader(reader: reader, limit: payload.count)
            let rangeDecoder = try RangeDecoder(reader: limited)
            let lzma = try LZMADecoder(
                properties: properties,
                dictionarySize: 0,
                expectedOutput: outputSize,
                sink: { data in
                    try control.checkCancellation()
                    try sink.write(data)
                }
            )
            try lzma.decode(rangeDecoder, outputSize: outputSize)
            try lzma.flush()
        case 93: // Zstandard — the entry payload is a plain zstd frame
            let packed = try ZipEngine.readFully(source: source, transform: decryptedChunk)
            try ZSTDDecoder.decode(packed) { block in
                try control.checkCancellation()
                try sink.write(Data(block))
            }
        case 9:
            throw ArchiveError.unsupportedMethod(format: "ZIP", method: "Deflate64")
        default:
            throw ArchiveError.unsupportedMethod(format: "ZIP", method: "method \(method)")
        }

        if let aesStream {
            let macOffset = dataOffset + record.compressedSize - UInt64(WinZipAES.macLength)
            try handle.seek(toOffset: macOffset)
            guard let expected = try handle.read(upToCount: WinZipAES.macLength),
                  expected.count == WinZipAES.macLength else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 缺少 AES 校验码", entry.path))
            }
            guard aesStream.finalize() == expected else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("%@ AES 校验码不匹配", entry.path))
            }
        }

        do {
            // AE-2 stores CRC = 0 on purpose: integrity comes from the AES MAC.
            try sink.finish(expectingCRC: record.aesStrength == nil ? record.crc : nil)
        } catch {
            // A CRC failure after decryption almost always means a bad password.
            throw record.encrypted ? ArchiveError.wrongPassword : error
        }
    }

    /// BZIP2/LZMA entries need the whole packed payload at once. 256 MB is the
    /// ceiling so a hostile archive cannot exhaust memory through this path.
    private static func readFully(
        source: FileSource,
        transform: (Data) throws -> Data
    ) throws -> Data {
        var data = Data()
        while let chunk = try source.read(upTo: 256 * 1024) {
            data.append(try transform(chunk))
            guard data.count <= 256 * 1024 * 1024 else {
                throw ArchiveError.unsupportedFeature(L10n.tr("超过 256 MB 的 ZIP 压缩条目"))
            }
        }
        return data
    }

    func data(for entry: ArchiveEntry, password: String?) throws -> Data {
        guard entry.index < records.count else { throw ArchiveError.entryNotFound(entry.path) }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneRead-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var options = ExtractOptions(password: password)
        options.overwrite = .overwrite
        options.flatten = true
        _ = try extract(
            [entry],
            to: tempRoot,
            options: options,
            control: ExtractionControl(),
            progress: { _ in }
        )
        // A flat single-entry extraction produces exactly one file, but its name
        // is the sanitised one — looking it up by the raw entry name misses
        // entries whose characters had to be rewritten.
        let file = singleExtractedFile(in: tempRoot)
            ?? tempRoot.appendingPathComponent(entry.name)
        guard let data = try? Data(contentsOf: file) else {
            throw ArchiveError.io(L10n.tr("无法读取解压后的 %@", entry.path))
        }
        return data
    }

    private func singleExtractedFile(in folder: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return nil }
        var found: URL?
        for case let url as URL in enumerator {
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?
                .isRegularFile ?? false
            guard isFile else { continue }
            if found != nil { return nil }
            found = url
        }
        return found
    }
}
