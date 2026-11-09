import Foundation

/// 已经熵编码过的容器格式：deflate 对它们的收益只有 0.2–3%，bzip2 略好。
///
/// 这不是「猜」——图片（JPEG/PNG/HEIC/WebP）、视频、音频（AAC/MP3/FLAC）、
/// 以及本身就是 ZIP 的 Office / EPUB 文档，内部都是压缩流，deflate 的熵模型
/// 拿不到任何重复模式。判定只按扩展名（保守白名单），不嗅探魔数：猜错的方向
/// 必须是「不跳过」——多试一次没有正确性问题，跳过错了则会白白放弃能压下来
/// 的体积（`.pdf` 就不在名单里：它的对象结构还能压掉 5–10%）。
///
/// 三档对这类条目的策略不同（见 `ZipWriter.makePayload`）：
/// - 标准：直接存储（最快，包体≈源大小）
/// - 一般 / 强力：仍然真压——这是「三档逐档更小」的来源之一
/// - 大文件（≥ `largeFileThreshold`）：三档全部直接存储。零点几巴仙的收益
///   不值得把 1 GB 视频的编码时间翻几倍。
enum IncompressibleContent {

    /// 白名单条目超过这个尺寸就不再尝试任何压缩（三档一致）。
    static let largeFileThreshold: Int64 = 64 * 1024 * 1024

    private static let extensions: Set<String> = [
        // 图片
        "jpg", "jpeg", "jpe", "png", "heic", "heif", "webp", "avif", "gif",
        // 视频
        "mp4", "mov", "m4v", "mkv", "avi", "webm",
        // 音频
        "mp3", "m4a", "aac", "flac", "ogg", "opus", "wma",
        // 压缩包与包着压缩包的文档
        "zip", "7z", "rar", "gz", "bz2", "xz", "zst", "lz4", "br",
        "docx", "xlsx", "pptx", "epub", "jar", "apk", "ipa",
    ]

    /// - Parameter byteCount: 已知的原始字节数；`nil` 时读一次文件属性。
    static func isLikelyIncompressible(_ url: URL, byteCount: Int64? = nil) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// 任何档位都直接存储：白名单格式 + 大文件。
    static func skipsCompression(_ url: URL, byteCount: Int64? = nil) -> Bool {
        guard isLikelyIncompressible(url) else { return false }
        let size = byteCount ?? byteCountOf(url) ?? 0
        return size >= largeFileThreshold
    }

    private static func byteCountOf(_ url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return ((attributes?[.size] as? NSNumber)?.int64Value)
    }
}
