import Foundation

/// 面向用户文案的文本整形工具。
///
/// 压缩包里的条目名完全由包作者控制——故意造一个 250 字符的文件名很容易，
/// 而错误弹窗 / 警告列表直接内嵌条目名时，一行文案会被撑成十几行屏幕。
/// 所有把 `entry.path` 之类外部来源的字符串拼进用户可见文案的地方都走这里。
public enum TextClamp {

    /// 把超长名称截成「前段…后段」：文件名往往两头都有信息量（前缀是语义、
    /// 后缀是扩展名），默认 64 个字符（约一行）。
    public static func name(_ text: String, limit: Int = 64) -> String {
        guard text.count > limit, limit >= 12 else { return text }
        let head = limit - 8
        let headText = String(text.prefix(head))
        let tailText = String(text.suffix(6))
        return "\(headText)…\(tailText)"
    }
}
