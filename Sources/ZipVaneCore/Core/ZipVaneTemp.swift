import Foundation

/// `tmp/` 下 ZipVane 侧目录名的**唯一出处**。
///
/// `tmp/` 是系统共享目录，设置页的「清理缓存」靠 `prefix` 白名单兜底识别
/// 属于本 App 的内容；跨文件引用的固定子目录名（预览导出、导出打包）必须
/// 从这里取，禁止再散落字面量。引擎内部一次性的 staging 名（`ZipVanePack-`、
/// `ZipVaneRead-` 等）只在各自文件里出现一次，直接写字面量即可，同样受
/// 白名单保护。
public enum ZipVaneTemp {
    /// 所有 ZipVane 临时内容共用的前缀；设置页清理白名单引用它。
    public static let prefix = "ZipVane"

    /// 单条目预览 / 分享导出的根目录（`Archive` 的临时导出扩展）。
    public static let previewExport = "\(prefix)Preview"

    /// 多选导出先打包再分享的根目录（`ExportPacker`）。
    public static let exportPack = "\(prefix)Export"
}
