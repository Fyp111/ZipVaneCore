import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// A container specific decoder. Engines only care about their own format;
/// naming, overwrite policy, progress and cancellation live in `ExtractionWriter`.
protocol ArchiveEngine: AnyObject {
    var format: ArchiveFormat { get }
    var entries: [ArchiveEntry] { get }
    var isEncrypted: Bool { get }

    /// Extracts `targets` (in archive order) into `destination`.
    func extract(
        _ targets: [ArchiveEntry],
        to destination: URL,
        options: ExtractOptions,
        control: ExtractionControl,
        progress: @escaping (ExtractProgress) -> Void
    ) throws -> EngineReport

    /// Reads one entry fully into memory — used by the preview feature.
    func data(for entry: ArchiveEntry, password: String?) throws -> Data
}

struct EngineReport {
    var skippedEntries: Int = 0
    var warnings: [String] = []
    /// Bytes really written to disk, as opposed to the size the header claimed.
    var writtenBytes: Int64 = 0

    /// Files that were successfully written.
    var extractedFiles: Int = 0

    /// 这次真正落到磁盘上的文件（绝对路径）。解压是还原到公共目录，调用方
    /// 没法再用「目标目录」代表本次结果，所以由引擎把清单带出来。
    var writtenURLs: [URL] = []

    /// First entry-level failure, kept so a run where *nothing* could be
    /// extracted reports the real reason instead of "done, 0 files".
    var firstFailure: ArchiveError?

    mutating func noteFailure(_ error: ArchiveError, entry: ArchiveEntry) {
        if firstFailure == nil { firstFailure = error }
        warnings.append("\(TextClamp.name(entry.path))：\(TextClamp.name(error.localizedDescription))")
        skippedEntries += 1
    }
}

/// Public entry point of the package.
///
/// ```swift
/// let archive = try Archive(url: url)
/// print(archive.format, archive.entries.count)
/// let result = try await archive.extract(to: destination)
/// ```
public final class Archive: @unchecked Sendable {

    public let url: URL
    public let format: ArchiveFormat
    public let entries: [ArchiveEntry]
    public let isEncrypted: Bool

    private let engine: ArchiveEngine

    // MARK: - Opening

    /// 引擎注册表：格式 → 引擎构造。新增格式 = 在这里加一行 + 在
    /// `ArchiveFormat` 里加 case，`engineRegistryCoversAllFormats` 测试兜漏。
    /// internal：测试用它验证覆盖所有 case。
    static let engineBuilders: [ArchiveFormat: (URL) throws -> ArchiveEngine] = [
        .zip: { try ZipEngine(url: $0) },
        .tar: { try TarEngine(url: $0) },
        .gzip: { try PayloadEngine(url: $0, decoder: GzipPayloadDecoder()) },
        .tarGz: { try PayloadEngine(url: $0, decoder: GzipPayloadDecoder()) },
        .bzip2: { try PayloadEngine(url: $0, decoder: BZip2PayloadDecoder()) },
        .tarBz2: { try PayloadEngine(url: $0, decoder: BZip2PayloadDecoder()) },
        .xz: { try PayloadEngine(url: $0, decoder: XZPayloadDecoder()) },
        .tarXz: { try PayloadEngine(url: $0, decoder: XZPayloadDecoder()) },
        .sevenZip: { try SevenZipEngine(url: $0) },
        .rar: { try RarEngine(url: $0) },
        .zstd: { try PayloadEngine(url: $0, decoder: ZSTDPayloadDecoder()) },
        .lz4: { try PayloadEngine(url: $0, decoder: LZ4PayloadDecoder()) },
    ]

    public init(url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ArchiveError.fileNotFound(url.lastPathComponent)
        }
        let detected = try Self.resolveFormat(url: url)
        self.url = url

        // Single-stream containers cannot tell a TAR from a document until the
        // payload is decoded, so the engine is the authority on the final format.
        guard let build = Self.engineBuilders[detected] else {
            throw ArchiveError.unrecognizedFormat
        }
        let engine = try build(url)
        self.engine = engine
        self.format = engine.format
        self.entries = engine.entries
        self.isEncrypted = engine.isEncrypted
    }

    /// Cheap probe used by the UI before committing to a full open.
    public static func probe(url: URL) -> ArchiveFormat? {
        ArchiveFormatDetector.detect(url: url)
    }

    /// 打开前的裁决：内容说了算。
    ///
    /// - 文件头是压缩包 → 用它（`.png` 里装着 ZIP 也能正常解）；
    /// - 文件头有把握是别的东西（图片 / 音视频 / PDF / 纯文本）→ `notAnArchive`；
    /// - 文件头认不出（二进制 / 空文件）→ 退回扩展名，让引擎自己报真实原因。
    static func resolveFormat(url: URL) throws -> ArchiveFormat {
        let content = ContentSniffer.sniff(url: url)
        if let format = content.archiveFormat { return format }

        let name = url.lastPathComponent
        guard let declared = ArchiveFormatDetector.detectByExtension(name) else {
            throw ArchiveError.unrecognizedFormat
        }
        if ContentInspector.verdict(declared: .archive, fileName: name, content: content) == .conflict {
            throw ArchiveError.notAnArchive
        }
        return declared
    }

    // MARK: - Extraction

    /// Runs the blocking decode on a background queue and bridges progress back
    /// to the caller. The returned task is cancellable via `Task.cancel()`.
    public func extract(
        entries selected: [ArchiveEntry]? = nil,
        to destination: URL,
        options: ExtractOptions = ExtractOptions(),
        progress: (@Sendable (ExtractProgress) -> Void)? = nil
    ) async throws -> ExtractResult {
        let control = ExtractionControl()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try self.extractSync(
                            entries: selected,
                            to: destination,
                            options: options,
                            control: control,
                            progress: progress
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            control.cancel()
        }
    }

    public func extractSync(
        entries selected: [ArchiveEntry]? = nil,
        to destination: URL,
        options: ExtractOptions = ExtractOptions(),
        control: ExtractionControl = ExtractionControl(),
        progress: (@Sendable (ExtractProgress) -> Void)? = nil
    ) throws -> ExtractResult {
        let started = Date()
        let targets = (selected ?? entries)
            .filter { $0.index >= 0 }
            .sorted { $0.index < $1.index }
        guard !targets.isEmpty else {
            return ExtractResult(
                destination: destination,
                extractedEntries: 0,
                writtenBytes: 0,
                skippedEntries: 0,
                duration: 0,
                warnings: [],
                writtenURLs: []
            )
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try ensureFreeSpace(for: targets, at: destination)

        let report = try engine.extract(
            targets,
            to: destination,
            options: options,
            control: control,
            progress: { progress?($0) }
        )
        // Every entry failed: report why, instead of a hollow success. A run
        // where even one file made it through stays a success with warnings,
        // because that is what the user sees in the folder.
        if let failure = report.firstFailure, report.extractedFiles == 0 {
            throw failure
        }
        return ExtractResult(
            destination: destination,
            extractedEntries: targets.count - report.skippedEntries,
            writtenBytes: report.writtenBytes,
            skippedEntries: report.skippedEntries,
            duration: Date().timeIntervalSince(started),
            warnings: report.warnings,
            writtenURLs: report.writtenURLs
        )
    }

    // MARK: - Reading

    public func readData(of entry: ArchiveEntry, password: String? = nil) throws -> Data {
        // The preview pipeline reads a whole entry into memory; refuse sizes
        // that would take the app down instead of letting the allocator decide.
        guard entry.uncompressedSize <= Int64(ArchiveMath.maxInMemoryBytes) else {
            throw ArchiveError.unsupportedFeature(L10n.tr("超过 1 GB 的文件无法一次性预览"))
        }
        return try engine.data(for: entry, password: password)
    }

    /// Cheap pre-flight so a 40 GB archive fails before it fills the device.
    private func ensureFreeSpace(for targets: [ArchiveEntry], at destination: URL) throws {
        guard let free = try? destination.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage else { return }
        let required = targets.totalUncompressedSize
        guard required > 0, required < Int64.max, Int64(free) < required else { return }
        throw ArchiveError.notEnoughSpace(required: required)
    }

}
