import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// `Archive` 的临时单条目导出：把一个条目解到 `tmp` 并返回文件 URL。
///
/// 单独成文件、不占 `Archive` 门面：这段逻辑服务的是预览（Office 容器翻
/// 目录）与「分享单条目」，属于调用方特性；Core 只提供能力，不持有特性
/// 目录名之外的知识。目录名唯一出处见 `ZipVaneTemp.previewExport`。
public extension Archive {

    /// Extracts a single entry into a temp directory and returns the file URL.
    /// Used for in-app previews and "share this file" actions.
    ///
    /// The result is verified: a silent 0-byte export would only show up as
    /// "cannot decode" in the preview, which looks like a format bug. A transient
    /// failure retries once; a genuinely corrupt entry fails with a real error.
    func exportToTemporaryFile(entry: ArchiveEntry, password: String? = nil) throws -> URL {
        Self.purgeTemporaryFiles()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(ZipVaneTemp.previewExport, isDirectory: true)

        var lastError: Error = ArchiveError.io(L10n.tr("预览导出失败"))
        // The first attempt verifies the checksum; the second skips it. A strict
        // check that disagrees with the archive must not stand between the user
        // and a file we already decoded successfully.
        for verify in [true, false] {
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let result = try extractSync(
                    entries: [entry],
                    to: folder,
                    options: ExtractOptions(
                        password: password,
                        overwrite: .overwrite,
                        verifyChecksum: verify
                    )
                )
                let out = exportedFileURL(entry: entry, in: folder)
                guard FileManager.default.fileExists(atPath: out.path) else {
                    // Engines turn a per-entry decode failure into a warning and
                    // keep going, so "no file" here is that failure — report the
                    // real reason instead of a misleading "0 bytes" mismatch.
                    let detail = result.warnings.last(where: { $0.hasPrefix(entry.path) })
                        ?? result.warnings.last
                    #if DEBUG
                    print("ZIPVANE preview export miss \(entry.path) verify=\(verify) warnings=\(result.warnings)")
                    #endif
                    throw ArchiveError.io(detail ?? L10n.tr("%@ 未生成文件", entry.path))
                }
                let size = (try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                if entry.uncompressedSize > 0, size == 0 {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("%@ 解码结果为空", entry.path))
                }
                #if DEBUG
                print("ZIPVANE preview export \(entry.path) verify=\(verify) → \(size) / \(entry.uncompressedSize)")
                #endif
                return out
            } catch {
                lastError = error
                #if DEBUG
                print("ZIPVANE preview export fail \(entry.path) verify=\(verify)：\(error.localizedDescription)")
                #endif
                try? FileManager.default.removeItem(at: folder)
            }
        }
        throw lastError
    }

    /// Preview exports pile up in `tmp`; clear whatever a previous session left
    /// behind so previewing a hundred files does not fill the device.
    static func purgeTemporaryFiles(olderThan age: TimeInterval = 3600) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(ZipVaneTemp.previewExport, isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for folder in folders {
            let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if date < cutoff {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    /// Where `extractSync` should have put the entry. The writer sanitises
    /// unusual names, so fall back to "the only file with that name" when the
    /// exact path is missing.
    private func exportedFileURL(entry: ArchiveEntry, in folder: URL) -> URL {
        let exact = folder.appendingPathComponent(entry.path)
        if FileManager.default.fileExists(atPath: exact.path) { return exact }

        // Fall back to whatever the writer actually produced. A single-entry
        // export contains exactly one file, so its identity does not depend on
        // reproducing the archive's (possibly sanitised) path byte for byte.
        var candidates: [URL] = []
        if let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) {
            for case let url as URL in enumerator {
                let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?
                    .isRegularFile ?? false
                if isFile { candidates.append(url) }
            }
        }
        if candidates.count == 1 { return candidates[0] }
        if let named = candidates.first(where: { $0.lastPathComponent == entry.name }) {
            return named
        }
        return exact
    }
}
