import Foundation
import ZipVaneFoundation

/// 解压落盘的路径布局：决定还原出来的东西「要不要多套一层」「顶层文件夹
/// 叫什名」。
///
/// 总原则：**包内结构原样还原，不额外加层**。压的是文件夹就该得到文件夹，
/// 压的是散文件就该得到散文件。只有一种情况必须兜一层——**混装**（顶层既有
/// 文件夹又有散文件），否则文件夹和散文件一起摊在当前目录，用户看到的是
/// 「文件怎么散落一地」。macOS 的归档实用工具也是这么处理混装包的。
///
/// 另有一个用户开关「自动生成目录」（`ExtractOptions.wrapInFolder`）：打开后
/// 不管包内结构如何都收进一个目录，见 `ExtractionAutoFolder`。
///
/// 撞名处理（默认「保留两者」策略）：
/// - 顶层文件夹在目标里已存在（压缩完原地解压几乎必然如此）→ 整个文件夹改到
///   「照片 2」里还原，不再把副本一件件塞回原文件夹；
/// - 混装包要套的那层包名已存在 → 同样另找名字；
/// - 「覆盖 / 跳过」是用户明确要求原地处理，那时不给顶层文件夹改道，
///   混装包的兜底目录也直接复用。
struct ExtractionLayout {

    /// 顶层文件夹改名表：`["照片": "照片 2"]`。
    let remap: [String: String]
    /// 混装包要多套的那一层（包名），`nil` 表示不加层。
    let wrapper: String?

    static let none = ExtractionLayout(remap: [:], wrapper: nil)

    /// 按需计算布局。纯查询，不建目录——目录由写入器落盘时创建。
    static func make(
        entries: [ArchiveEntry],
        destination: URL,
        options: ExtractOptions,
        fileManager: FileManager = .default
    ) -> ExtractionLayout {
        // 单流格式（gz/xz/…）本来就是一个文件，flatten 更是直接铺开。
        guard !entries.isEmpty, !options.flatten else { return .none }

        var roots: [String] = []
        var seen = Set<String>()
        var folders = Set<String>()
        for entry in entries {
            let trimmed = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            let parts = trimmed.split(separator: "/", maxSplits: 1)
            guard let first = parts.first else { continue }
            let root = String(first)
            if seen.insert(root).inserted { roots.append(root) }
            // 有目录条目、或这条路径还在更深一层 → 顶层这一项是文件夹。
            if entry.isDirectory || parts.count > 1 { folders.insert(root) }
        }
        guard !roots.isEmpty else { return .none }

        // 设置里的「自动生成目录」：产物统一收进一个以包名命名的目录。
        // 包内本来就只剩「名字正是这个包名」的唯一顶层文件夹时，产物已经是
        // 那个目录，不再多套一层。开关关闭时整段不参与，落盘与旧行为一致。
        if options.wrapInFolder, let container = options.containerName,
           !ExtractionAutoFolder.alreadySingleFolder(
               roots: roots, folders: folders, container: container) {
            return ExtractionLayout(
                remap: [:],
                wrapper: resolvedContainer(
                    container,
                    in: destination,
                    options: options,
                    fileManager: fileManager
                )
            )
        }

        // 混装：顶层既有文件夹又有散文件 → 用包名兜一层。
        if !folders.isEmpty, folders.count < roots.count {
            guard let container = options.containerName else {
                // 没有包名可用时不猜，宁可平铺也不凭空造名字。
                return .none
            }
            return ExtractionLayout(
                remap: [:],
                wrapper: resolvedContainer(
                    container,
                    in: destination,
                    options: options,
                    fileManager: fileManager
                )
            )
        }

        // 其余情况不加层，只给撞名的顶层文件夹各找一个新名字。
        guard options.overwrite == .rename else { return .none }
        var remap: [String: String] = [:]
        for root in roots where folders.contains(root) {
            guard fileManager.fileExists(atPath: destination.appendingPathComponent(root).path) else {
                continue
            }
            remap[root] = uniqueName(for: root, in: destination, fileManager: fileManager)
        }
        return ExtractionLayout(remap: remap, wrapper: nil)
    }

    /// 把包内相对路径换成最终落盘路径。
    func map(_ relative: String) -> String {
        var path = relative
        if !remap.isEmpty,
           let first = path.split(separator: "/", maxSplits: 1).first,
           let renamed = remap[String(first)] {
            path = renamed + path.dropFirst(first.count)
        }
        if let wrapper {
            return wrapper + "/" + path
        }
        return path
    }

    /// 混装包的兜底目录名：保留两者时另找名字，覆盖/跳过时复用已有目录。
    private static func resolvedContainer(
        _ name: String,
        in directory: URL,
        options: ExtractOptions,
        fileManager: FileManager
    ) -> String {
        let exists = fileManager.fileExists(atPath: directory.appendingPathComponent(name).path)
        guard exists, options.overwrite == .rename else { return name }
        return uniqueName(for: name, in: directory, fileManager: fileManager)
    }

    /// 「照片」→「照片 2」→「照片 3」…，与文件重名规则保持一致。
    private static func uniqueName(
        for name: String,
        in directory: URL,
        fileManager: FileManager
    ) -> String {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var index = 2
        while index < 10_000 {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !fileManager.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
                return candidate
            }
            index += 1
        }
        return name
    }
}
