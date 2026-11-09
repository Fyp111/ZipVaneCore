import Foundation
import ZipVaneFoundation

/// A read-only view of an archive's directory tree, built once per open.
///
/// The browser used to re-filter and re-sort the whole entry list inside
/// `body`, and `ArchiveEntry.children(of:in:)` re-scanned everything on every
/// render. On a 50k-entry archive that is seconds of main-thread work per tap.
/// This index turns each of those passes into a dictionary lookup.
public struct ArchiveEntryIndex: Sendable {

    public let entries: [ArchiveEntry]
    public let fileCount: Int
    public let directoryCount: Int
    public let totalUncompressedSize: Int64
    public let isEncrypted: Bool

    /// Children keyed by parent path; `""` is the archive root.
    private let childrenByParent: [String: [ArchiveEntry]]
    /// Lowercased names kept alongside the entry for fast in-archive search.
    private let searchRows: [(entry: ArchiveEntry, key: String)]

    public init(entries: [ArchiveEntry]) {
        self.entries = entries
        self.fileCount = entries.reduce(0) { $0 + ($1.isDirectory ? 0 : 1) }
        self.directoryCount = entries.count - fileCount
        self.totalUncompressedSize = entries.totalUncompressedSize
        self.isEncrypted = entries.contains { $0.isEncrypted }

        var buckets: [String: [ArchiveEntry]] = [:]
        var knownDirectories = Set<String>()
        for entry in entries where entry.isDirectory {
            knownDirectories.insert(Self.normalized(entry.path))
        }

        // ZIP writers such as Python's `zipfile` store files only, so any folder
        // that never got its own entry has to be materialised from the paths.
        var synthesized = Set<String>()
        func materialize(_ directory: String) {
            guard !directory.isEmpty,
                  !knownDirectories.contains(directory),
                  synthesized.insert(directory).inserted else { return }
            let parent = (directory as NSString).deletingLastPathComponent
            let folder = ArchiveEntry(
                index: -synthesized.count,
                path: directory + "/",
                isDirectory: true,
                uncompressedSize: 0,
                compressedSize: 0
            )
            buckets[parent, default: []].append(folder)
        }

        for entry in entries {
            let path = Self.normalized(entry.path)
            let parent = (path as NSString).deletingLastPathComponent
            var ancestor = parent
            while !ancestor.isEmpty {
                materialize(ancestor)
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            buckets[parent, default: []].append(entry)
        }

        self.childrenByParent = buckets.mapValues { list in
            list.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        self.searchRows = entries.map { ($0, $0.name.lowercased()) }
    }

    /// Direct children of `parent` (`nil` = archive root), folders first.
    public func children(of parent: String?) -> [ArchiveEntry] {
        childrenByParent[parent.map(Self.normalized) ?? ""] ?? []
    }

    /// Name search across the whole archive, sorted by name.
    public func search(_ query: String) -> [ArchiveEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return searchRows
            .filter { $0.key.contains(needle) }
            .map(\.entry)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func normalized(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
