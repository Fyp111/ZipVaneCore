import Foundation
import ZipVaneL10n
import Compression

/// XZ packing on top of Apple's `COMPRESSION_LZMA`, which — unlike what the
/// constant name suggests — emits a complete **XZ container** (stream header
/// `FD 37 7A 58 5A 00`, LZMA2 block, index, footer). That is exactly the format
/// our `XZDecoder` reads, so `.tar.xz` comes for free.
///
/// The check type is "none" and the block properties come from libcompression;
/// both are whatever the encoder writes, and every XZ reader handles them.
enum XzWriter {

    /// Streams `source` into an .xz file at `destination`. Returns bytes written.
    @discardableResult
    static func compress(fileAt source: URL, to destination: URL) throws -> Int64 {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        let dstCapacity = 1 << 18
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dst.deallocate() }

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZMA)
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw ArchiveError.unsupportedFeature(L10n.tr("XZ 编码器初始化失败"))
        }
        defer { compression_stream_destroy(&stream) }
        stream.dst_ptr = dst
        stream.dst_size = dstCapacity

        var written: Int64 = 0
        // stream.src_ptr points into this buffer between iterations; keeping
        // the last chunk alive here is what makes the pointer valid.
        var keepAlive = Data()
        var exhausted = false

        while true {
            if stream.src_size == 0 && !exhausted {
                let chunk = try input.read(upToCount: 128 * 1024) ?? Data()
                if chunk.isEmpty {
                    exhausted = true
                } else {
                    keepAlive = chunk
                    chunk.withUnsafeBytes { raw in
                        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                        stream.src_ptr = base
                        stream.src_size = raw.count
                    }
                }
            }

            // COMPRESSION_STREAM_FINALIZE == 1 (imported enum value).
            let flags: Int32 = exhausted ? 1 : 0
            let status = compression_stream_process(&stream, flags)
            guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else {
                throw ArchiveError.io(L10n.tr("XZ 压缩失败"))
            }
            let produced = dstCapacity - stream.dst_size
            if produced > 0 {
                try output.write(contentsOf: Data(bytes: dst, count: produced))
                written += Int64(produced)
            }
            stream.dst_ptr = dst
            stream.dst_size = dstCapacity
            if status == COMPRESSION_STATUS_END { break }
        }
        _ = keepAlive
        return written
    }
}
