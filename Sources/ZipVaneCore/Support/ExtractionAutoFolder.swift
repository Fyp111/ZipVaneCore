import Foundation

/// 「自动生成目录」：设置里打开后，一次解压的产物统一收进**一个**目录，
/// 首页不会因为一个包摊出好几行。
///
/// 刻意做成独立的一小块，和 `ExtractionLayout` 的常规规则分开：
/// 只有 `ExtractOptions.wrapInFolder` 为真时才会走到这里，关掉开关就像
/// 这段代码不存在；要整体摘掉这个功能，删掉本文件与那个字段即可。
/// 目录名的撞名处理沿用 `ExtractionLayout` 的既有规则，不另起一套。
enum ExtractionAutoFolder {

    /// 包内是否已经就是「以包名命名的那个目录」。
    ///
    /// 只有**唯一一个顶层文件夹、且名字和包名一致**时才算数（`项目备份.zip`
    /// 里就是 `项目备份/…`）：产物本身已经是那个目录，再套一层会得到
    /// `项目备份/项目备份/…`。
    ///
    /// 其余一律加层：散文件、多顶层、混装，以及「唯一文件夹但名字不同」
    /// （`备份.zip` 里只有 `2024/`）——用户要的是一个以包名命名的目录。
    static func alreadySingleFolder(
        roots: [String],
        folders: Set<String>,
        container: String
    ) -> Bool {
        guard roots.count == 1, let root = roots.first, folders.contains(root) else {
            return false
        }
        // 大小写/重音差异仍是「同一个名字」，不必叠一层看着一样的目录。
        return root.compare(container, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
