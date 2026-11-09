import Foundation
import ZipVaneL10n

/// 一个文件在「类型」上的粗分类。声明（扩展名）与内容（文件头）都用它来
/// 对齐比较，避免两边各自发明词汇。
public enum FileFamily: Sendable, Hashable {
    case archive
    case image
    case media
    case document
    /// 扩展名认不出、或压根没有扩展名。
    case other
}

/// 只看文件头得出的**内容归属**，与文件名无关。
///
/// 和 `FilePreviewKind` 的分工：那个决定「怎么渲染」，这个决定「它到底是什么」。
/// 改名场景（`.png` 里装着 JPEG、`.zip` 里装着 PNG）只有这份判定说得清。
public enum FileContent: Sendable, Hashable {

    case archive(ArchiveFormat)
    /// 括号里是具体格式，用于「实际内容：PNG 图片」这类说明。
    case image(String)
    case video(String)
    case audio(String)
    case pdf
    case text
    case database
    case font
    case propertyList
    case binary
    case empty

    public var family: FileFamily {
        switch self {
        case .archive: return .archive
        case .image: return .image
        case .video, .audio: return .media
        case .pdf, .text, .propertyList: return .document
        case .database, .font, .binary, .empty: return .other
        }
    }

    public var archiveFormat: ArchiveFormat? {
        if case .archive(let format) = self { return format }
        return nil
    }

    /// 用户能读懂的「实际内容」说法，用于提示与信息面板。
    public var displayName: String {
        switch self {
        case .archive(let format): return L10n.tr("%@ 压缩包", format.displayName)
        case .image(let name): return L10n.tr("%@ 图片", name)
        case .video(let name): return L10n.tr("%@ 视频", name)
        case .audio(let name): return L10n.tr("%@ 音频", name)
        case .pdf: return L10n.tr("PDF 文档")
        case .text: return L10n.tr("纯文本")
        case .database: return L10n.tr("数据库文件")
        case .font: return L10n.tr("字体文件")
        case .propertyList: return L10n.tr("属性列表")
        case .binary: return L10n.tr("二进制数据")
        case .empty: return L10n.tr("空文件")
        }
    }
}

/// 读文件头判定真实内容。**不信任扩展名**，也绝不因为读不到文件就瞎猜。
public enum ContentSniffer {

    /// 判定一个文件的内容。iCloud 未下载的占位文件不触发下载，直接判为
    /// `empty`（= 没有内容证据），让调用方退回扩展名。
    public static func sniff(url: URL) -> FileContent {
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
           values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus != .current {
            return .empty
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .empty }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 512)) ?? Data()
        return sniff(header: header)
    }

    /// 只要 512 字节。签名全部落在头部，读满一整块没有意义。
    public static func sniff(header: Data) -> FileContent {
        let bytes = [UInt8](header.prefix(512))
        guard !bytes.isEmpty else { return .empty }

        func has(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            guard bytes.count >= offset + signature.count else { return false }
            return Array(bytes[offset..<(offset + signature.count)]) == signature
        }
        func ascii(_ text: String, at offset: Int = 0) -> Bool {
            has(Array(text.utf8), at: offset)
        }
        func ascii(at offset: Int, count: Int) -> String {
            guard bytes.count >= offset + count else { return "" }
            return String(decoding: bytes[offset..<(offset + count)], as: UTF8.self)
        }

        // 压缩包容器：全部交给 `ArchiveFormatDetector` 的魔数表（唯一出处），
        // 这里的扩展名兜底会被它自己忽略，因为传进去的文件名是空的。
        if let format = ArchiveFormatDetector.detectMagic(bytes) {
            return .archive(format)
        }

        if has([0x89, 0x50, 0x4E, 0x47]) { return .image("PNG") }
        if has([0xFF, 0xD8, 0xFF]) { return .image("JPEG") }
        if ascii("GIF8") { return .image("GIF") }
        if ascii("BM"), bytes.count > 14 { return .image("BMP") }
        if ascii("ftyp", at: 4) {
            let brand = ascii(at: 8, count: 4)
            if ["heic", "heix", "mif1", "msf1"].contains(brand) { return .image("HEIC") }
            if brand == "avif" { return .image("AVIF") }
            if ["M4A ", "M4B ", "M4P "].contains(brand) { return .audio("M4A") }
            if brand == "qt  " { return .video("QuickTime") }
            return .video("MP4")
        }
        if has([0x49, 0x49, 0x2A, 0x00]) || has([0x4D, 0x4D, 0x00, 0x2A]) { return .image("TIFF") }
        if ascii("RIFF"), ascii("WEBP", at: 8) { return .image("WebP") }
        if ascii("RIFF"), ascii("WAVE", at: 8) { return .audio("WAV") }
        if ascii("RIFF"), ascii("AVI", at: 8) { return .video("AVI") }
        // ICO/CUR：reserved=0，type=1/2，条目数非零。后面两条限制是防止
        // 全零开头的数据被误判成图标。
        if bytes.count >= 6, bytes[0] == 0, bytes[1] == 0,
           bytes[2] == 1 || bytes[2] == 2, bytes[3] == 0,
           bytes[4] != 0 || bytes[5] != 0 {
            return .image("ICO")
        }
        if has([0xFF, 0x0A]) { return .image("JPEG XL") }
        if ascii("%PDF") { return .pdf }
        if ascii("ID3") { return .audio("MP3") }
        if has([0xFF, 0xFB]) || has([0xFF, 0xF3]) || has([0xFF, 0xF2]) { return .audio("MP3") }
        if ascii("fLaC") { return .audio("FLAC") }
        if ascii("OggS") { return .audio("OGG") }
        if ascii("SQLite format 3\u{00}") { return .database }
        if ascii("OTTO") || ascii("wOFF") || ascii("wOF2") || ascii("true") { return .font }
        if ascii("bplist00") { return .propertyList }

        return looksTextual(bytes) ? .text : .binary
    }

    /// 文本证据是「弱证据」：SVG、Markdown、源码都以文本存放，扩展名声明成
    /// 文档时它不构成矛盾；只有声明是压缩包（二进制容器）时才说明改过名。
    /// 判据只用来区分「能当文本读」与「纯二进制」，不做编码校验。
    static func looksTextual(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return true }
        if bytes.contains(0x00) { return false }
        let printable = bytes.filter { byte in
            byte == 0x09 || byte == 0x0A || byte == 0x0D
                || (0x20..<0x7F).contains(byte)
                || byte >= 0x80
        }.count
        return Double(printable) / Double(bytes.count) > 0.9
    }
}

/// 「扩展名声明的类型」与「文件头里的内容」是否对得上——全仓唯一的判定处。
///
/// 列表图标 / 徽标、预览页的类型、解压预检都调它，规则只写一遍：
/// 内容有把握地属于另一类，才判冲突；读不到、认不出（二进制）一律不判，
/// 免得把正常文件打成「未知」。
public enum ContentInspector {

    public enum Verdict: Sendable, Hashable {
        /// 声明与内容一致，或内容无法证伪声明。
        case consistent
        /// 内容有把握地是另一类：这个文件的名字在撒谎。
        case conflict
        /// 没有内容证据（空文件 / 无法识别的二进制 / iCloud 占位）。
        case undetermined
    }

    public static func verdict(
        declared: FileFamily,
        fileName: String,
        content: FileContent
    ) -> Verdict {
        switch content {
        case .empty, .binary:
            return .undetermined

        case .text:
            // 文本到处都是：`.svg` / `.md` / `.html` 本来就存成文本，声明成文档
            // 或图片都不算矛盾；只有「.zip 里其实是纯文本」才说明改过名。
            return declared == .archive ? .conflict : .consistent

        case .archive:
            if declared == .archive || declared == .other { return .consistent }
            // Office / EPUB 这些「文档」本质就是 ZIP 容器，内容判成压缩包很正常。
            if declared == .document, zipContainers.contains(lowercaseExtension(of: fileName)) {
                return .consistent
            }
            return .conflict

        case .image:
            return declared == .image || declared == .other ? .consistent : .conflict

        case .video, .audio:
            return declared == .media || declared == .other ? .consistent : .conflict

        case .pdf:
            return declared == .document || declared == .other ? .consistent : .conflict

        case .propertyList, .database, .font:
            return declared == .document || declared == .other ? .consistent : .conflict
        }
    }

    /// 以 ZIP 为容器的文档格式：它们的内容命中 `PK\x03\x04` 是正常的。
    static let zipContainers: Set<String> = [
        "docx", "docm", "dotx", "xlsx", "xlsm", "xltx", "pptx", "pptm", "potx",
        "pages", "numbers", "key", "epub", "odt", "ods", "odp",
        "jar", "apk", "ipa", "cbz"
    ]

    /// 扩展名取小写；`备份.tar.gz` 这种只要最后一段（`gz`），
    /// 复合后缀的判定归 `ArchiveFormatDetector` 管。
    static func lowercaseExtension(of fileName: String) -> String {
        (fileName as NSString).pathExtension.lowercased()
    }
}
