import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// A single-stream container (gzip, xz, bzip2 …): one compressed payload that
/// either hides a TAR archive or a single document.
///
/// Every one of these formats has the same shape — decompress once to a temp
/// file, then hand the payload to `TarEngine` when it looks like TAR. Keeping
/// that flow in one place means a new container only has to implement the
/// decoder, not the archive plumbing.
protocol PayloadDecoder {
    /// Format reported when the payload is a TAR archive.
    var tarFormat: ArchiveFormat { get }
    /// Format reported when the payload is a single document.
    var singleFormat: ArchiveFormat { get }
    /// Name and timestamp for the single-document case.
    func singleEntry(for url: URL) throws -> (name: String, date: Date?)
    /// Writes the decoded payload of `url` to `destination`.
    func decode(url: URL, to destination: URL) throws
}

final class PayloadEngine: ArchiveEngine {

    let format: ArchiveFormat
    private(set) var entries: [ArchiveEntry] = []
    let isEncrypted = false

    private let tempFile: URL
    private let inner: ArchiveEngine?

    init(url: URL, decoder: PayloadDecoder) throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVanePayload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let payloadURL = temp.appendingPathComponent("payload")
        self.tempFile = payloadURL

        // 单流格式（gz/bz2/xz/zst/lz4）在打开阶段就要整包解到 tmp。这里没有
        // 逐条目的大小上限可用（一个 5 GB 的 tar.gz 是合法输入），能守的是
        // 磁盘：先确认有空间，写爆时的 io 错误由下面的 cleanup 兜住。
        do {
            try PayloadEngine.requireFreeSpace(at: temp)
            try decoder.decode(url: url, to: payloadURL)

            let payloadSize = (try? FileManager.default.attributesOfItem(
                atPath: payloadURL.path
            )[.size] as? NSNumber)?.int64Value ?? 0
            guard payloadSize > 0 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("解压后的内容为空"))
            }

            if PayloadEngine.looksLikeTar(payloadURL),
               let tar = try? TarEngine(url: payloadURL, format: decoder.tarFormat) {
                format = decoder.tarFormat
                inner = tar
                entries = tar.entries
            } else {
                let single = try decoder.singleEntry(for: url)
                let archiveSize = (try? FileManager.default.attributesOfItem(
                    atPath: url.path
                )[.size] as? NSNumber)?.int64Value ?? payloadSize
                format = decoder.singleFormat
                inner = nil
                entries = [
                    ArchiveEntry(
                        index: 0,
                        path: single.name,
                        isDirectory: false,
                        uncompressedSize: payloadSize,
                        compressedSize: archiveSize,
                        modificationDate: single.date
                    )
                ]
            }
        } catch {
            // `init` 抛错时对象没构造完，`deinit` 不会执行——临时目录会永久
            // 留在 tmp 里（巨型 payload 能占满磁盘）。必须在这里自己收。
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// 展开单流容器的余量下限：低于这个值就没有继续解的意义（解到一半写爆
    /// 磁盘比直接报错更糟）。
    private static func requireFreeSpace(at url: URL) throws {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return }
        guard available < 64 << 20 else { return }
        throw ArchiveError.io(L10n.tr("可用空间不足，无法展开该文件"))
    }

    deinit {
        try? FileManager.default.removeItem(at: tempFile.deletingLastPathComponent())
    }

    /// "ustar" lives at offset 257 of a POSIX TAR header; probing it is the only
    /// reliable way to tell a TAR from a plain document with the same prefix.
    private static func looksLikeTar(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 512), head.count >= 262 else { return false }
        return head.subdata(in: 257..<262) == Data([0x75, 0x73, 0x74, 0x61, 0x72])
    }

    // MARK: - ArchiveEngine

    func extract(
        _ targets: [ArchiveEntry],
        to destination: URL,
        options: ExtractOptions,
        control: ExtractionControl,
        progress: @escaping (ExtractProgress) -> Void
    ) throws -> EngineReport {
        if let inner {
            return try inner.extract(targets, to: destination, options: options, control: control, progress: progress)
        }
        let writer = ExtractionWriter(
            destination: destination,
            options: options,
            entries: targets,
            control: control,
            onProgress: progress
        )
        var report = EngineReport()
        let handle = try FileHandle(forReadingFrom: tempFile)
        defer { try? handle.close() }
        for entry in targets {
            try control.checkCancellation()
            guard let sink = try writer.openSink(for: entry) else {
                report.skippedEntries += 1
                continue
            }
            do {
                try handle.seek(toOffset: 0)
                while let chunk = try handle.read(upToCount: 512 * 1024), !chunk.isEmpty {
                    try control.checkCancellation()
                    try sink.write(chunk)
                }
                try sink.finish(expectingCRC: nil)
            } catch {
                sink.abort()
                throw error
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
        if let inner { return try inner.data(for: entry, password: password) }
        return try Data(contentsOf: tempFile)
    }
}
