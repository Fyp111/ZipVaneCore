import CZlib
import Foundation
import ZipVaneL10n

/// 原始 DEFLATE 解码器（走系统 zlib，而不是 Compression framework）。
///
/// 存在的理由只有一个：**必须知道 deflate 流在哪里结束**。
/// Apple 的 `compression_stream` 在 END 时把整个输入缓冲区记为已消费，调用方
/// 拿不到「还剩多少字节」——而 GZIP 的尾部校验（CRC32/ISIZE）和下一个成员
/// 的头就紧跟在流末尾。zlib 的 `inflate` 停在 `Z_STREAM_END` 且不动 `avail_in`，
/// 边界是精确的，所以 GZIP 走这条路径，ZIP 条目仍用 `Inflater`。
enum RawInflater {

    private static let bufferSize = 256 * 1024

    /// 解压**一个** deflate 流，返回被 `next` 读进来、但属于该流之后的数据。
    ///
    /// - Throws: 数据非法或流被截断（`next` 耗尽仍未见到 END）。
    @discardableResult
    static func inflate(next: () throws -> Data?, sink: (Data) throws -> Void) throws -> Data {
        guard let stream = zv_inflate_open() else {
            throw ArchiveError.unsupportedFeature(L10n.tr("无法初始化解压器"))
        }
        defer { zv_inflate_close(stream) }

        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { output.deallocate() }

        while let chunk = try next(), !chunk.isEmpty {
            var leftover = Data()
            var finished = false
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var offset = 0
                // 输出缓冲区满时 zlib 会停下，剩下的输入要再喂一遍。
                while offset < chunk.count {
                    var consumed = 0
                    var produced = 0
                    var done: Int32 = 0
                    let status = zv_inflate_step(
                        stream,
                        base.advanced(by: offset),
                        chunk.count - offset,
                        output,
                        bufferSize,
                        &consumed,
                        &produced,
                        &done
                    )
                    if status != 0 {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("DEFLATE 数据无效"))
                    }
                    if produced > 0 {
                        try sink(Data(bytes: output, count: produced))
                    }
                    offset += consumed
                    if done == 1 {
                        finished = true
                        if offset < chunk.count {
                            leftover = Data(bytes: base.advanced(by: offset), count: chunk.count - offset)
                        }
                        break
                    }
                    // 一个字节都吃不下、也没吐出东西：zlib 卡住了（流被截断）。
                    if consumed == 0 && produced == 0 {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("DEFLATE 数据不完整"))
                    }
                }
            }
            if finished { return leftover }
        }

        throw ArchiveError.corruptArchive(reason: L10n.tr("DEFLATE 数据不完整"))
    }
}
