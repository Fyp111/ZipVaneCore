import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// 7-Zip container reader. Parsing follows the published 7z format: signature
/// header, (optionally LZMA-compressed) header, StreamsInfo and FilesInfo.
final class SevenZipEngine: ArchiveEngine {

    let format: ArchiveFormat = .sevenZip
    private(set) var entries: [ArchiveEntry] = []
    private(set) var isEncrypted = false

    private let url: URL
    private var streams = SevenZipStreams()
    private var folders: [SevenZipFolder] = []
    private var files: [SevenZipFileInfo] = []

    init(url: URL) throws {
        self.url = url
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ArchiveError.unreadable(error.localizedDescription)
        }
        defer { try? handle.close() }

        let size = try handle.seekToEnd()
        guard size >= 32 else { throw ArchiveError.corruptArchive(reason: L10n.tr("7z 文件太小")) }
        try handle.seek(toOffset: 0)
        guard let signature = try handle.read(upToCount: 32), signature.count == 32 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 头部读取失败"))
        }
        guard Array(signature.prefix(6)) == [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C] else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 标识不正确"))
        }
        var cursor = ByteCursor(signature, offset: 12)
        let nextOffset = try cursor.readUInt64LE()
        let nextSize = try cursor.readUInt64LE()
        guard nextSize > 0, nextSize < 256 * 1024 * 1024 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 目录尺寸异常"))
        }
        // 7z stores the header position as a 64-bit value; the additions below
        // used to trap on a crafted `nextOffset`.
        guard let headerStart = ArchiveMath.offset(32, adding: nextOffset, atMost: size),
              ArchiveMath.offset(headerStart, adding: nextSize, atMost: size) != nil else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 目录越界"))
        }
        try handle.seek(toOffset: headerStart)
        guard let headerData = try handle.read(upToCount: Int(nextSize)), headerData.count == Int(nextSize) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 目录读取不完整"))
        }

        if headerData.first == 0x17 {
            // Encoded header: a normal folder that decompresses to the real header.
            var headerCursor = ByteCursor(headerData, offset: 1)
            let encodedStreams = try SevenZipParser.parseStreamsInfo(&headerCursor)
            guard let folder = encodedStreams.folders.first else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z 编码头缺少数据块"))
            }
            let decoder = try SevenZipFolderDecoder(url: url)
            let decoded = try decoder.decodeToData(
                folder: folder,
                streams: encodedStreams,
                limit: 64 * 1024 * 1024
            )
            try absorb(header: decoded, decoder: decoder)
        } else if headerData.first == 0x01 {
            let decoder = try SevenZipFolderDecoder(url: url)
            try absorb(header: headerData, decoder: decoder)
        } else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 目录类型未知"))
        }

        buildEntries()
    }

    private func absorb(header data: Data, decoder: SevenZipFolderDecoder) throws {
        // Both a stored and a decoded header start with the kHeader marker; the
        // parser expects to sit right after it.
        let body = data.first == 0x01 ? data.dropFirst() : data
        let parsed = try SevenZipParser.parseHeader(Data(body))
        streams = parsed.streams ?? SevenZipStreams()
        folders = streams.folders
        files = parsed.files
        isEncrypted = folders.contains { folder in
            folder.coders.contains { $0.identifier == "06F10701" }
        }
    }

    private func buildEntries() {
        let substreams = streams.allSubstreams
        var streamCursor = 0
        for i in files.indices where !files[i].isEmptyStream {
            guard streamCursor < substreams.count else { break }
            let location = substreams[streamCursor]
            files[i].size = location.size
            files[i].folderIndex = location.folder
            files[i].offsetInFolder = location.offset
            if let crc = location.crc { files[i].crc = crc }
            streamCursor += 1
        }

        var result: [ArchiveEntry] = []
        for (index, file) in files.enumerated() {
            guard PathSanitizer.sanitize(file.name) != nil else { continue }
            let isDirectory = file.isDirectory
            result.append(ArchiveEntry(
                index: index,
                path: isDirectory ? file.name + "/" : file.name,
                isDirectory: isDirectory,
                uncompressedSize: ArchiveMath.clampedInt64(file.size),
                compressedSize: 0,
                modificationDate: file.modDate,
                crc32: file.crc,
                isEncrypted: isEncrypted
            ))
        }
        entries = result
    }

    // MARK: - Extraction

    func extract(
        _ targets: [ArchiveEntry],
        to destination: URL,
        options: ExtractOptions,
        control: ExtractionControl,
        progress: @escaping (ExtractProgress) -> Void
    ) throws -> EngineReport {
        if isEncrypted {
            throw ArchiveError.passwordRequired
        }
        let writer = ExtractionWriter(
            destination: destination,
            options: options,
            entries: targets,
            control: control,
            onProgress: progress
        )
        var report = EngineReport()
        let decoder = try SevenZipFolderDecoder(url: url)

        // Directories and empty files first.
        var folderGroups: [Int: [ArchiveEntry]] = [:]
        for entry in targets {
            try control.checkCancellation()
            guard entry.index < files.count else { continue }
            let file = files[entry.index]
            if entry.isDirectory {
                try writer.createDirectory(for: entry)
                continue
            }
            guard let folderIndex = file.folderIndex else {
                // Empty file inside the archive.
                do {
                    if let sink = try writer.openSink(for: entry) {
                        try sink.finish(expectingCRC: nil)
                    } else {
                        report.skippedEntries += 1
                    }
                } catch {
                    guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                        throw error
                    }
                    report.noteFailure(archiveError, entry: entry)
                    writer.addSkipped(entry)
                }
                continue
            }
            folderGroups[folderIndex, default: []].append(entry)
        }

        for folderIndex in folderGroups.keys.sorted() {
            guard folderIndex < folders.count else { continue }
            let group = (folderGroups[folderIndex] ?? []).sorted {
                files[$0.index].offsetInFolder < files[$1.index].offsetInFolder
            }
            var routerTargets: [FolderRouter.Target] = []
            var routedEntries: [ArchiveEntry] = []
            for entry in group {
                try control.checkCancellation()
                // A name this filesystem rejects must not abort the folder:
                // the router addresses sinks by absolute offset, so leaving one
                // out does not shift the others.
                let sink: EntrySink
                do {
                    guard let opened = try writer.openSink(for: entry) else {
                        report.skippedEntries += 1
                        continue
                    }
                    sink = opened
                } catch {
                    guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                        throw error
                    }
                    report.noteFailure(archiveError, entry: entry)
                    writer.addSkipped(entry)
                    continue
                }
                routedEntries.append(entry)
                routerTargets.append(FolderRouter.Target(
                    offset: files[entry.index].offsetInFolder,
                    size: files[entry.index].size,
                    // 头里写着每个文件的 CRC32；不传下去等于对截断/损坏的
                    // 固实流照收不误，半截文件被计入成功。
                    crc: files[entry.index].crc,
                    sink: sink
                ))
            }
            if routerTargets.isEmpty { continue }

            let router = FolderRouter(targets: routerTargets)
            do {
                try decoder.decode(folder: folders[folderIndex], streams: streams) { chunk in
                    try control.checkCancellation()
                    try router.write(chunk)
                }
                try router.finish()
            } catch {
                router.abort()
                guard let archiveError = error as? ArchiveError, !archiveError.abortsExtraction else {
                    throw error
                }
                // A solid folder is one unit: if its stream is corrupt the
                // files in it are gone, but other folders may still be fine.
                if report.firstFailure == nil { report.firstFailure = archiveError }
                report.warnings.append(archiveError.localizedDescription)
                for entry in routedEntries {
                    report.skippedEntries += 1
                    writer.addSkipped(entry)
                }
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
        guard !isEncrypted else { throw ArchiveError.passwordRequired }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVane7z-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var options = ExtractOptions()
        options.flatten = true
        options.overwrite = .overwrite
        _ = try extract(
            [entry],
            to: tempRoot,
            options: options,
            control: ExtractionControl(),
            progress: { _ in }
        )
        let file = tempRoot.appendingPathComponent(entry.name)
        return try Data(contentsOf: file)
    }
}

/// Splits one decoded folder into the requested substreams. Solid archives
/// decode the whole folder even when only one file is wanted, so bytes are
/// routed to the sinks whose ranges they overlap.
final class FolderRouter {
    struct Target {
        let offset: UInt64
        let size: UInt64
        let crc: UInt32?
        let sink: EntrySink
    }

    private let targets: [Target]
    private var position: UInt64 = 0

    init(targets: [Target]) {
        self.targets = targets
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let start = position
        let end = position + UInt64(data.count)
        for target in targets {
            // Header offsets are untrusted: saturate instead of trapping.
            let targetEnd = ArchiveMath.offset(target.offset, adding: target.size, atMost: UInt64.max) ?? UInt64.max
            let lower = max(start, target.offset)
            let upper = min(end, targetEnd)
            if lower < upper {
                let from = data.startIndex + Int(lower - start)
                let to = data.startIndex + Int(upper - start)
                try target.sink.write(data.subdata(in: from..<to))
            }
        }
        position = end
    }

    func finish() throws {
        for target in targets {
            try target.sink.finish(expectingCRC: target.crc)
        }
    }

    func abort() {
        for target in targets { target.sink.abort() }
    }
}
