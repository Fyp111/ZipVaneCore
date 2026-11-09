import CZlib
import Foundation
import ZipVaneL10n

/// Raw DEFLATE *encoder*, the mirror image of `Inflater`.
///
/// Apple's Compression framework has no level knob, so the encoder rides on the
/// system zlib through `CZlib` (windowBits −15 = raw deflate: no zlib header,
/// no checksum, which is what a ZIP method-8 payload and a GZIP body carry).
/// Streams are driven from here in 256 KB steps so a multi-gigabyte TAR never
/// has to live in memory.
///
/// `level` is zlib's 1...9. The UI's three "压缩方式" presets map onto it in
/// `CompressionMode.deflateLevel`; 6 (zlib's default) is the balanced one.
enum Deflater {

    private static let bufferSize = 256 * 1024

    /// Streaming compress: pulls plaintext from `next` until it returns `nil`,
    /// pushes compressed bytes into `sink`, then flushes the final block.
    static func deflate(
        level: Int32 = 6,
        next: () throws -> Data?,
        sink: (Data) throws -> Void
    ) throws {
        guard let stream = zv_deflate_open(level) else {
            throw ArchiveError.unsupportedFeature(L10n.tr("无法初始化压缩器"))
        }
        defer { zv_deflate_close(stream) }

        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { output.deallocate() }

        /// One `deflate` round trip. Returns `(consumed, produced, done)`.
        func step(_ input: UnsafePointer<UInt8>?, _ count: Int, finish: Bool) throws -> (Int, Int, Bool) {
            var produced = 0
            var done: Int32 = 0
            if let input {
                var offset = 0
                // A single call may stop before consuming everything when the
                // output buffer fills; keep feeding the remainder of this chunk.
                repeat {
                    var consumed = 0
                    let status = zv_deflate_step(
                        stream,
                        input.advanced(by: offset),
                        count - offset,
                        finish ? 1 : 0,
                        output,
                        bufferSize,
                        &consumed,
                        &produced,
                        &done
                    )
                    if status != 0 { throw ArchiveError.io(L10n.tr("DEFLATE 压缩失败")) }
                    offset += consumed
                    if produced > 0 { try sink(Data(bytes: output, count: produced)) }
                    if finish, done == 1 { return (offset, produced, true) }
                    if consumed == 0 && produced == 0 { break }
                } while offset < count
                return (offset, produced, done == 1)
            }

            // Finish pass: keep draining until zlib reports the stream end.
            while true {
                let status = zv_deflate_step(stream, nil, 0, 1, output, bufferSize, nil, &produced, &done)
                if status != 0 { throw ArchiveError.io(L10n.tr("DEFLATE 压缩失败")) }
                if produced > 0 { try sink(Data(bytes: output, count: produced)) }
                if done == 1 { return (0, produced, true) }
                // No output and no end marker: zlib stalled, do not report a
                // truncated stream as success.
                if produced == 0 { throw ArchiveError.io(L10n.tr("DEFLATE 压缩失败")) }
            }
        }

        while let chunk = try next(), !chunk.isEmpty {
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                _ = try step(base, chunk.count, finish: false)
            }
        }

        _ = try step(nil, 0, finish: true)
    }

    static func compress(_ data: Data, level: Int32 = 6) throws -> Data {
        var offset = 0
        var result = Data()
        try deflate(level: level, next: {
            guard offset < data.count else { return nil }
            let end = min(offset + 128 * 1024, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }, sink: { result.append($0) })
        return result
    }

    /// Compresses a file into another file, so multi-gigabyte inputs never have
    /// to fit in memory. Returns the compressed byte count.
    @discardableResult
    static func compress(fileAt source: URL, to destination: URL, level: Int32 = 6) throws -> Int64 {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        var written: Int64 = 0
        try deflate(level: level, next: {
            try reader.read(upToCount: bufferSize)
        }, sink: { chunk in
            try writer.write(contentsOf: chunk)
            written += Int64(chunk.count)
        })
        return written
    }
}
