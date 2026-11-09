import Foundation
import ZipVaneL10n

/// 全仓唯一的文件大小/时间格式化入口。`ByteCountFormatter`、相对时间等
/// 只允许在这里出现，任何包需要格式化都引 `ZipVaneCore` 用这一个。
public enum FileSizeFormat {

    /// 复用的格式化器。
    ///
    /// `ByteCountFormatter.string(fromByteCount:)` 这个静态便捷方法每次都会
    /// **新建**一个格式化器，`DateFormatter()` 更贵（要建 ICU 格式对象）。
    /// 列表里每行、每次重绘都要格式化一次，随手 new 出来的开销足以让长按
    /// 抬起、列表重排那一下掉帧。这里只建一次，用锁串起来（这些类型不是
    /// 线程安全的，而解压/统计又在后台线程调用）。
    private final class Formatters: @unchecked Sendable {
        private let lock = NSLock()

        private let bytes: ByteCountFormatter = {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return formatter
        }()

        private var days: [String: DateFormatter] = [:]
        private lazy var dateTime: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter
        }()

        func bytes(_ value: Int64) -> String {
            lock.lock()
            defer { lock.unlock() }
            return bytes.string(fromByteCount: max(0, value))
        }

        /// `pattern` 只有 `MM-dd` / `yyyy-MM-dd` 两种，按 pattern 各缓存一份。
        func day(_ date: Date, pattern: String) -> String {
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let cached = days[pattern] {
                formatter = cached
            } else {
                let made = DateFormatter()
                made.locale = Locale(identifier: "zh_CN")
                made.dateFormat = pattern
                days[pattern] = made
                formatter = made
            }
            return formatter.string(from: date)
        }

        func dateTime(_ date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return dateTime.string(from: date)
        }
    }

    private static let formatters = Formatters()

    /// Byte formatting shared by the models and the UI. `ByteCountFormatter`
    /// speaks the platform's own units, which is what users expect in a file list.
    public static func text(_ value: Int64) -> String {
        formatters.bytes(value)
    }

    public static func text(_ value: Int) -> String {
        text(Int64(value))
    }

    /// Human size plus the exact byte count, e.g. `1.2 MB（1,258,291 字节）`.
    /// Small values are already exact from `text(_:)`, so no parenthetical.
    /// 注意：千位分隔串已经是 String，格式符必须用 `%@`——传给 `%lld` 会
    /// 读到垃圾字节，屏幕上出现天文数字负值。
    public static func detailed(_ value: Int64) -> String {
        let readable = text(value)
        guard value >= 1024 else { return readable }
        let bytes = value.formatted(.number) // 跟随系统的千位分隔（中文环境为 ,）。
        return L10n.tr("%@（%@ 字节）", readable, bytes)
    }

    /// Short relative timestamp: "刚刚", "3 分钟前", "昨天", "2026-10-20".
    public static func relative(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return L10n.tr("刚刚") }
        if seconds < 3_600 { return L10n.tr("%lld 分钟前", Int(seconds / 60)) }
        if calendar.isDateInToday(date) { return L10n.tr("%lld 小时前", Int(seconds / 3_600)) }
        if calendar.isDateInYesterday(date) { return L10n.tr("昨天") }
        let days = Int(seconds / 86_400)
        if days < 7 { return L10n.tr("%lld 天前", days) }
        let pattern = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            ? "MM-dd"
            : "yyyy-MM-dd"
        return formatters.day(date, pattern: pattern)
    }

    /// 完整时间戳（预览信息页的「修改时间」）：跟随系统区域的中/短格式。
    public static func dateTime(_ date: Date) -> String {
        formatters.dateTime(date)
    }
}
