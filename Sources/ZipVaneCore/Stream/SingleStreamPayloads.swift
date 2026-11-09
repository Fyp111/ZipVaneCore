import Foundation
import ZipVaneFoundation

/// Adapts the Zstandard frame decoder to the single-stream container flow.
struct ZSTDPayloadDecoder: PayloadDecoder {
    let tarFormat: ArchiveFormat = .tar
    let singleFormat: ArchiveFormat = .zstd

    func singleEntry(for url: URL) throws -> (name: String, date: Date?) {
        (PayloadDecoderSupport.defaultName(for: url, stripping: [".zst", ".zstd"]), nil)
    }

    func decode(url: URL, to destination: URL) throws {
        try ZSTDDecoder.decode(url: url, to: destination)
    }
}

/// Adapts the LZ4 frame decoder to the single-stream container flow.
struct LZ4PayloadDecoder: PayloadDecoder {
    let tarFormat: ArchiveFormat = .tar
    let singleFormat: ArchiveFormat = .lz4

    func singleEntry(for url: URL) throws -> (name: String, date: Date?) {
        (PayloadDecoderSupport.defaultName(for: url, stripping: [".lz4"]), nil)
    }

    func decode(url: URL, to destination: URL) throws {
        try LZ4FrameDecoder.decode(url: url, to: destination)
    }
}

enum PayloadDecoderSupport {
    static func defaultName(for url: URL, stripping suffixes: [String]) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        for suffix in suffixes where lower.hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return name + ".out"
    }
}
