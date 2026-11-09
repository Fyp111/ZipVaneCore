import Foundation
import ZipVaneL10n

/// One file or folder inside an archive. Paths are normalised to forward
/// slashes, never start with `/`, and never contain `.`/`..` segments — the
/// engines sanitise while parsing so the UI can trust what it renders.
public struct ArchiveEntry: Identifiable, Hashable, Sendable {
    public let index: Int
    public let path: String
    public let isDirectory: Bool
    public let uncompressedSize: Int64
    public let compressedSize: Int64
    public let modificationDate: Date?
    public let crc32: UInt32?
    public let isEncrypted: Bool

    /// Target of a symbolic or hard link, when the container stores one.
    ///
    /// Links are listed so the browser shows the same file count the archive
    /// really has, but they are never materialised on disk: a link such as
    /// `data -> /etc` followed by `data/passwd` is a classic escape, and iOS
    /// apps gain nothing from unpacking symlinks. The UI can use this to label
    /// the row and to explain why a file was skipped.
    public let linkTarget: String?

    public var isLink: Bool { linkTarget != nil }

    public init(
        index: Int,
        path: String,
        isDirectory: Bool,
        uncompressedSize: Int64,
        compressedSize: Int64,
        modificationDate: Date? = nil,
        crc32: UInt32? = nil,
        isEncrypted: Bool = false,
        linkTarget: String? = nil
    ) {
        self.index = index
        self.path = path
        self.isDirectory = isDirectory
        self.uncompressedSize = uncompressedSize
        self.compressedSize = compressedSize
        self.modificationDate = modificationDate
        self.crc32 = crc32
        self.isEncrypted = isEncrypted
        self.linkTarget = linkTarget
    }

    public var id: Int { index }

    /// Last path component. For directories the trailing slash is removed.
    public var name: String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return (trimmed as NSString).lastPathComponent
    }

    public var fileExtension: String {
        isDirectory ? "" : (name as NSString).pathExtension.lowercased()
    }

    public var parentPath: String? {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        let parent = (trimmed as NSString).deletingLastPathComponent
        return parent.isEmpty ? nil : parent
    }

    public var depth: Int {
        path.split(separator: "/").count
    }

    /// Directory listing helper used by the browser: direct children of `parent`.
    /// ZIP files may omit explicit directory entries (Python's `zipfile`, for
    /// example, stores only files), so intermediate folders are synthesised
    /// from the paths of deeper entries.
    public static func children(of parent: String?, in entries: [ArchiveEntry]) -> [ArchiveEntry] {
        let prefix = parent.map { $0.hasSuffix("/") ? $0 : $0 + "/" } ?? ""
        var result = entries.filter { $0.parentPath == parent }

        var synthesised = Set<String>()
        for entry in entries {
            let trimmed = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            guard trimmed.hasPrefix(prefix), trimmed.count > prefix.count else { continue }
            let rest = String(trimmed.dropFirst(prefix.count))
            let components = rest.split(separator: "/")
            guard components.count > 1 else { continue } // direct child, already listed
            let name = String(components[0])
            guard synthesised.insert(name).inserted else { continue }
            let folderPath = prefix + name + "/"
            if entries.contains(where: { $0.isDirectory && $0.path == folderPath }) { continue }
            result.append(
                ArchiveEntry(
                    // Synthetic folders must not collide with real entry indices:
                    // the browser uses `id` for `ForEach` identity.
                    index: -(result.count + 1),
                    path: folderPath,
                    isDirectory: true,
                    uncompressedSize: 0,
                    compressedSize: 0
                )
            )
        }
        return result
    }
}

public struct ExtractProgress: Sendable {
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let completedEntries: Int
    public let totalEntries: Int
    public let currentEntry: String?

    public var fraction: Double {
        if totalBytes > 0 {
            return min(1, Double(completedBytes) / Double(totalBytes))
        }
        guard totalEntries > 0 else { return 0 }
        return min(1, Double(completedEntries) / Double(totalEntries))
    }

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
}

public struct ExtractResult: Sendable {
    public let destination: URL
    public let extractedEntries: Int
    public let writtenBytes: Int64
    public let skippedEntries: Int
    public let duration: TimeInterval
    public let warnings: [String]
    /// 本次真正写出的文件。解压产物是还原到公共目录的，`destination` 不再
    /// 代表「这次的结果」，需要精确清单的地方（导出全部）只认这个。
    public let writtenURLs: [URL]

    public init(
        destination: URL,
        extractedEntries: Int,
        writtenBytes: Int64,
        skippedEntries: Int,
        duration: TimeInterval,
        warnings: [String],
        writtenURLs: [URL]
    ) {
        self.destination = destination
        self.extractedEntries = extractedEntries
        self.writtenBytes = writtenBytes
        self.skippedEntries = skippedEntries
        self.duration = duration
        self.warnings = warnings
        self.writtenURLs = writtenURLs
    }
}

public enum OverwritePolicy: String, Sendable, CaseIterable, Identifiable {
    case overwrite
    case rename
    case skip

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overwrite: return L10n.tr("覆盖同名文件")
        case .rename: return L10n.tr("保留两者（自动重命名）")
        case .skip: return L10n.tr("跳过已存在文件")
        }
    }
}

public struct ExtractOptions: Sendable {
    public var password: String?
    public var overwrite: OverwritePolicy
    public var flatten: Bool
    public var verifyChecksum: Bool
    /// 包名（不含扩展名）。混合结构的包要套一层目录时用它取名；
    /// `Archive.extractSync` 会从包的文件名补上，调用方一般不用管。
    public var containerName: String?
    /// 「自动生成目录」：不管包内是什么结构，产物都收进一个以包名命名的
    /// 目录（包内已经只剩唯一一个顶层文件夹时不再多套一层）。
    /// 默认关闭——关闭时这段逻辑完全不参与，落盘结果与既有行为一致。
    /// 判定在 `ExtractionAutoFolder`。
    public var wrapInFolder: Bool

    public init(
        password: String? = nil,
        overwrite: OverwritePolicy = .rename,
        flatten: Bool = false,
        verifyChecksum: Bool = true,
        containerName: String? = nil,
        wrapInFolder: Bool = false
    ) {
        self.password = password
        self.overwrite = overwrite
        self.flatten = flatten
        self.verifyChecksum = verifyChecksum
        self.containerName = containerName
        self.wrapInFolder = wrapInFolder
    }
}
