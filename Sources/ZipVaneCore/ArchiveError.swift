import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// Every failure surfaced by the engine layer is mapped onto this single error
/// type. The app layer turns `errorDescription` / `recoverySuggestion` into a
/// human readable sheet, so wording lives next to the reason instead of being
/// scattered through the UI.
public enum ArchiveError: LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case unreadable(String)
    case unrecognizedFormat
    /// 扩展名说是压缩包，文件头说不是（改名 / 改坏的文件）。
    ///
    /// 文案只给一句「文件已损坏或扩展名错误」：用户面前只有这一个文件，
    /// 点名真实格式反而把弹窗撑成一段说明；到底是改名还是下坏了，让他自己
    /// 判断（预览页/信息面板仍有「实际内容」可以对照）。
    case notAnArchive
    case corruptArchive(reason: String)
    case unsupportedMethod(format: String, method: String)
    case unsupportedFeature(String)
    case passwordRequired
    case wrongPassword
    case entryNotFound(String)
    case pathTraversal(String)
    case notEnoughSpace(required: Int64)
    case cancelled
    case io(String)

    /// Password errors are recoverable: the UI can ask and retry.
    public var requiresPassword: Bool {
        switch self {
        case .passwordRequired, .wrongPassword: return true
        default: return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let name):
            return L10n.tr("找不到文件：%@", TextClamp.name(name))
        case .unreadable(let reason):
            return L10n.tr("无法读取文件：%@", L10n.tr(TextClamp.name(reason)))
        case .unrecognizedFormat:
            return L10n.tr("无法识别的压缩格式")
        case .notAnArchive:
            return L10n.tr("文件已损坏或扩展名错误")
        case .corruptArchive(let reason):
            return L10n.tr("压缩包已损坏：%@", L10n.tr(TextClamp.name(reason)))
        case .unsupportedMethod(let format, let method):
            return L10n.tr("%@ 使用了暂不支持的压缩算法（%@）", format, L10n.tr(method))
        case .unsupportedFeature(let feature):
            return L10n.tr("暂不支持：%@", L10n.tr(feature))
        case .passwordRequired:
            return L10n.tr("该压缩包已加密，需要密码")
        case .wrongPassword:
            return L10n.tr("密码不正确")
        case .entryNotFound(let path):
            return L10n.tr("压缩包内找不到：%@", TextClamp.name(path))
        case .pathTraversal(let path):
            return L10n.tr("检测到不安全的路径：%@", TextClamp.name(path))
        case .notEnoughSpace(let required):
            return L10n.tr("存储空间不足，至少需要 %@", FileSizeFormat.text(required))
        case .cancelled:
            return L10n.tr("解压已取消")
        case .io(let message):
            return L10n.tr("读写失败：%@", L10n.tr(TextClamp.name(message)))
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .passwordRequired, .wrongPassword:
            return L10n.tr("请重新输入正确密码后再试一次。")
        case .unsupportedMethod, .unsupportedFeature:
            return L10n.tr("可以把该压缩包反馈给开发者，后续版本会补充支持。")
        case .notEnoughSpace:
            return L10n.tr("请清理一些空间，或换一个存储位置。")
        case .corruptArchive:
            return L10n.tr("文件可能没有下载完整，尝试重新下载。")
        default:
            return nil
        }
    }

    /// 引擎错误的默认弹窗文案：一句「发生了什么」+ 一句「可以怎么办」。
    ///
    /// **不要直接调用它**——UI 与模型层一律走 `FileErrorPresent.text(for:)`，
    /// 那里统一处理取消 / 文件层错误 / 网络与 Cocoa 域错误，也统一决定哪些
    /// 细节只进日志。这里保留 public 是因为 Kit 的出口需要转调它（Core 不能
    /// 反向依赖 Kit）。R11 门禁只允许 `FileErrorPresent` 引用该属性。
    public var dialogMessage: String {
        [errorDescription, recoverySuggestion]
            .compactMap { $0 }
            .joined(separator: "\n")
    }

    /// Whether one entry failing this way means the whole extraction is doomed.
    ///
    /// A single bad name (too long for the filesystem), an unsupported inner
    /// codec or a corrupt entry should cost that entry only — aborting the run
    /// leaves the user with nothing after waiting for hours. Cancellation, a
    /// wrong password and a full disk are different: every remaining entry
    /// would fail the same way, so the run stops immediately.
    var abortsExtraction: Bool {
        switch self {
        // 整个文件都不是压缩包：再试剩下的条目也没有意义。
        case .cancelled, .passwordRequired, .wrongPassword, .notEnoughSpace, .notAnArchive:
            return true
        default:
            return false
        }
    }
}
