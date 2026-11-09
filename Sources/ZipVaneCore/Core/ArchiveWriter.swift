import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// Creates archives — the counterpart of `Archive`.
///
/// ```swift
/// let options = ArchiveWriteOptions(
///     format: .zip,
///     compression: .standard,
///     encryption: .aes256(password: "secret")   // 或 .none 表示不加密
/// )
/// let writer = try ArchiveWriter(destination: url, options: options)
/// try writer.add(fileURL)
/// let result = try writer.finish()
/// ```
///
/// Encryption is always the caller's decision: `.none` produces a perfectly
/// ordinary archive with no encryption metadata, and formats that cannot carry a
/// password (TAR / TAR.GZ) reject `.zipCrypto` / `.aes256` instead of silently
/// dropping it.
public final class ArchiveWriter: @unchecked Sendable {

    public let destination: URL
    public let options: ArchiveWriteOptions
    public let control = ArchiveWriteControl()

    /// Called on the calling thread after each entry and while bytes are written.
    public var onProgress: (@Sendable (PackProgress) -> Void)?

    private let writer: PackWriter
    private let tarStaging: URL?
    /// 真实写入路径：目标同目录下的 `.<name>.part`。
    ///
    /// 直接写 `destination` 的代价是「取消/失败 = 在目标目录留下一个空或截断的
    /// 压缩包」——它会被当成正常包列出、点开报损坏，再压同名还变成「xx 2.zip」。
    /// 与 `EntrySink` 一样先写旁路文件，成功才原子改名。
    private let workingURL: URL
    private var plannedBytes: Int64 = 0
    private var completedBytes: Int64 = 0
    private var completedEntries = 0
    /// 预扫描得到的真实总量（`plan(_:)` 之前是 0，进度按「已完成」兜底）。
    private var totalBytes: Int64 = 0
    private var totalEntries = 0
    private var reportedAt = Date.distantPast
    private var isFinished = false
    /// 已改名到 `destination`（决定 deinit 要不要清理 `.part`）。
    private var didPublish = false

    public init(destination: URL, options: ArchiveWriteOptions) throws {
        self.destination = destination
        self.options = options

        if options.isEncrypted {
            guard options.format.supportsEncryption else {
                throw ArchiveError.unsupportedFeature(L10n.tr("%@ 不支持加密，请改用 ZIP", options.format.displayName))
            }
            guard let password = options.encryption.password, !password.isEmpty else {
                throw ArchiveError.unsupportedFeature(L10n.tr("加密压缩需要设置密码"))
            }
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if fileManager.fileExists(atPath: destination.path), !options.replaceExisting {
            throw ArchiveError.io(L10n.tr("目标文件已存在：%@", destination.lastPathComponent))
        }
        let working = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).part")
        try? fileManager.removeItem(at: working)
        self.workingURL = working

        switch options.format {
        case .zip:
            self.writer = try ZipWriter(url: working, options: options)
            self.tarStaging = nil
        case .tar:
            self.writer = try TarWriter(url: working)
            self.tarStaging = nil
        case .tarGz:
            // The TAR is staged next to the destination, then gzipped into place.
            let staging = fileManager.temporaryDirectory
                .appendingPathComponent("ZipVanePackStaging-\(UUID().uuidString).tar")
            self.writer = try TarWriter(url: staging)
            self.tarStaging = staging
        case .tarBz2, .tarXz:
            // Same staging pattern as .tarGz, compressed at finish.
            let staging = fileManager.temporaryDirectory
                .appendingPathComponent("ZipVanePackStaging-\(UUID().uuidString).tar")
            self.writer = try TarWriter(url: staging)
            self.tarStaging = staging
        case .sevenZip:
            self.writer = try SevenZipWriter(url: working, options: options)
            self.tarStaging = nil
        }
    }

    deinit {
        if let tarStaging { try? FileManager.default.removeItem(at: tarStaging) }
        // 取消 / 失败的收尾：把没改名成功的旁路包丢掉。
        if !didPublish { try? FileManager.default.removeItem(at: workingURL) }
    }

    // MARK: - Planning

    /// 预扫描：算出这批条目一共多少字节 / 多少条。
    ///
    /// 没有它就只能拿「已完成」当分母（`totalBytes = completedBytes`），进度条
    /// 永远 100%。只 stat 不读内容，代价是一次目录遍历。文件在扫描后变化会
    /// 让估算偏小——`report` 里对 `completedBytes` 取 max 兜底，不会倒退。
    public func plan(_ items: [URL]) throws {
        var bytes: UInt64 = 0
        var count = 0
        var stack = items
        while let url = stack.popLast() {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                if options.includeEmptyDirectories { count += 1 }
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                stack.append(contentsOf: children)
            } else {
                bytes = ArchiveMath.add(bytes, UInt64(max(0, values?.fileSize ?? 0)))
                count += 1
            }
        }
        plannedBytes = ArchiveMath.clampedInt64(bytes)
        totalBytes = plannedBytes
        totalEntries = count
    }

    // MARK: - Adding content

    /// Adds a file or a directory (recursively). `preferredPath` overrides the
    /// name used inside the archive.
    public func add(_ item: URL, as preferredPath: String? = nil) throws {
        guard !isFinished else { throw ArchiveError.io(L10n.tr("归档已经结束")) }
        try control.checkCancellation()

        let name = preferredPath ?? item.lastPathComponent
        let values = try item.resourceValues(forKeys: [
            .isDirectoryKey, .contentModificationDateKey, .fileSizeKey
        ])
        let date = values.contentModificationDate ?? Date()

        if values.isDirectory == true {
            guard let root = PackPath.sanitize(name) else { throw ArchiveError.pathTraversal(name) }
            try addDirectoryContents(item, root: root, date: date, includeSelf: true)
        } else {
            guard let path = PackPath.sanitize(name) else { throw ArchiveError.pathTraversal(name) }
            plannedBytes += Int64(values.fileSize ?? 0)
            try writer.addFile(at: item, path: path, modificationDate: date)
            completedBytes += Int64(values.fileSize ?? 0)
            completedEntries += 1
            // 节流上报：上万文件的目录逐条强制上报会淹没主线程。
            report(current: path)
        }
    }

    public func addData(_ data: Data, path: String, modificationDate: Date = Date()) throws {
        guard !isFinished else { throw ArchiveError.io(L10n.tr("归档已经结束")) }
        guard let safe = PackPath.sanitize(path) else { throw ArchiveError.pathTraversal(path) }
        plannedBytes += Int64(data.count)
        try writer.addData(data, path: safe, modificationDate: modificationDate)
        completedBytes += Int64(data.count)
        completedEntries += 1
        report(current: safe, force: true)
    }

    public func addDirectory(path: String, modificationDate: Date = Date()) throws {
        guard !isFinished else { throw ArchiveError.io(L10n.tr("归档已经结束")) }
        guard let safe = PackPath.sanitize(path) else { throw ArchiveError.pathTraversal(path) }
        try writer.addDirectory(path: safe, modificationDate: modificationDate)
        completedEntries += 1
    }

    private func addDirectoryContents(_ directory: URL, root: String, date: Date, includeSelf: Bool) throws {
        try control.checkCancellation()
        if includeSelf, options.includeEmptyDirectories {
            try writer.addDirectory(path: root, modificationDate: date)
            completedEntries += 1
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try control.checkCancellation()
            let values = try child.resourceValues(forKeys: Set(keys))
            let childPath = root + "/" + child.lastPathComponent
            guard let safe = PackPath.sanitize(childPath) else { continue }
            let stamp = values.contentModificationDate ?? date
            if values.isDirectory == true {
                try addDirectoryContents(child, root: safe, date: stamp, includeSelf: true)
            } else {
                plannedBytes += Int64(values.fileSize ?? 0)
                try writer.addFile(at: child, path: safe, modificationDate: stamp)
                completedBytes += Int64(values.fileSize ?? 0)
                completedEntries += 1
                report(current: safe)
            }
        }
    }

    // MARK: - Finish

    @discardableResult
    public func finish() throws -> ArchiveWriteResult {
        guard !isFinished else { throw ArchiveError.io(L10n.tr("归档已经结束")) }
        isFinished = true
        try control.checkCancellation()
        try writer.finish()

        if let tarStaging {
            switch options.format {
            case .tarGz:
                try GzipWriter.compress(
                    fileAt: tarStaging,
                    to: workingURL,
                    level: options.compression.deflateLevel
                )
            case .tarBz2:
                // TAR.BZ2 没有「不压」形态，标准档的 0（不压）在这里落到最小块。
                try BZip2Writer.compress(
                    fileAt: tarStaging,
                    to: workingURL,
                    blockSize100k: max(1, options.compression.bzip2BlockSize100k)
                )
            case .tarXz:
                try XzWriter.compress(fileAt: tarStaging, to: workingURL)
            default:
                break
            }
            try? FileManager.default.removeItem(at: tarStaging)
        }

        // 收尾才动目标文件：同名旧包在失败时保持原样，成功时被整体替换。
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            try? fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: workingURL, to: destination)
        didPublish = true

        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        report(current: nil, force: true)
        return ArchiveWriteResult(
            url: destination,
            format: options.format,
            entryCount: writer.entryCount,
            uncompressedBytes: writer.uncompressedBytes,
            archiveBytes: size,
            isEncrypted: options.isEncrypted
        )
    }

    public func cancel() {
        control.cancel()
    }

    // MARK: - Progress

    private func report(current: String?, force: Bool = false) {
        guard let onProgress else { return }
        let now = Date()
        if !force, now.timeIntervalSince(reportedAt) < 0.08 { return }
        reportedAt = now
        onProgress(PackProgress(
            completedBytes: completedBytes,
            // 预扫描过就用真实总量；没预扫描（一次性 API）只能以已完成兜底。
            totalBytes: max(totalBytes, completedBytes, 1),
            completedEntries: completedEntries,
            totalEntries: max(totalEntries, completedEntries),
            currentEntry: current
        ))
    }

    // MARK: - Convenience

    /// One-shot helper for the common "pack these items into that file" case.
    public static func create(
        at destination: URL,
        options: ArchiveWriteOptions,
        items: [URL],
        progress: (@Sendable (PackProgress) -> Void)? = nil
    ) throws -> ArchiveWriteResult {
        let writer = try ArchiveWriter(destination: destination, options: options)
        writer.onProgress = progress
        for item in items {
            try writer.add(item)
        }
        return try writer.finish()
    }
}
