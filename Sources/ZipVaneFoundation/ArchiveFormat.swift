import Foundation
import ZipVaneL10n

/// Formats ZipVane can recognise. `isReadable` marks the ones the current build
/// can actually open; detection still works for the rest so the UI can explain
/// itself instead of failing with a generic error.
public enum ArchiveFormat: String, CaseIterable, Sendable, Identifiable {
    case zip
    case tar
    case tarGz
    case tarBz2
    case tarXz
    case gzip
    case bzip2
    case xz
    case sevenZip
    case rar
    case zstd
    case lz4

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zip: return "ZIP"
        case .tar: return "TAR"
        case .tarGz: return "TAR.GZ"
        case .tarBz2: return "TAR.BZ2"
        case .tarXz: return "TAR.XZ"
        case .gzip: return "GZIP"
        case .bzip2: return "BZIP2"
        case .xz: return "XZ"
        case .sevenZip: return "7Z"
        case .rar: return "RAR"
        case .zstd: return "ZSTD"
        case .lz4: return "LZ4"
        }
    }

    /// 列表徽标用的**短格式名**。
    ///
    /// 徽标只回答「这是哪种压缩格式」，绝不回答类别（压缩包 / 归档 / 文件）——
    /// 类别是 `FileKind.Category` 的事，混进徽标就会出现一行 ZIP、一行「压缩包」
    /// 的割裂感。所以 ZIP / 7Z / RAR 用 `displayName`，带 `.tar` 前缀的复合格式
    /// 按容器后缀缩写，避免徽标被长名字撑开。
    public var badgeText: String {
        switch self {
        case .zip: return "ZIP"
        case .sevenZip: return "7Z"
        case .rar: return "RAR"
        case .tar: return "TAR"
        case .tarGz, .gzip: return "GZ"
        case .tarBz2, .bzip2: return "BZ2"
        case .tarXz, .xz: return "XZ"
        case .zstd: return "ZST"
        case .lz4: return "LZ4"
        }
    }

    public var fileExtensions: [String] {
        switch self {
        case .zip: return ["zip", "zipx", "cbz", "epub", "ipa", "jar", "apk", "docx", "xlsx", "pptx"]
        case .tar: return ["tar", "tar.gz", "tgz", "tar.bz2", "tbz", "tbz2", "tar.xz", "txz"]
        case .tarGz: return ["tar.gz", "tgz"]
        case .tarBz2: return ["tar.bz2", "tbz", "tbz2"]
        case .tarXz: return ["tar.xz", "txz"]
        case .gzip: return ["gz", "gzip"]
        case .bzip2: return ["bz2", "bzip2"]
        case .xz: return ["xz"]
        case .sevenZip: return ["7z"]
        case .rar: return ["rar", "cbr"]
        case .zstd: return ["zst", "tzst", "tar.zst"]
        case .lz4: return ["lz4", "tlz4", "tar.lz4"]
        }
    }

    /// `false` means: we can identify the file but not decode it yet.
    ///
    /// Every format is decodable: RAR entries ride on the vendored UnRAR
    /// library (store entries keep the native copy path), so nothing remains
    /// identify-only.
    public var isReadable: Bool {
        true
    }

    public var shortDescription: String {
        switch self {
        case .zip: return L10n.tr("通用压缩包")
        case .tar: return L10n.tr("Unix 归档")
        case .tarGz, .gzip: return L10n.tr("Gzip 压缩")
        case .tarBz2, .bzip2: return L10n.tr("Bzip2 压缩")
        case .tarXz, .xz: return L10n.tr("XZ 压缩")
        case .sevenZip: return L10n.tr("高压缩比归档")
        case .rar: return L10n.tr("RAR 归档")
        case .zstd: return L10n.tr("Zstandard 压缩")
        case .lz4: return L10n.tr("LZ4 压缩")
        }
    }
}

/// Sniffs the real container from the first bytes of a file, falling back to the
/// file extension. Extensions lie all the time (`.zip` files that are really
/// 7z, `.tgz` that is a bare gzip stream), so magic bytes win.
public enum ArchiveFormatDetector {

    public static func detect(url: URL) -> ArchiveFormat? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return detectByExtension(url.lastPathComponent)
        }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 1024)) ?? Data()
        return detect(header: header, fileName: url.lastPathComponent)
    }

    public static func detect(header: Data, fileName: String) -> ArchiveFormat? {
        detectMagic(header) ?? detectByExtension(fileName)
    }

    /// 只认魔法数字，**不看文件名**。`detect` 的扩展名兜底会掩盖「改名」，
    /// 需要区分「内容确认是压缩包」与「只是名字像」时用这个。
    public static func detectMagic(_ header: Data) -> ArchiveFormat? {
        detectMagic([UInt8](header.prefix(1024)))
    }

    /// 字节版：调用方已经切好前缀时省一次拷贝。
    public static func detectMagic(_ bytes: [UInt8]) -> ArchiveFormat? {
        func starts(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            guard bytes.count >= offset + signature.count else { return false }
            return Array(bytes[offset..<(offset + signature.count)]) == signature
        }

        // ZIP family
        if starts([0x50, 0x4B, 0x03, 0x04]) || starts([0x50, 0x4B, 0x05, 0x06]) || starts([0x50, 0x4B, 0x07, 0x08]) {
            return .zip
        }
        // 7-Zip
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) {
            return .sevenZip
        }
        // RAR 4 / RAR 5
        if starts([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) {
            return .rar
        }
        // Gzip
        if starts([0x1F, 0x8B]) {
            return .tarGz
        }
        // Bzip2
        if starts([0x42, 0x5A, 0x68]) {
            return .tarBz2
        }
        // XZ
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) {
            return .tarXz
        }
        // POSIX TAR: "ustar" lives at offset 257
        if starts([0x75, 0x73, 0x74, 0x61, 0x72], at: 257) {
            return .tar
        }
        // Zstandard / LZ4 frames: recognised so the UI can name them instead of
        // claiming the file is unknown.
        if starts([0x28, 0xB5, 0x2F, 0xFD]) {
            return .zstd
        }
        if starts([0x04, 0x22, 0x4D, 0x18]) {
            return .lz4
        }
        return nil
    }

    /// 仅凭文件名给出的徽标文案：识别得出的格式名，识别不出时退回大写扩展名
    /// （`CAB` / `ISO` 这类我们认识但还解不了的容器）。**永远不返回「压缩包」**。
    /// 只对压缩包用；普通文件请走 `FileKind.displayName`。
    public static func archiveBadgeText(forFileName fileName: String) -> String? {
        if let format = detectByExtension(fileName) {
            return format.badgeText
        }
        let ext = (fileName as NSString).pathExtension.uppercased()
        return ext.isEmpty ? nil : ext
    }

    public static func detectByExtension(_ fileName: String) -> ArchiveFormat? {
        let lower = fileName.lowercased()
        // Longest compound suffixes first so "x.tar.gz" does not resolve to "gz".
        let ordered: [ArchiveFormat] = [
            .tarGz, .tarBz2, .tarXz, .zstd, .lz4, .sevenZip, .tar, .zip, .rar, .gzip, .bzip2, .xz
        ]
        for format in ordered {
            for suffix in format.fileExtensions where lower.hasSuffix("." + suffix) {
                return format
            }
        }
        return nil
    }
}
