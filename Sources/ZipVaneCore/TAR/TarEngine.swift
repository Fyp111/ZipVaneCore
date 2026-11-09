import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// TAR reader covering ustar, GNU (long name / long link) and PAX extended
/// headers. TAR has no compression of its own, so this engine is also used
/// after gzip/bzip2/xz unwrapping.
///
/// Two rules keep hostile headers harmless:
///   * every size read from a header is clamped to the bytes that actually
///     follow it, so a claimed 8 EB entry cannot overflow `size + 511` and
///     trap the process;
///   * links, fifos and device nodes are listed but never materialised — a
///     symlink is the one entry type that can redirect later writes outside
///     the destination, and iOS gains nothing from unpacking it.
final class TarEngine: ArchiveEngine {

    let format: ArchiveFormat
    private(set) var entries: [ArchiveEntry] = []
    let isEncrypted = false

    private let url: URL
    private let fileSize: UInt64
    private var records: [Record] = []

    struct Record {
        enum Kind {
            case file
            case directory
            case symbolicLink
            case hardLink
            case special   // fifo, character/block device, GNU sparse
        }

        let name: String
        /// Bytes that really exist behind this header (clamped to the file).
        let size: UInt64
        let dataOffset: UInt64
        let kind: Kind
        let linkTarget: String?
        let modDate: Date?
        /// The header claimed more data than the file holds.
        let isTruncated: Bool
    }

    init(url: URL, format: ArchiveFormat = .tar) throws {
        self.url = url
        self.format = format
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.fileSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize >= 512 else { throw ArchiveError.corruptArchive(reason: L10n.tr("TAR 文件太小")) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try parse(handle: handle)
    }

    private func parse(handle: FileHandle) throws {
        var offset: UInt64 = 0
        var pendingLongName: String?
        var pendingLongLink: String?
        var pendingPAX: [String: String] = [:]
        var parsed: [Record] = []

        while offset + 512 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let block = try handle.read(upToCount: 512), block.count == 512 else { break }
            if block.allSatisfy({ $0 == 0 }) { break }

            // A 512-byte block is only a TAR header when its checksum agrees.
            // Without this guard any file (or a gzip'd text file) would decode
            // into a long list of nonsense entries.
            let storedChecksum = TarEngine.parseNumber(block.subdata(in: 148..<156))
            guard let storedChecksum, Int(storedChecksum) == TarEngine.checksum(block) else {
                if offset == 0 {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("不是有效的 TAR 文件"))
                }
                break
            }

            var cursor = ByteCursor(block)
            let rawName = try readString(&cursor, length: 100)
            _ = try cursor.readBytes(8) // mode
            _ = try cursor.readBytes(8) // uid
            _ = try cursor.readBytes(8) // gid
            let sizeField = try cursor.readBytes(12)
            let mtimeField = try cursor.readBytes(12)
            _ = try cursor.readBytes(8) // checksum
            let type = try cursor.readByte()
            let rawLink = try readString(&cursor, length: 100)
            let magic = (try? cursor.readBytes(6)) ?? Data()
            _ = try cursor.readBytes(2) // version
            _ = try cursor.readBytes(32) // uname
            _ = try cursor.readBytes(32) // gname
            _ = try cursor.readBytes(8) // dev major
            _ = try cursor.readBytes(8) // dev minor
            let prefix = (try? readString(&cursor, length: 155)) ?? ""

            let declaredSize = TarEngine.parseNumber(sizeField) ?? 0
            let mtime = TarEngine.parseNumber(mtimeField).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            let isGNU = magic.starts(with: [0x75, 0x73, 0x74, 0x61, 0x72])
            var name = rawName
            if isGNU, !prefix.isEmpty { name = prefix + "/" + rawName }

            let dataOffset = offset + 512
            let available = fileSize >= dataOffset ? fileSize - dataOffset : 0

            switch type {
            case UInt8(ascii: "L"): // GNU long name
                pendingLongName = try readPayload(handle: handle, offset: dataOffset, size: declaredSize)
                    .flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                offset = TarEngine.advance(dataOffset: dataOffset, size: declaredSize, available: available, fileSize: fileSize)
                continue
            case UInt8(ascii: "K"):
                pendingLongLink = try readPayload(handle: handle, offset: dataOffset, size: declaredSize)
                    .flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                offset = TarEngine.advance(dataOffset: dataOffset, size: declaredSize, available: available, fileSize: fileSize)
                continue
            case UInt8(ascii: "x"), UInt8(ascii: "X"):
                if let payload = try readPayload(handle: handle, offset: dataOffset, size: declaredSize) {
                    pendingPAX.merge(TarEngine.parsePAX(payload)) { _, new in new }
                }
                offset = TarEngine.advance(dataOffset: dataOffset, size: declaredSize, available: available, fileSize: fileSize)
                continue
            case UInt8(ascii: "g"): // global PAX header
                offset = TarEngine.advance(dataOffset: dataOffset, size: declaredSize, available: available, fileSize: fileSize)
                continue
            default:
                break
            }

            let resolvedName = pendingLongName ?? pendingPAX["path"] ?? name
            let linkTarget = pendingLongLink ?? pendingPAX["linkpath"] ?? rawLink
            let paxSize = pendingPAX["size"].flatMap { UInt64($0) }
            let claimedSize = paxSize ?? declaredSize

            let kind = TarEngine.kind(for: type, name: resolvedName)
            // Links and special nodes carry no payload: whatever the size field
            // says, there is nothing to read and nothing to write.
            let wantsPayload = kind == .file
            let wantedSize = wantsPayload ? claimedSize : 0
            let storedSize = min(wantedSize, available)

            let date = pendingPAX["mtime"]
                .flatMap { Double($0) }
                .map { Date(timeIntervalSince1970: $0) } ?? mtime
            let record = Record(
                name: resolvedName.hasSuffix("/") ? String(resolvedName.dropLast()) : resolvedName,
                size: storedSize,
                dataOffset: dataOffset,
                kind: kind,
                linkTarget: kind == .symbolicLink || kind == .hardLink ? linkTarget : nil,
                modDate: date,
                isTruncated: wantsPayload && claimedSize > available
            )
            if PathSanitizer.sanitize(record.name) != nil {
                parsed.append(record)
                guard parsed.count <= ArchiveMath.maxEntryCount else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("TAR 条目数量异常"))
                }
            }
            pendingLongName = nil
            pendingLongLink = nil
            pendingPAX.removeAll()

            offset = TarEngine.advance(
                dataOffset: dataOffset,
                size: claimedSize,
                available: available,
                fileSize: fileSize
            )
        }
        records = parsed
        entries = parsed.enumerated().map { index, record in
            ArchiveEntry(
                index: index,
                path: record.kind == .directory ? record.name + "/" : record.name,
                isDirectory: record.kind == .directory,
                uncompressedSize: ArchiveMath.clampedInt64(record.size),
                compressedSize: ArchiveMath.clampedInt64(record.size),
                modificationDate: record.modDate,
                linkTarget: record.linkTarget
            )
        }
    }

    /// Next header offset, without ever overflowing on a hostile size field.
    ///
    /// When the claimed size cannot fit in the remaining file the archive is
    /// truncated; the scan jumps to the end instead of trusting the value.
    private static func advance(
        dataOffset: UInt64,
        size: UInt64,
        available: UInt64,
        fileSize: UInt64
    ) -> UInt64 {
        guard size <= available else { return fileSize }
        let padded = (size + 511) / 512 * 512   // size <= available <= fileSize
        let (next, overflow) = dataOffset.addingReportingOverflow(padded)
        return overflow ? fileSize : min(next, fileSize)
    }

    private static func kind(for type: UInt8, name: String) -> Record.Kind {
        switch type {
        case 0, UInt8(ascii: "0"), UInt8(ascii: "7"):
            return name.hasSuffix("/") ? .directory : .file
        case UInt8(ascii: "5"):
            return .directory
        case UInt8(ascii: "2"):
            return .symbolicLink
        case UInt8(ascii: "1"):
            return .hardLink
        case UInt8(ascii: "3"), UInt8(ascii: "4"), UInt8(ascii: "6"), UInt8(ascii: "S"):
            return .special
        default:
            return name.hasSuffix("/") ? .directory : .file
        }
    }

    private func readString(_ cursor: inout ByteCursor, length: Int) throws -> String {
        let data = try cursor.readBytes(length)
        let bytes = data.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readPayload(handle: FileHandle, offset: UInt64, size: UInt64) throws -> Data? {
        guard size < 8 * 1024 * 1024, offset + size <= fileSize else { return nil }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: Int(size))
    }

    /// Header checksum: all 512 bytes summed, with the checksum field itself
    /// counted as eight spaces.
    static func checksum(_ block: Data) -> Int {
        var sum = 0
        for (index, byte) in block.enumerated() {
            sum += (index >= 148 && index < 156) ? 0x20 : Int(byte)
        }
        return sum
    }

    static func parseNumber(_ field: Data) -> UInt64? {
        guard let first = field.first else { return nil }
        if first & 0x80 != 0 { // GNU base-256
            var value: UInt64 = UInt64(first & 0x7F)
            for byte in field.dropFirst() {
                value = (value << 8) | UInt64(byte)
            }
            return value
        }
        let text = String(decoding: field.prefix { $0 != 0 && $0 != 0x20 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : UInt64(text, radix: 8)
    }

    static func parsePAX(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        // Straightforward scan: "<len> <key>=<value>\n"
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            var lengthEnd = index
            while lengthEnd < bytes.count, bytes[lengthEnd] != 0x20 { lengthEnd += 1 }
            guard lengthEnd < bytes.count,
                  let length = Int(String(decoding: bytes[index..<lengthEnd], as: UTF8.self)),
                  length > 0, index + length <= bytes.count else { break }
            // `length` 覆盖整条记录（含 "<len> " 前缀）。声明长度可以比前缀还
            // 短（畸形包写 `1 x\n`），此时 valueStart 会越过记录末尾——
            // 直接切片就是 `lowerBound > upperBound` 的 fatalError。
            let valueStart = lengthEnd + 1
            guard valueStart < index + length else { break }
            let record = bytes[valueStart..<(index + length)]
            if let text = String(bytes: record, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
                if let equals = trimmed.firstIndex(of: "=") {
                    let key = String(trimmed[trimmed.startIndex..<equals])
                    let value = String(trimmed[trimmed.index(after: equals)...])
                    result[key] = value
                }
            }
            index += length
        }
        return result
    }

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
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        for entry in targets {
            try control.checkCancellation()
            guard entry.index < records.count else { continue }
            let record = records[entry.index]

            if record.kind == .directory {
                try writer.createDirectory(for: entry)
                continue
            }
            if record.kind == .symbolicLink || record.kind == .special {
                report.warnings.append(L10n.tr("已跳过链接或特殊文件：%@", TextClamp.name(entry.path)))
                report.skippedEntries += 1
                writer.addSkipped(entry)
                continue
            }
            if record.isTruncated {
                report.warnings.append(L10n.tr("已跳过被截断的文件：%@", TextClamp.name(entry.path)))
                report.skippedEntries += 1
                writer.addSkipped(entry)
                continue
            }
            if record.kind == .hardLink {
                if try writer.copyHardLink(for: entry, target: record.linkTarget ?? "") {
                    continue
                }
                report.warnings.append(L10n.tr("已跳过硬链接（目标不存在）：%@", TextClamp.name(entry.path)))
                report.skippedEntries += 1
                writer.addSkipped(entry)
                continue
            }

            guard let sink = try writer.openSink(for: entry) else {
                report.skippedEntries += 1
                continue
            }
            do {
                try handle.seek(toOffset: record.dataOffset)
                var remaining = record.size
                while remaining > 0 {
                    try control.checkCancellation()
                    let want = Int(min(remaining, 512 * 1024))
                    guard let chunk = try handle.read(upToCount: want), !chunk.isEmpty else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 数据不完整", entry.path))
                    }
                    try sink.write(chunk)
                    remaining -= UInt64(chunk.count)
                }
                try sink.finish(expectingCRC: nil)
            } catch {
                sink.abort()
                // One unreadable entry must not throw away the rest of the
                // archive; only a cancellation or password failure stops here.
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

    func data(for entry: ArchiveEntry, password: String?) throws -> Data {
        guard entry.index < records.count else { throw ArchiveError.entryNotFound(entry.path) }
        let record = records[entry.index]
        guard record.kind == .file else {
            throw ArchiveError.unsupportedFeature(L10n.tr("链接或特殊文件无法预览"))
        }
        guard record.size <= ArchiveMath.maxInMemoryBytes else {
            throw ArchiveError.unsupportedFeature(L10n.tr("文件过大，无法一次性读取"))
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: record.dataOffset)
        return try handle.read(upToCount: Int(record.size)) ?? Data()
    }
}
