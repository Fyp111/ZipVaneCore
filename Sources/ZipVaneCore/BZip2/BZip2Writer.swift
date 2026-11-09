import Foundation
import ZipVaneL10n

/// BZIP2 packing on top of the system libbz2 (available on iOS and macOS).
///
/// The stream API is used so a multi-gigabyte TAR never has to live in memory:
/// blocks are fed through `BZ2_bzCompress` until `BZ_FINISH` reports
/// `BZ_STREAM_END`. Output is a plain `.bz2` file — pair it with a TAR for
/// `.tar.bz2`, exactly like `GzipWriter` does for `.tar.gz`.
enum BZip2Writer {

    private static let defaultBlockSize100k: Int32 = 9   // best ratio
    private static let workFactor: Int32 = 30     // libbz2 default

    // bz_stream layout mirrors bzlib.h; declared by hand so no C target and no
    // module import is needed — the symbols come from the linked libbz2.
    struct Stream {
        var nextIn: UnsafeMutablePointer<UInt8>? = nil
        var availIn: UInt32 = 0
        var totalInLo: UInt32 = 0
        var totalInHi: UInt32 = 0
        var nextOut: UnsafeMutablePointer<UInt8>? = nil
        var availOut: UInt32 = 0
        var totalOutLo: UInt32 = 0
        var totalOutHi: UInt32 = 0
        var state: UnsafeMutableRawPointer? = nil
        var alloc: UnsafeMutableRawPointer? = nil
        var free: UnsafeMutableRawPointer? = nil
        var opaque: UnsafeMutableRawPointer? = nil
    }

    @_silgen_name("BZ2_bzCompressInit")
    static func bzCompressInit(_ stream: UnsafeMutablePointer<Stream>, _ blockSize100k: Int32, _ verbosity: Int32, _ workFactor: Int32) -> Int32
    @_silgen_name("BZ2_bzCompress")
    static func bzCompress(_ stream: UnsafeMutablePointer<Stream>, _ action: Int32) -> Int32
    @_silgen_name("BZ2_bzCompressEnd")
    static func bzCompressEnd(_ stream: UnsafeMutablePointer<Stream>) -> Int32

    private static let bzRun: Int32 = 0
    private static let bzFinish: Int32 = 2   // BZ_FINISH — 4 is the BZ_STREAM_END *status*
    private static let bzOk: Int32 = 0
    private static let bzRunOk: Int32 = 1
    private static let bzFinishOk: Int32 = 3
    private static let bzStreamEnd: Int32 = 4

    /// Streams `source` into a bzip2 file at `destination`. Returns bytes written.
    ///
    /// - Parameter blockSize100k: libbz2 的块大小（100 KB 为单位，1…9）。
    ///   它同时决定 bzip2 头里的 `BZhN` 字节与压缩率/内存占用，7z 与 TAR.BZ2
    ///   的「压缩方式」三档就落在这个参数上。
    @discardableResult
    static func compress(
        fileAt source: URL,
        to destination: URL,
        blockSize100k: Int32 = defaultBlockSize100k
    ) throws -> Int64 {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        let blockSize = min(max(blockSize100k, 1), 9)
        var stream = Stream()
        guard bzCompressInit(&stream, blockSize, 0, workFactor) == bzOk else {
            throw ArchiveError.unsupportedFeature(L10n.tr("BZIP2 编码器初始化失败"))
        }
        defer { _ = bzCompressEnd(&stream) }

        let inCapacity = 128 * 1024
        let outCapacity = 256 * 1024
        let inBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: inCapacity)
        defer { inBuffer.deallocate() }
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outCapacity)
        defer { outBuffer.deallocate() }

        // The output window must be valid before the first BZ_RUN call.
        stream.nextOut = outBuffer
        stream.availOut = UInt32(outCapacity)

        var written: Int64 = 0
        var exhausted = false

        func drain(until: Int32) throws -> Bool {
            while true {
                let status = bzCompress(&stream, until)
                guard status == bzOk || status == bzRunOk || status == bzFinishOk || status == bzStreamEnd else {
                    throw ArchiveError.io(L10n.tr("BZIP2 压缩失败（状态 %@）", String(status)))
                }
                let produced = outCapacity - Int(stream.availOut)
                if produced > 0 {
                    try output.write(contentsOf: Data(bytes: outBuffer, count: produced))
                    written += Int64(produced)
                }
                stream.nextOut = outBuffer
                stream.availOut = UInt32(outCapacity)
                if status == bzStreamEnd { return true }
                // RUN：输入吃完即返回。FINISH：必须循环到 BZ_STREAM_END——
                // 尾部数据超过一个输出缓冲时，BZ_FINISH_OK 之后还有几轮要吐。
                if until == bzRun, stream.availIn == 0 { return false }
            }
        }

        while !exhausted {
            let chunk = try input.read(upToCount: inCapacity) ?? Data()
            if chunk.isEmpty { exhausted = true }
            chunk.withUnsafeBytes { raw in
                if let base = raw.bindMemory(to: UInt8.self).baseAddress {
                    inBuffer.update(from: base, count: raw.count)
                }
                stream.nextIn = inBuffer
                stream.availIn = UInt32(raw.count)
            }
            // The compressed bytes must keep flowing even after the input runs
            // dry — finish the stream instead of dropping the tail.
            if stream.availIn > 0 || !exhausted {
                _ = try drain(until: bzRun)
            }
        }

        stream.nextIn = nil
        stream.availIn = 0
        let finished = try drain(until: bzFinish)
        guard finished else {
            throw ArchiveError.io(L10n.tr("BZIP2 流未正常结束"))
        }
        return written
    }
}
