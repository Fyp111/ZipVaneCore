import Foundation
import ZipVaneFoundation

/// XZ (`.xz`, `.txz`, `.tar.xz`) payload.
struct XZPayloadDecoder: PayloadDecoder {

    let tarFormat: ArchiveFormat = .tarXz
    let singleFormat: ArchiveFormat = .xz

    func singleEntry(for url: URL) throws -> (name: String, date: Date?) {
        // The XZ format stores no file name, so the container name is all we have.
        (XZPayloadDecoder.defaultName(for: url), nil)
    }

    func decode(url: URL, to destination: URL) throws {
        try XZDecoder().decode(url: url, to: destination)
    }

    static func defaultName(for url: URL) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        if lower.hasSuffix(".tar.xz") {
            return String(name.dropLast(3))          // keep ".tar"
        }
        if lower.hasSuffix(".txz") {
            return String(name.dropLast(4)) + ".tar"
        }
        if lower.hasSuffix(".xz") {
            return String(name.dropLast(3))
        }
        return name + ".out"
    }
}
