import Foundation
import ZipVaneFoundation

/// BZIP2 (`.bz2`, `.tbz2`, `.tar.bz2`) payload.
struct BZip2PayloadDecoder: PayloadDecoder {

    let tarFormat: ArchiveFormat = .tarBz2
    let singleFormat: ArchiveFormat = .bzip2

    func singleEntry(for url: URL) throws -> (name: String, date: Date?) {
        // BZIP2 records no file name; the container name is the only hint.
        (BZip2PayloadDecoder.defaultName(for: url), nil)
    }

    func decode(url: URL, to destination: URL) throws {
        try BZ2Decoder.decode(url: url, to: destination)
    }

    static func defaultName(for url: URL) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        if lower.hasSuffix(".tar.bz2") {
            return String(name.dropLast(4))          // keep ".tar"
        }
        if lower.hasSuffix(".tbz2") || lower.hasSuffix(".tbz") {
            return String(name.dropLast(5)) + ".tar"
        }
        if lower.hasSuffix(".bz2") {
            return String(name.dropLast(4))
        }
        return name + ".out"
    }
}
