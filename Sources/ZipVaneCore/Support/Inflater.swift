import Foundation
import ZipVaneL10n
import Compression

/// DEFLATE decoder built on Apple's Compression framework. `COMPRESSION_ZLIB`
/// here means a *raw* deflate stream, which is exactly what ZIP stores and what
/// sits inside a GZIP member after its 10+ byte header.
enum Inflater {

    struct Source {
        let next: () throws -> Data?
    }

    /// Streaming inflate: pulls compressed chunks from `next` until it returns
    /// `nil`, pushes decompressed bytes into `sink`. Memory stays flat no matter
    /// how large the entry is.
    ///
    /// Note: the trailing bytes of a stream are **not** reported back — Apple's
    /// `compression_stream` counts the whole buffer as consumed at `END`. GZIP
    /// needs that boundary (trailer / next member), so it uses `RawInflater`
    /// (direct zlib) instead.
    static func inflate(next: () throws -> Data?, sink: (Data) throws -> Void) throws {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 0x1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 0x1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ArchiveError.unsupportedFeature(L10n.tr("无法初始化解压器"))
        }
        defer { compression_stream_destroy(&stream) }

        var output = [UInt8](repeating: 0, count: 256 * 1024)

        while true {
            guard let chunk = try next(), !chunk.isEmpty else { break }
            var reachedEnd = false
            try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                stream.src_ptr = base
                stream.src_size = chunk.count
                while true {
                    var status: compression_status = COMPRESSION_STATUS_OK
                    var produced = 0
                    var piece: Data?
                    output.withUnsafeMutableBytes { out in
                        stream.dst_ptr = out.bindMemory(to: UInt8.self).baseAddress!
                        stream.dst_size = out.count
                        status = compression_stream_process(&stream, 0)
                        produced = out.count - stream.dst_size
                        // 直接按指针拷贝一次；用数组切片再转 Data 会多一次分配。
                        if produced > 0 { piece = Data(bytes: out.baseAddress!, count: produced) }
                    }
                    if let piece { try sink(piece) }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("DEFLATE 数据无效"))
                    }
                    if status == COMPRESSION_STATUS_END {
                        reachedEnd = true
                        return
                    }
                    // Input consumed and the output buffer was not filled: the
                    // decoder needs more input before it can emit anything.
                    if stream.src_size == 0 && produced < output.count { return }
                }
            }
            if reachedEnd { return }
        }

        // No more input: flush whatever is pending in the decoder window.
        while true {
            var status: compression_status = COMPRESSION_STATUS_OK
            var produced = 0
            var piece: Data?
            output.withUnsafeMutableBytes { out in
                stream.dst_ptr = out.bindMemory(to: UInt8.self).baseAddress!
                stream.dst_size = out.count
                status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                produced = out.count - stream.dst_size
                if produced > 0 { piece = Data(bytes: out.baseAddress!, count: produced) }
            }
            if let piece { try sink(piece) }
            if status == COMPRESSION_STATUS_ERROR {
                throw ArchiveError.corruptArchive(reason: L10n.tr("DEFLATE 数据不完整"))
            }
            if status == COMPRESSION_STATUS_END || produced == 0 { return }
        }
    }

    static func inflate(data: Data) throws -> Data {
        var offset = 0
        var result = Data()
        try inflate(next: {
            guard offset < data.count else { return nil }
            let end = min(offset + 128 * 1024, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }, sink: { result.append($0) })
        return result
    }

    static func inflate(source: FileSource) throws -> Data {
        var result = Data()
        try inflate(next: { try source.read(upTo: 128 * 1024) }, sink: { result.append($0) })
        return result
    }
}
