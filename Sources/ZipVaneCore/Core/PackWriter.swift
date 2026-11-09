import Foundation

/// Contract every packing format implements. `ArchiveWriter` owns the
/// filesystem walking, path sanitising and progress; a writer only knows how to
/// serialise one entry at a time.
protocol PackWriter: AnyObject {
    var entryCount: Int { get }
    var uncompressedBytes: Int64 { get }
    var archiveBytes: Int64 { get }

    func addFile(at url: URL, path: String, modificationDate: Date) throws
    func addData(_ data: Data, path: String, modificationDate: Date) throws
    func addDirectory(path: String, modificationDate: Date) throws
    func finish() throws
}

enum PackPath {
    /// Normalises a caller supplied path: forward slashes, no leading slash, no
    /// `..`, no empty components. Returns `nil` for anything unsafe.
    static func sanitize(_ raw: String) -> String? {
        PathSanitizer.sanitize(raw.replacingOccurrences(of: "\\", with: "/"))
    }
}
