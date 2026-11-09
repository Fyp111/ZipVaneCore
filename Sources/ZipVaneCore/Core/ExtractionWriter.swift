import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// Handles everything that happens after a decoder produced bytes: choosing the
/// final file name (overwrite / rename / skip), writing through a temp file,
/// verifying CRC, restoring timestamps and reporting progress.
final class ExtractionWriter {

    let destination: URL
    let options: ExtractOptions
    let control: ExtractionControl?
    private let onProgress: ((ExtractProgress) -> Void)?
    /// 顶层文件夹与目标同名时整体改道（见 `ExtractionLayout`）。
    private let layout: ExtractionLayout

    private var totalBytes: Int64
    private var completedBytes: Int64 = 0
    private var totalEntries: Int
    private var completedEntries = 0
    private var lastReport = Date.distantPast
    private(set) var skippedEntries = 0
    private(set) var warnings: [String] = []
    /// Bytes actually handed to the filesystem. `completedBytes` also counts
    /// skipped entries so the progress bar can advance past them; this is the
    /// number to report as "extracted", never the header's declared total.
    private(set) var actualBytesWritten: Int64 = 0
    /// Files that reached their final name. Directories and skipped entries do
    /// not count, so callers can tell "nothing worked" from "all empty files".
    private(set) var finishedFiles = 0
    /// 落到最终文件名的每一个文件（绝对路径）。解压还原到公共目录后，
    /// 「这次解压产生了什么」只能靠这份清单回答。
    private(set) var writtenURLs: [URL] = []

    init(
        destination: URL,
        options: ExtractOptions,
        entries: [ArchiveEntry],
        control: ExtractionControl?,
        onProgress: ((ExtractProgress) -> Void)?
    ) {
        self.destination = destination
        self.options = options
        self.control = control
        self.onProgress = onProgress
        self.layout = ExtractionLayout.make(
            entries: entries,
            destination: destination,
            options: options
        )
        self.totalBytes = entries.totalUncompressedSize
        self.totalEntries = entries.count
    }

    func report(currentEntry: String?, force: Bool = false) {
        guard let onProgress else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastReport) < 0.08 { return }
        lastReport = now
        onProgress(ExtractProgress(
            completedBytes: completedBytes,
            totalBytes: totalBytes,
            completedEntries: completedEntries,
            totalEntries: totalEntries,
            currentEntry: currentEntry
        ))
    }

    private func checkCancellation() throws {
        try control?.checkCancellation()
    }

    /// Creates a directory entry. Returns `false` when it was filtered out.
    @discardableResult
    func createDirectory(for entry: ArchiveEntry) throws -> Bool {
        try checkCancellation()
        guard let url = resolveURL(for: entry, isDirectory: true) else { return false }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        applyDate(entry.modificationDate, to: url)
        completedEntries += 1
        report(currentEntry: entry.name)
        return true
    }

    /// Opens an output sink. Returns `nil` when the entry is skipped by policy.
    func openSink(for entry: ArchiveEntry) throws -> EntrySink? {
        try checkCancellation()
        guard let target = resolveURL(for: entry, isDirectory: false) else {
            skippedEntries += 1
            completedEntries += 1
            completedBytes += entry.uncompressedSize
            report(currentEntry: entry.name, force: true)
            return nil
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try EntrySink(
            target: target,
            entry: entry,
            writer: self
        )
    }

    /// Resolves the destination URL, applying the overwrite policy. Returns
    /// `nil` when the file should be skipped.
    private func resolveURL(for entry: ArchiveEntry, isDirectory: Bool) -> URL? {
        let relative: String
        if options.flatten, !isDirectory {
            relative = entry.name
        } else {
            let trimmed = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            relative = layout.map(trimmed)
        }
        guard let safe = PathSanitizer.sanitize(relative) else {
            warnings.append("已跳过不安全路径：\(TextClamp.name(entry.path))")
            return nil
        }
        let candidate = destination.appendingPathComponent(safe)
        guard PathSanitizer.isContained(candidate, in: destination) else {
            warnings.append("已跳过越界路径：\(TextClamp.name(entry.path))")
            return nil
        }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: candidate.path) else { return candidate }

        // 目录条目永远沿用已有目录（合并），不改名也不跳过：
        // 改名会留下一个空壳目录，而文件随后又落进老目录，结构就散了。
        // 「跳过」更糟——整棵子树会被丢掉。只有「同名占位的是文件」时
        // 才需要另找名字。
        if isDirectory {
            return isDirectoryExists(at: candidate, fileManager: fileManager)
                ? candidate
                : uniqueURL(near: candidate, fileManager: fileManager)
        }

        switch options.overwrite {
        case .overwrite:
            return candidate
        case .skip:
            return nil
        case .rename:
            return uniqueURL(near: candidate, fileManager: fileManager)
        }
    }

    private func isDirectoryExists(at url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// 「a.jpg」→「a 2.jpg」…，与顶层文件夹改道用的是同一套命名规则。
    private func uniqueURL(near candidate: URL, fileManager: FileManager) -> URL {
        let directory = candidate.deletingLastPathComponent()
        let ext = candidate.pathExtension
        let base = candidate.deletingPathExtension().lastPathComponent
        var index = 2
        while index < 10_000 {
            let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            let next = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: next.path) { return next }
            index += 1
        }
        return candidate
    }

    private func applyDate(_ date: Date?, to url: URL) {
        guard let date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func finishEntry(_ sink: EntrySink, verified: Bool) throws {
        finishedFiles += 1
        writtenURLs.append(sink.targetURL)
        let written = sink.writtenBytes
        completedBytes += written
        completedEntries += 1
        if let date = sink.entry.modificationDate {
            applyDate(date, to: sink.targetURL)
        }
        if !verified, let expected = sink.entry.crc32, sink.crc != expected {
            warnings.append("校验失败：\(TextClamp.name(sink.entry.path))")
        }
        // 节流上报（0.08s）：上万条目的包逐条强制上报会让主线程被
        // 进度刷新淹没；完成态由 job 在结束时置 1，不依赖这里。
        report(currentEntry: sink.entry.name)
    }

    func addSkipped(_ entry: ArchiveEntry) {
        skippedEntries += 1
        completedEntries += 1
        completedBytes += entry.uncompressedSize
    }

    /// Materialises a TAR hard link by copying the file it points at.
    ///
    /// Hard links are stored as a second name for an entry that appears earlier
    /// in the archive, so at this point the target normally already exists in
    /// the destination. Returns `false` when it does not — the caller then
    /// reports the entry as skipped instead of silently creating an empty file.
    @discardableResult
    func copyHardLink(for entry: ArchiveEntry, target: String) throws -> Bool {
        guard let safe = PathSanitizer.sanitize(target) else { return false }
        let source = destination.appendingPathComponent(safe)
        guard PathSanitizer.isContained(source, in: destination),
              FileManager.default.fileExists(atPath: source.path) else { return false }
        guard let sink = try openSink(for: entry) else { return true }
        do {
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try sink.write(chunk)
            }
            try sink.finish(expectingCRC: nil)
            return true
        } catch {
            sink.abort()
            throw error
        }
    }

    /// Used by solid archives where one decode feeds several entries: progress
    /// only advances with the bytes actually materialised for `entry`.
    func addProgress(bytes: Int64) {
        completedBytes += bytes
        actualBytesWritten += bytes
        report(currentEntry: nil)
    }
}

/// One output file. Writes into `<name>.zipvane-part` and only renames on
/// success, so a cancelled extraction never leaves half-written files behind.
final class EntrySink {
    let entry: ArchiveEntry
    let targetURL: URL
    private let tempURL: URL
    private let handle: FileHandle
    private let writer: ExtractionWriter
    private(set) var writtenBytes: Int64 = 0
    private var crcValue: UInt32 = 0
    private var finished = false

    init(target: URL, entry: ArchiveEntry, writer: ExtractionWriter) throws {
        self.entry = entry
        self.targetURL = target
        self.writer = writer
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).part")
        if FileManager.default.fileExists(atPath: temp.path) {
            try? FileManager.default.removeItem(at: temp)
        }
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw ArchiveError.io(L10n.tr("无法创建 %@", TextClamp.name(temp.lastPathComponent)))
        }
        self.tempURL = temp
        self.handle = try FileHandle(forWritingTo: temp)
    }

    var crc: UInt32 { crcValue }

    /// Hard ceiling for this entry's output.
    ///
    /// A crafted DEFLATE stream can expand ~1000×, so an entry that claims 100
    /// bytes must not be allowed to fill the disk. Real archives match their
    /// declared size exactly; the slack only tolerates sloppy writers.
    private var outputLimit: Int64 {
        guard entry.uncompressedSize > 0 else { return 64 << 20 }
        let slack = max(1 << 20, entry.uncompressedSize / 100)
        let (limit, overflow) = entry.uncompressedSize.addingReportingOverflow(slack)
        return overflow ? Int64.max : limit
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let incoming = Int64(data.count)
        let (next, overflow) = writtenBytes.addingReportingOverflow(incoming)
        guard !overflow, next <= outputLimit else {
            throw ArchiveError.corruptArchive(
                reason: "\(entry.path) 解压输出超过声明大小（\(entry.uncompressedSize) 字节）"
            )
        }
        try handle.write(contentsOf: data)
        crcValue = CRC32.update(crcValue, with: data)
        writtenBytes = next
        writer.addProgress(bytes: incoming)
        try writer.control?.checkCancellation()
    }

    func finish(expectingCRC: UInt32?) throws {
        guard !finished else { return }
        finished = true
        try handle.close()
        // An entry that declared content but decoded to nothing is corrupt even
        // when the CRC agrees (a CRC of 0 matches an empty output silently).
        // Fail loudly here instead of exporting a confusing 0-byte file.
        if entry.uncompressedSize > 0, writtenBytes == 0 {
            try? FileManager.default.removeItem(at: tempURL)
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 解码结果为空", entry.path))
        }
        let verify = writer.options.verifyChecksum
        if verify, let expected = expectingCRC, crcValue != expected {
            try? FileManager.default.removeItem(at: tempURL)
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 校验和不匹配", entry.path))
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: targetURL.path) {
            try? fileManager.removeItem(at: targetURL)
        }
        try fileManager.moveItem(at: tempURL, to: targetURL)
        try writer.finishEntry(self, verified: verify && expectingCRC != nil)
    }

    func abort() {
        guard !finished else { return }
        finished = true
        try? handle.close()
        try? FileManager.default.removeItem(at: tempURL)
    }
}
