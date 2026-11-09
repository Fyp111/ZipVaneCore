import Foundation

/// GZIP writer: a 10-byte header, a raw deflate stream and an 8-byte trailer
/// carrying CRC32 and the input size modulo 2^32.
///
/// `.tar.gz` is produced by writing the TAR first and gzipping it in a second
/// pass — that keeps both writers streaming instead of buffering a whole archive.
enum GzipWriter {

    @discardableResult
    static func compress(
        fileAt source: URL,
        to destination: URL,
        modificationDate: Date = Date(),
        level: Int32 = 6
    ) throws -> Int64 {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var header = Data([0x1F, 0x8B, 0x08, 0x00])
        var mtime = UInt32(truncatingIfNeeded: Int64(modificationDate.timeIntervalSince1970))
        withUnsafeBytes(of: &mtime) { header.append(contentsOf: $0) }
        header.append(contentsOf: [0x00, 0x03])   // XFL, OS = Unix

        var written = try write(header, to: output)
        var crc: UInt32 = 0
        var size: UInt64 = 0

        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        // CRC32 / ISIZE 按**明文**算：尾部这两个字段描述的是解压后的数据。
        // 以前它们累加在 sink（压缩后字节）里，产出的每个 .gz 都被系统
        // `gzip -t` 判 crc error，镜像外全是坏文件。
        try Deflater.deflate(level: level, next: {
            guard let chunk = try input.read(upToCount: 256 * 1024) else { return nil }
            crc = CRC32.update(crc, with: chunk)
            size &+= UInt64(chunk.count)
            return chunk
        }, sink: { chunk in
            written += try write(chunk, to: output)
        })

        var trailer = Data()
        var crcLE = crc
        var sizeLE = UInt32(truncatingIfNeeded: size)
        withUnsafeBytes(of: &crcLE) { trailer.append(contentsOf: $0) }
        withUnsafeBytes(of: &sizeLE) { trailer.append(contentsOf: $0) }
        written += try write(trailer, to: output)

        return written
    }

    static func compress(_ data: Data, modificationDate: Date = Date()) throws -> Data {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneGzip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }

        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temp)
        try handle.write(contentsOf: data)
        try handle.close()

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneGzipOut-\(UUID().uuidString).gz")
        defer { try? FileManager.default.removeItem(at: out) }
        try compress(fileAt: temp, to: out, modificationDate: modificationDate)
        return try Data(contentsOf: out)
    }

    private static func write(_ data: Data, to handle: FileHandle) throws -> Int64 {
        try handle.write(contentsOf: data)
        return Int64(data.count)
    }
}
