import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// RAR reader. The container (block structure, names, sizes, timestamps) is
/// parsed natively for both RAR4 and RAR5. *Stored* entries are copied
/// straight out of the file; compressed entries (RAR's proprietary LZ/PPMd
/// coders, methods 0x31-0x35) and encrypted entries are delegated to the
/// vendored UnRAR library through `UnrarBridge` (freeware license — the
/// full text ships with the sources in `Sources/CUnrar/unrar/license.txt`).
final class RarEngine: ArchiveEngine {

    let format: ArchiveFormat = .rar
    private(set) var entries: [ArchiveEntry] = []
    private(set) var isEncrypted = false

    private let url: URL
    private let fileSize: UInt64
    private var items: [Item] = []

    struct Item {
        let entry: ArchiveEntry
        let dataOffset: UInt64
        let dataSize: UInt64
        let method: Int
        let encrypted: Bool
    }

    init(url: URL) throws {
        self.url = url
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.fileSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        guard let signature = try handle.read(upToCount: 8), signature.count >= 7 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("RAR 文件太小"))
        }
        let bytes = [UInt8](signature)
        if bytes.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]) {
            try parseRAR5(handle: handle)
        } else if bytes.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) {
            try parseRAR4(handle: handle)
        } else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("RAR 标识不正确"))
        }
        entries = items.map(\.entry)
    }

    // MARK: - RAR 5

    private func parseRAR5(handle: FileHandle) throws {
        var position: UInt64 = 8
        var index = 0
        while position < fileSize, fileSize - position > 8 {
            try handle.seek(toOffset: position)
            guard let raw = try handle.read(upToCount: 12), raw.count >= 8 else { break }
            var cursor = ByteCursor(raw)
            _ = try cursor.readUInt32LE() // header CRC
            // The vint is attacker-controlled: converting 2^63+ straight to
            // Int traps, so clamp to a sane header ceiling first.
            let headerValue = try readVInt(&cursor)
            guard headerValue <= UInt64(1 << 30) else { break }
            let headerSize = Int(headerValue)
            // The body starts after the CRC *and* the size vint itself, whose
            // length varies (1-8 bytes) — assuming a 1-byte vint shifted every
            // RAR5 header by one byte and yielded zero entries.
            let vintLength = cursor.offset - 4
            guard headerSize > 0,
                  let headerStart = ArchiveMath.offset(
                    position, adding: UInt64(4 + vintLength), atMost: fileSize
                  ),
                  ArchiveMath.offset(headerStart, adding: UInt64(headerSize), atMost: fileSize) != nil
            else { break }
            try handle.seek(toOffset: headerStart)
            guard let header = try handle.read(upToCount: headerSize), header.count == headerSize else { break }
            var hc = ByteCursor(header)
            let type = try readVInt(&hc)
            let flags = try readVInt(&hc)
            var dataSize: UInt64 = 0
            if flags & 0x01 != 0 { _ = try readVInt(&hc) } // extra area
            if flags & 0x02 != 0 { dataSize = try readVInt(&hc) }

            switch type {
            case 2: // file
                let fileFlags = try readVInt(&hc)
                let unpacked = try readVInt(&hc)
                _ = try readVInt(&hc) // attributes
                var mtime: Date?
                if fileFlags & 0x02 != 0 {
                    let seconds = try hc.readUInt32LE()
                    mtime = Date(timeIntervalSince1970: TimeInterval(seconds))
                }
                var crc: UInt32?
                if fileFlags & 0x04 != 0 { crc = try hc.readUInt32LE() }
                let compression = try readVInt(&hc)
                _ = try readVInt(&hc) // host OS
                let nameLengthValue = try readVInt(&hc)
                guard nameLengthValue <= UInt64(1 << 20) else { break }
                let nameLength = Int(nameLengthValue)
                let nameData = try hc.readBytes(nameLength)
                let name = String(decoding: nameData, as: UTF8.self)
                let isDirectory = fileFlags & 0x01 != 0
                let method = Int((compression >> 7) & 0x07)
                let encrypted = isEncryptedArchive
                if encrypted { isEncrypted = true }
                let dataOffset = headerStart + UInt64(headerSize)
                let entry = ArchiveEntry(
                    index: index,
                    path: name,
                    isDirectory: isDirectory,
                    uncompressedSize: ArchiveMath.clampedInt64(unpacked),
                    compressedSize: ArchiveMath.clampedInt64(dataSize),
                    modificationDate: mtime,
                    crc32: crc,
                    isEncrypted: encrypted
                )
                if PathSanitizer.sanitize(name) != nil {
                    items.append(Item(
                        entry: entry,
                        dataOffset: dataOffset,
                        dataSize: dataSize,
                        method: method,
                        encrypted: encrypted
                    ))
                    index += 1
                }
                guard let next = ArchiveMath.offset(dataOffset, adding: dataSize, atMost: fileSize) else {
                    break
                }
                position = next
            case 4: // archive encryption header
                isEncrypted = true
                isEncryptedArchive = true
                position = headerStart + UInt64(headerSize)
            case 5: // end of archive
                return
            default:
                guard let afterHeader = ArchiveMath.offset(headerStart, adding: UInt64(headerSize), atMost: fileSize),
                      let next = ArchiveMath.offset(afterHeader, adding: dataSize, atMost: fileSize) else {
                    return
                }
                position = next
            }
        }
    }

    private var isEncryptedArchive = false

    // MARK: - RAR 4

    private func parseRAR4(handle: FileHandle) throws {
        var position: UInt64 = 7
        var index = 0
        while position < fileSize, fileSize - position > 7 {
            try handle.seek(toOffset: position)
            guard let raw = try handle.read(upToCount: 11), raw.count >= 7 else { break }
            var cursor = ByteCursor(raw)
            _ = try cursor.readUInt16LE() // CRC
            let type = try cursor.readByte()
            let flags = try cursor.readUInt16LE()
            let headerSize = Int(try cursor.readUInt16LE())
            var addSize: UInt64 = 0
            if flags & 0x8000 != 0 {
                addSize = UInt64(try cursor.readUInt32LE())
            }
            guard headerSize >= 7,
                  let headerEnd = ArchiveMath.offset(position, adding: UInt64(headerSize), atMost: fileSize)
            else { break }
            if type == 0x74 {
                try handle.seek(toOffset: position)
                guard let header = try handle.read(upToCount: headerSize), header.count == headerSize else { break }
                var hc = ByteCursor(header, offset: 7)
                var packSize = UInt64(try hc.readUInt32LE())
                var unpackSize = UInt64(try hc.readUInt32LE())
                let hostOS = try hc.readByte() // 0 DOS, 1 OS/2, 2 Windows, 3 Unix, 4 macOS
                let crc = try hc.readUInt32LE()
                let dosTime = try hc.readUInt32LE()
                _ = try hc.readByte() // version
                let method = Int(try hc.readByte())
                let nameSize = Int(try hc.readUInt16LE())
                _ = try hc.readUInt32LE() // attributes
                // LHD_LARGE (0x0100) carries BOTH high words; 0x0200 is the
                // separate LHD_UNICODE name flag, not a size field.
                if flags & 0x0100 != 0 {
                    packSize |= UInt64(try hc.readUInt32LE()) << 32
                    unpackSize |= UInt64(try hc.readUInt32LE()) << 32
                }
                let nameData = try hc.readBytes(min(nameSize, hc.remaining))
                // Legacy code-page names go with the host OS: WinRAR stored
                // the ANSI name on Windows (GBK on Chinese systems) while
                // Unix/macOS hosts wrote UTF-8.
                let name = Self.decodedName(
                    from: nameData,
                    unicode: flags & 0x0200 != 0,
                    preferLegacyCodePage: hostOS != 3 && hostOS != 4
                )
                // unrar decides with LHD_DIRECTORY (flags & 0x00E0 == 0x00E0);
                // the trailing separator is only a cosmetic convention, so a
                // directory entry without it must not become a 0-byte file.
                let isDirectory = (flags & 0x00E0) == 0x00E0
                    || name.hasSuffix("\\") || name.hasSuffix("/")
                let encrypted = (flags & 0x0004) != 0
                if encrypted { isEncrypted = true }
                let date = Date.fromDOSTime(
                    date: UInt16(truncatingIfNeeded: dosTime >> 16),
                    time: UInt16(truncatingIfNeeded: dosTime & 0xFFFF)
                )
                let entry = ArchiveEntry(
                    index: index,
                    path: name.replacingOccurrences(of: "\\", with: "/"),
                    isDirectory: isDirectory,
                    uncompressedSize: ArchiveMath.clampedInt64(unpackSize),
                    compressedSize: ArchiveMath.clampedInt64(packSize),
                    modificationDate: date,
                    crc32: crc,
                    isEncrypted: encrypted
                )
                if PathSanitizer.sanitize(name) != nil {
                    items.append(Item(
                        entry: entry,
                        dataOffset: headerEnd,
                        dataSize: packSize,
                        method: method & 0x07,
                        encrypted: encrypted
                    ))
                    index += 1
                }
                guard let next = ArchiveMath.offset(headerEnd, adding: packSize, atMost: fileSize) else {
                    return
                }
                position = next
            } else if type == 0x7B { // end of archive
                return
            } else if addSize > 0 {
                guard let next = ArchiveMath.offset(position, adding: addSize, atMost: fileSize) else {
                    return
                }
                position = next
            } else {
                position = headerEnd
            }
        }
    }

    // MARK: - Extraction

    func extract(
        _ targets: [ArchiveEntry],
        to destination: URL,
        options: ExtractOptions,
        control: ExtractionControl,
        progress: @escaping (ExtractProgress) -> Void
    ) throws -> EngineReport {
        // Any compressed (method 0x31-0x35) or encrypted entry needs the
        // vendored UnRAR backend; store-only archives keep the direct copy
        // path below, which stays dependency-free.
        let needsUnrar = targets.contains { entry in
            guard entry.index < items.count else { return false }
            let item = items[entry.index]
            return !entry.isDirectory && (item.method != 0 || item.encrypted)
        }
        if needsUnrar {
            return try extractViaUnrar(
                targets, to: destination, options: options,
                control: control, progress: progress
            )
        }

        let writer = ExtractionWriter(
            destination: destination,
            options: options,
            entries: targets,
            control: control,
            onProgress: progress
        )
        var report = EngineReport()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        for entry in targets {
            try control.checkCancellation()
            guard entry.index < items.count else { continue }
            let item = items[entry.index]
            if entry.isDirectory {
                try writer.createDirectory(for: entry)
                continue
            }
            guard let sink = try openSinkSkippingFailures(for: entry, writer: writer, report: &report) else {
                continue
            }
            do {
                if item.encrypted {
                    throw ArchiveError.passwordRequired
                }
                guard item.method == 0 else {
                    throw ArchiveError.unsupportedFeature(L10n.tr("RAR 压缩数据（当前仅支持未压缩条目）"))
                }
                guard ArchiveMath.offset(item.dataOffset, adding: item.dataSize, atMost: fileSize) != nil else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 数据越界", entry.path))
                }
                try handle.seek(toOffset: item.dataOffset)
                var remaining = item.dataSize
                while remaining > 0 {
                    try control.checkCancellation()
                    guard let chunk = try handle.read(upToCount: Int(min(remaining, 512 * 1024))), !chunk.isEmpty else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 数据不完整", entry.path))
                    }
                    try sink.write(chunk)
                    remaining -= UInt64(chunk.count)
                }
                try sink.finish(expectingCRC: item.entry.crc32)
            } catch {
                sink.abort()
                guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                    throw error
                }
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

    /// Whole-archive delegation: UnRAR unpacks everything into a staging
    /// directory, then the requested entries are copied through the shared
    /// `ExtractionWriter` so overwrite policy, CRC checks and progress stay
    /// identical to the other formats.
    private func extractViaUnrar(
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
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneUnrar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        // 饱和求和：RAR5 的 unpack size 会被钳到 Int64.max，两个这样的条目
        // 裸相加就在进度条上 trap（`ArchiveMath.total` 就是为这个准备的）。
        let totalBytes = max(1, targets.filter { !$0.isDirectory }.totalUncompressedSize)
        let password = options.password

        do {
            try UnrarBridge.extractAll(
                archivePath: url.path,
                destDir: staging.path,
                password: password,
                callbacks: .init(
                    onProgress: { processed, _ in
                        progress(ExtractProgress(
                            completedBytes: Int64(min(processed, UInt64(totalBytes))),
                            totalBytes: totalBytes,
                            completedEntries: 0,
                            totalEntries: targets.count,
                            currentEntry: nil
                        ))
                        do {
                            try control.checkCancellation()
                            return true
                        } catch {
                            return false // aborts the UnRAR pass
                        }
                    },
                    onPassword: { password }
                )
            )
        } catch let error as ArchiveError {
            // A CRC failure on an encrypted archive with a password supplied
            // is how UnRAR reports a wrong key — RAR5 has no distinct code.
            if case .corruptArchive = error, options.password != nil, isEncrypted {
                throw ArchiveError.wrongPassword
            }
            // A whole-archive failure leaves nothing staged; report it once so
            // the upper layer surfaces the real reason (password, corruption…).
            if error.abortsExtraction {
                throw error
            }
            // 单条目出错时 UnRAR 会中断整趟，但 staging 里已经解出的好文件
            // 是完好的。以前这里把所有 targets 一律标失败、`defer` 又把 staging
            // 删掉——「一个条目坏，整包全丢」，和「单条目失败不毁整包」的
            // 定案正好相反。现在只记原因，落到下面的对账：在的一一落盘，
            // 缺的那个单独报「解压结果缺少 …」。
            if report.firstFailure == nil { report.firstFailure = error }
            report.warnings.append(error.localizedDescription)
        }

        let staged = try Self.indexStagedTree(at: staging)
        // UnRAR leaves legacy-name files on disk in their original code-page
        // bytes (read back by Foundation as Latin-1 scalars) or mapped into
        // the 0xE000 private area. Restore every candidate so staged files
        // match the entries we decoded ourselves.
        var stagedAndRestored = staged
        for (key, url) in staged {
            for restored in Self.reverseMappedNameCandidates(key) where stagedAndRestored[restored] == nil {
                stagedAndRestored[restored] = url
            }
        }
        let lookup = stagedAndRestored
        for entry in targets {
            try control.checkCancellation()
            if entry.isDirectory {
                try writer.createDirectory(for: entry)
                continue
            }
            guard let source = lookup[entry.path] ?? Self.matchIgnoringCase(lookup, entry.path) else {
                report.noteFailure(
                    ArchiveError.corruptArchive(reason: L10n.tr("解压结果缺少 %@", entry.path)),
                    entry: entry
                )
                writer.addSkipped(entry)
                continue
            }
            guard let sink = try openSinkSkippingFailures(for: entry, writer: writer, report: &report) else {
                continue
            }
            do {
                let handle = try FileHandle(forReadingFrom: source)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 512 * 1024), !chunk.isEmpty {
                    try sink.write(chunk)
                }
                try sink.finish(expectingCRC: entry.crc32)
            } catch {
                sink.abort()
                guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                    throw error
                }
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

    /// Flattens a staging directory into relative path → file URL.
    private static func indexStagedTree(at root: URL) throws -> [String: URL] {
        var map: [String: URL] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return map }
        let base = root.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let relative = url.standardizedFileURL.path.dropFirst(base.count)
            map[String(relative)] = url
        }
        return map
    }

    /// UnRAR may transcode legacy RAR4 names; fall back to a case-insensitive
    /// match (and basename-only as the last resort) so entries still land.
    private static func matchIgnoringCase(_ map: [String: URL], _ path: String) -> URL? {
        let lower = path.lowercased()
        if let exact = map.first(where: { $0.key.lowercased() == lower }) {
            return exact.value
        }
        let base = (path as NSString).lastPathComponent.lowercased()
        return map.first(where: { ($0.key as NSString).lastPathComponent.lowercased() == base })?.value
    }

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

    func data(for entry: ArchiveEntry, password: String?) throws -> Data {
        guard entry.index < items.count else { throw ArchiveError.entryNotFound(entry.path) }
        let item = items[entry.index]
        if item.method == 0 && !item.encrypted {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: item.dataOffset)
            return try handle.read(upToCount: Int(min(item.dataSize, 512 * 1024 * 1024))) ?? Data()
        }
        // Compressed or encrypted: hand the single entry to UnRAR and read the
        // staged result. Solid archives may need preceding data, which a
        // skip-based single pass cannot reconstruct — surface that as
        // unsupported instead of returning garbage.
        //
        // Matching goes by (unpacked size, CRC32, occurrence) rather than the
        // name: legacy RAR4 names live in code pages (GBK and friends) that
        // UnRAR cannot reproduce exactly, while size + CRC stay byte-exact.
        let occurrence = items.filter {
            !$0.entry.isDirectory &&
            $0.entry.uncompressedSize == entry.uncompressedSize &&
            $0.entry.crc32 == entry.crc32
        }
        .firstIndex { $0.entry.index == entry.index } ?? 0

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneUnrarOne-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            let fileURL = try UnrarBridge.extractSingleById(
                archivePath: url.path,
                destDir: staging.path,
                unpackedSize: UInt64(max(0, entry.uncompressedSize)),
                fileCRC: entry.crc32 ?? 0,
                occurrence: occurrence,
                password: password
            )
            return try Data(contentsOf: fileURL)
        } catch let error as ArchiveError where !error.abortsExtraction {
            let detail = error.errorDescription ?? String(describing: error)
            throw ArchiveError.unsupportedFeature(L10n.tr("该条目暂不支持直接预览（%@）", detail))
        }
    }

    // MARK: - Helpers

    /// Legacy ANSI code page used by RAR4 names on Chinese Windows systems.
    /// GB2312 / GBK are subsets, so GB18030 covers all of them.
    private static let gb18030 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )

    /// RAR4 stores the file name as the MBCS name; with the LHD_UNICODE flag
    /// (0x0200) a packed UTF-16 variant follows the terminating NUL and wins
    /// when present (port of unrar's `EncodeFileName::Decode`).
    /// `preferLegacyCodePage` mirrors the host OS byte: Windows hosts stored
    /// ANSI names (GBK on Chinese systems), Unix/macOS hosts stored UTF-8.
    static func decodedName(
        from nameData: Data,
        unicode: Bool,
        preferLegacyCodePage: Bool = false
    ) -> String {
        let bytes = [UInt8](nameData)
        let mbcs = Self.decodeLegacyName(Array(bytes.prefix(while: { $0 != 0 })), preferLegacy: preferLegacyCodePage)
        guard unicode else { return mbcs }
        guard let nul = bytes.firstIndex(of: 0) else { return mbcs }
        let enc = Array(bytes[bytes.index(after: nul)...])
        guard let decoded = decodeUnicodeName(name: Array(bytes[..<nul]), enc: enc),
              !decoded.isEmpty else {
            return mbcs
        }
        return decoded
    }

    /// RAR4 non-Unicode names. UTF-8 and GBK are ambiguous here — GBK byte
    /// pairs (lead 0xC2–0xDF + trail 0x80–0xBF) happen to form *valid* UTF-8
    /// that decodes to phonetic garbage like "˵÷", so blind UTF-8 decoding
    /// mangled every GBK-era Chinese archive. Disambiguation:
    /// - Windows/macOS OS byte → legacy code page (GB18030) first;
    /// - otherwise UTF-8 first, unless the decode is clearly GBK-as-UTF-8
    ///   mojibake (non-CJK scalars in the U+00A0–U+04FF corridor) and the
    ///   bytes also decode as GB18030.
    static func decodeLegacyName(_ bytes: [UInt8], preferLegacy: Bool = false) -> String {
        guard bytes.contains(where: { $0 >= 0x80 }) else {
            return String(decoding: bytes, as: UTF8.self)
        }
        let gb = String(bytes: bytes, encoding: gb18030)
        if preferLegacy {
            return gb ?? String(decoding: bytes, as: UTF8.self)
        }
        if let utf8 = String(bytes: bytes, encoding: .utf8) {
            let scalars = Array(utf8.unicodeScalars)
            let hasCJK = scalars.contains {
                (0x4E00...0x9FFF).contains($0.value) || (0x3000...0x303F).contains($0.value)
                    || (0xFF00...0xFFEF).contains($0.value)
            }
            let hasCorridorGarbage = scalars.contains { (0xA0...0x4FF).contains($0.value) }
            if hasCJK || !hasCorridorGarbage || gb == nil {
                return utf8
            }
        }
        return gb ?? String(decoding: bytes, as: UTF8.self)
    }

    /// Reverses the ways vendored UnRAR mangles legacy names on iOS, in the
    /// order the manglings occur:
    /// 1. CharToWideMap: inconvertible bytes stay in unrar as `0xE000 + byte`
    ///    after a `0xFFFE` marker; WideToCharMap usually restores them before
    ///    they reach the filesystem, but handle the raw form just in case.
    /// 2. GBK bytes on disk: APFS stores the original GBK bytes, and
    ///    Foundation reads non-UTF-8 paths with an ISO-Latin-1 fallback —
    ///    every byte becomes the scalar of the same value. Recovering the
    ///    bytes is then a simple truncation to 8 bits.
    /// 3. UtfToWide false-positive: GBK pairs that form valid UTF-8 arrive as
    ///    bogus scalars; re-encoding as UTF-8 recovers the byte stream.
    /// Every candidate is decoded through GB18030 for matching against the
    /// archive's own entry names. Returned as *extra* lookup aliases, so a
    /// bogus recovery of an already-correct name is harmless.
    static func reverseMappedNameCandidates(_ key: String) -> [String] {
        var puaBytes: [UInt8] = []
        var sawPUA = false
        for scalar in key.unicodeScalars {
            switch scalar.value {
            case 0xFFFE:                       // MappedStringMark
                sawPUA = true
            case 0xE000...0xE0FF:              // MapAreaStart + original byte
                puaBytes.append(UInt8(scalar.value - 0xE000))
                sawPUA = true
            default:
                puaBytes.append(contentsOf: Array(String(scalar).utf8))
            }
        }
        if sawPUA {
            return [String(bytes: puaBytes, encoding: gb18030)
                ?? String(decoding: puaBytes, as: UTF8.self)]
        }

        var candidates: [String] = []
        // The filesystem round-trip can hand back decomposed forms
        // ("Ë" as E + U+0308); compose first so byte-identity holds again.
        let composed = key.precomposedStringWithCanonicalMapping
        let scalars = Array(composed.unicodeScalars)
        // Latin-1 byte-identity recovery (the common case for GBK names).
        if scalars.allSatisfy({ $0.value <= 0xFF }),
           scalars.contains(where: { $0.value >= 0x80 }) {
            let bytes = scalars.map { UInt8($0.value) }
            if let decoded = String(bytes: bytes, encoding: gb18030) {
                candidates.append(decoded)
            }
        }
        // UTF-8 re-encoding recovery (valid-pair GBK mojibake).
        let raw = Array(composed.utf8)
        if raw.contains(where: { $0 >= 0x80 }),
           let decoded = String(bytes: raw, encoding: gb18030) {
            candidates.append(decoded)
        }
        return candidates
    }

    /// Test seam (`reverseMappedNameCandidates`).
    static func reverseMappedNameForTesting(_ key: String) -> [String] {
        reverseMappedNameCandidates(key)
    }

    /// Unpacks RAR4's byte-oriented Unicode name encoding into UTF-16 units.
    private static func decodeUnicodeName(name: [UInt8], enc: [UInt8]) -> String? {
        guard !enc.isEmpty else { return nil }
        var units: [UInt16] = []
        var position = 0
        let highByte = UInt16(enc[position])
        position += 1
        var flags: UInt8 = 0
        var flagBits = 0
        while position < enc.count {
            if flagBits == 0 {
                flags = enc[position]
                position += 1
                flagBits = 8
            }
            switch flags >> 6 {
            case 0:
                guard position < enc.count else { break }
                units.append(UInt16(enc[position]))
                position += 1
            case 1:
                guard position < enc.count else { break }
                units.append(UInt16(enc[position]) + (highByte << 8))
                position += 1
            case 2:
                guard position + 1 < enc.count else { break }
                units.append(UInt16(enc[position]) | (UInt16(enc[position + 1]) << 8))
                position += 2
            default:
                guard position < enc.count else { break }
                var length = Int(enc[position])
                position += 1
                if length & 0x80 != 0 {
                    guard position < enc.count else { break }
                    let correction = UInt16(enc[position])
                    position += 1
                    length = (length & 0x7f) + 2
                    for _ in 0..<length where units.count < name.count {
                        let base = UInt16(name[units.count]) + correction
                        units.append((base & 0xff) + (highByte << 8))
                    }
                } else {
                    length += 2
                    for _ in 0..<length where units.count < name.count {
                        units.append(UInt16(name[units.count]))
                    }
                }
            }
            flags <<= 2
            flagBits -= 2
        }
        return units.isEmpty ? nil : String(decoding: units, as: UTF16.self)
    }

    /// RAR5 vint: little endian base-128.
    private func readVInt(_ cursor: inout ByteCursor) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = try cursor.readByte()
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
            if shift > 63 { throw ArchiveError.corruptArchive(reason: L10n.tr("RAR 变长整数溢出")) }
        }
        return result
    }
}
