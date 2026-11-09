import Foundation
import ZipVaneL10n

/// What `ArchiveWriter` can produce.
public enum ArchiveWriteFormat: String, CaseIterable, Sendable, Identifiable {
    case zip
    case tar
    case tarGz
    case tarBz2
    case tarXz
    case sevenZip

    public var id: String { rawValue }

    /// 压缩界面对外提供的格式：ZIP / TAR / 7Z。
    /// tarGz / tarBz2 / tarXz 仍是 `ArchiveWriter` 的引擎能力（也用于兼容
    /// 已存在的文件），只是不再作为用户可选项暴露；RAR 只保留解压能力。
    public static let compressionChoices: [ArchiveWriteFormat] = [.zip, .tar, .sevenZip]

    /// 对应的读侧格式。显示文案与扩展名的唯一事实来源在 `ArchiveFormat`，
    /// 写侧只声明映射，避免两份平行表各自漂移。
    public var readFormat: ArchiveFormat {
        switch self {
        case .zip: return .zip
        case .tar: return .tar
        case .tarGz: return .tarGz
        case .tarBz2: return .tarBz2
        case .tarXz: return .tarXz
        case .sevenZip: return .sevenZip
        }
    }

    public var displayName: String { readFormat.displayName }

    /// Compact label for tight controls (a 6-segment picker truncates
    /// "TAR.GZ" and friends); the full name lives in `displayName`.
    public var shortLabel: String { readFormat.badgeText }

    public var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .tar: return "tar"
        case .tarGz: return "tar.gz"
        case .tarBz2: return "tar.bz2"
        case .tarXz: return "tar.xz"
        case .sevenZip: return "7z"
        }
    }

    public var shortDescription: String {
        switch self {
        case .zip: return L10n.tr("兼容性最好，支持加密")
        case .tar: return L10n.tr("仅打包不压缩")
        case .tarGz: return L10n.tr("打包并压缩，适合分享")
        case .tarBz2: return L10n.tr("BZIP2 压缩，压缩率更高")
        case .tarXz: return L10n.tr("XZ 压缩，压缩率最高")
        case .sevenZip: return L10n.tr("实心 7z 包，BZIP2 编码")
        }
    }

    /// Only ZIP can carry passwords; TAR and 7z (as we write them) have no
    /// encryption in their format.
    public var supportsEncryption: Bool { self == .zip }
}

/// 压缩方式：界面上的「标准 / 一般 / 强力」三档，按界面顺序逐档更省体积。
///
/// 三档不只是参数差异，策略也不同——这是为了让**任何内容**（包括已经压缩过
/// 的图片、视频）都能看到逐档递减的体积：
///
/// | 档位 | 已压格式（jpg/mp4…） | 其余内容 |
/// | --- | --- | --- |
/// | 标准 | 直接存储 | deflate 1 |
/// | 一般 | deflate 6（压不小回退存储） | deflate 6 |
/// | 强力 | min(deflate 9, **BZIP2 -9**) | min(deflate 9, BZIP2 -9) |
///
/// - GZIP / TAR.GZ 走 deflate 级别；7z 走 Copy / BZIP2 块 6 / 块 9；
///   TAR.BZ2 走 BZIP2 块大小。
/// - BZIP2 -9 对任何内容都不输 deflate 9（对已压内容是唯一还能稳定挤出
///   体积的编码器），所以「强力 ≤ 一般 ≤ 标准」有编码器级别的保证；
///   ZIP 条目落选的编码器输出直接丢弃，落选的条目回退存储。
/// - 白名单大文件（≥ 64 MB 的视频/大压缩包）三档都直接存储：零点几巴仙
///   的收益不值得把编码时间翻几倍。
public enum CompressionMode: String, CaseIterable, Sendable, Identifiable {
    /// 界面「标准」：最快（deflate 1），压缩率最低，体积最大。
    case standard
    /// 界面「一般」：均衡（deflate 6，zlib 默认），比标准明显小。
    case normal
    /// 界面「强力」：最省体积（deflate 9），最慢。
    case strong

    public var id: String { rawValue }

    /// deflate 级别 1...9，用于 ZIP 的 method 8 与 GZIP。
    public var deflateLevel: Int32 {
        switch self {
        case .standard: return 1
        case .normal: return 6
        case .strong: return 9
        }
    }

    /// libbz2 块大小（×100 KB），7z 与 TAR.BZ2 的 BZIP2 编码用。0 = 不压，
    /// 直接选 Copy 编码器（标准档：只打包，体积就是原始大小）。
    ///
    /// 之所以 7z 的标准档用「不压」而不是「小块」：BZIP2 的块大小对混合内容
    /// 并不是单调的压缩强度——100 KB 的块反而常常赢过 900 KB（文本块不被
    /// 一大段媒体数据稀释），实测会出现「标准比一般还小」的倒挂。用 Copy
    /// 兜住底档，三档的产物体积才是真的递减。
    public var bzip2BlockSize100k: Int32 {
        switch self {
        case .standard: return 0
        case .normal: return 6
        case .strong: return 9
        }
    }

    public var displayName: String {
        switch self {
        case .standard: return L10n.tr("标准")
        case .normal: return L10n.tr("一般")
        case .strong: return L10n.tr("强力")
        }
    }

    public var shortDescription: String {
        switch self {
        case .standard: return L10n.tr("最快，压缩率最低")
        case .normal: return L10n.tr("均衡，比标准更小")
        case .strong: return L10n.tr("体积最小，速度最慢")
        }
    }
}

/// Password protection chosen by the caller. `none` writes a plain archive with
/// no encryption headers at all.
public enum ArchiveEncryption: Sendable, Equatable {
    case none
    /// Legacy PKWARE encryption: readable by Windows Explorer, macOS 归档实用工具,
    /// 7-Zip and older tools. Cryptographically weak — obfuscation, not security.
    case zipCrypto(password: String)
    /// WinZip AE-2 / AES-256: strong, but requires a reader that understands it
    /// (ZipVane, WinZip, 7-Zip, macOS 归档实用工具 on recent versions).
    case aes256(password: String)

    public var password: String? {
        switch self {
        case .none: return nil
        case .zipCrypto(let password), .aes256(let password): return password
        }
    }

    public var isEnabled: Bool {
        if case .none = self { return false }
        return true
    }

    public var displayName: String {
        switch self {
        case .none: return L10n.tr("不加密")
        case .zipCrypto: return L10n.tr("传统加密（兼容性最好）")
        case .aes256: return L10n.tr("AES-256 加密（更安全）")
        }
    }

}

/// Everything the caller can decide about an archive they are about to create.
public struct ArchiveWriteOptions: Sendable {
    public var format: ArchiveWriteFormat
    public var compression: CompressionMode
    public var encryption: ArchiveEncryption
    public var includeEmptyDirectories: Bool
    public var replaceExisting: Bool

    public init(
        format: ArchiveWriteFormat = .zip,
        compression: CompressionMode = .normal,
        encryption: ArchiveEncryption = .none,
        includeEmptyDirectories: Bool = true,
        replaceExisting: Bool = false
    ) {
        self.format = format
        self.compression = compression
        self.encryption = encryption
        self.includeEmptyDirectories = includeEmptyDirectories
        self.replaceExisting = replaceExisting
    }

    public var isEncrypted: Bool { encryption.isEnabled }
}

/// Result of a finished packing job.
public struct ArchiveWriteResult: Sendable {
    public let url: URL
    public let format: ArchiveWriteFormat
    public let entryCount: Int
    public let uncompressedBytes: Int64
    public let archiveBytes: Int64
    public let isEncrypted: Bool

    public init(
        url: URL,
        format: ArchiveWriteFormat,
        entryCount: Int,
        uncompressedBytes: Int64,
        archiveBytes: Int64,
        isEncrypted: Bool
    ) {
        self.url = url
        self.format = format
        self.entryCount = entryCount
        self.uncompressedBytes = uncompressedBytes
        self.archiveBytes = archiveBytes
        self.isEncrypted = isEncrypted
    }
}

/// Progress callback payload while packing.
public struct PackProgress: Sendable {
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let completedEntries: Int
    public let totalEntries: Int
    public let currentEntry: String?

    public init(
        completedBytes: Int64,
        totalBytes: Int64,
        completedEntries: Int,
        totalEntries: Int,
        currentEntry: String?
    ) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.completedEntries = completedEntries
        self.totalEntries = totalEntries
        self.currentEntry = currentEntry
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
    }
}
