import Foundation
import ZipVaneFoundation

/// Writes 7z archives — the counterpart of `SevenZipEngine`.
///
/// One solid folder carries every file, BZIP2-encoded (coder id 040202) at the
/// block size the caller's compression preset asks for — or Copy when the
/// solid stream does not actually shrink. The header is written plain (never
/// `kEncodedHeader`) with per-substream sizes and CRCs, which is what every
/// reader — ours, 7-Zip, py7zr — needs to split a solid folder back into files.
final class SevenZipWriter: PackWriter {

    private static let bzip2CoderID: [UInt8] = [0x04, 0x02, 0x02]

    private struct PendingFile {
        let url: URL?
        let data: Data?
        let path: String
        let date: Date
    }

    private let url: URL
    /// BZIP2 块大小（×100 KB），来自压缩方式档位；实心流压不小的时候整包
    /// 会退回 Copy 编码器（见 `finish()`），所以这里只存参数、不存决策。
    private let bzip2BlockSize100k: Int32

    private var files: [PendingFile] = []
    private var dirs: [(path: String, date: Date)] = []
    private var openHandles: [FileHandle] = []
    private(set) var entryCount = 0
    private(set) var uncompressedBytes: Int64 = 0
    private(set) var archiveBytes: Int64 = 0

    init(url: URL, options: ArchiveWriteOptions) throws {
        self.url = url
        self.bzip2BlockSize100k = options.compression.bzip2BlockSize100k
    }

    deinit {
        openHandles.forEach { try? $0.close() }
    }

    // MARK: - PackWriter

    func addFile(at fileURL: URL, path: String, modificationDate: Date) throws {
        files.append(PendingFile(url: fileURL, data: nil, path: path, date: modificationDate))
    }

    func addData(_ data: Data, path: String, modificationDate: Date) throws {
        files.append(PendingFile(url: nil, data: data, path: path, date: modificationDate))
    }

    func addDirectory(path: String, modificationDate: Date) throws {
        dirs.append((path, modificationDate))
    }

    func finish() throws {
        // Entry order: files first (they own the substream indices, in pack
        // order), then directories as empty-stream entries.
        let packURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVane7zPack-\(UUID().uuidString).pack")
        defer { try? FileManager.default.removeItem(at: packURL) }

        var unpackSizes: [UInt64] = []
        var crcs: [UInt32] = []

        // Stage every file's bytes back to back, tracking sizes and CRCs; the
        // concatenated stream is what the coder compresses.
        FileManager.default.createFile(atPath: packURL.path, contents: nil)
        let pack = try FileHandle(forWritingTo: packURL)
        defer { try? pack.close() }
        var unpackedTotal: Int64 = 0

        for file in files {
            var size: UInt64 = 0
            var crc: UInt32 = 0
            let read: () throws -> Data? = try makeReader(file) { chunk in
                crc = CRC32.update(crc, with: chunk)
                size &+= UInt64(chunk.count)
            }
            while let chunk = try read() {
                try pack.write(contentsOf: chunk)
                unpackedTotal += Int64(chunk.count)
            }
            unpackSizes.append(size)
            crcs.append(crc)
            uncompressedBytes += Int64(size)
        }
        openHandles.forEach { try? $0.close() }
        openHandles.removeAll()
        entryCount = files.count + dirs.count
        try? pack.close()

        var packSize = unpackedTotal
        var packedURL = packURL
        var bz2Staging: URL?
        var compress = true
        defer { if let bz2Staging { try? FileManager.default.removeItem(at: bz2Staging) } }

        // 整包都是已压格式（一堆 mp4 / jpg）时 BZIP2 必然压不小：直接选 Copy，
        // 省下那一遍全量编码。标准档本身就是「只打包」（块大小 0），同样走 Copy。
        let skipCompression = bzip2BlockSize100k <= 0
        let onlyPrecompressed = !skipCompression && !files.isEmpty && files.allSatisfy { file in
            guard let fileURL = file.url else { return false }
            return IncompressibleContent.isLikelyIncompressible(fileURL)
        }
        if skipCompression || onlyPrecompressed { compress = false }

        // 实心流通常能压，但已经压过的内容会变大——那就整包退回 Copy 编码器，
        // 和 ZIP 侧的「压不动就存」是同一条规则。
        let bz2URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVane7zBz2-\(UUID().uuidString).bz2")
        if compress {
            do {
                // 7z's BZIP2 coder payload is a complete bzip2 stream *including*
                // the 'BZh9' container header — exactly what BZ2Decoder (and 7-Zip
                // itself) expect on read.
                try BZip2Writer.compress(fileAt: packURL, to: bz2URL, blockSize100k: bzip2BlockSize100k)
                let size = max(0, (try? FileManager.default.attributesOfItem(atPath: bz2URL.path)[.size] as? NSNumber)?.int64Value ?? 0)
                if size > 0 && size < unpackedTotal {
                    packSize = size
                    bz2Staging = bz2URL
                    packedURL = bz2URL
                } else {
                    compress = false
                    try? FileManager.default.removeItem(at: bz2URL)
                }
            } catch {
                // 编码器失败不该让整包失败：退成 Copy 仍然是一个合法的 7z。
                compress = false
                try? FileManager.default.removeItem(at: bz2URL)
            }
        }

        let totalUnpack = unpackSizes.reduce(UInt64(0), &+)
        let header = try buildHeader(
            packSize: packSize,
            totalUnpack: totalUnpack,
            unpackSizes: unpackSizes,
            crcs: crcs,
            compressed: compress
        )

        // Signature header (32 bytes): magic, version, CRC over the following
        // 20-byte start header, then the start header itself.
        var startHeader = Data()
        var nextOffset = UInt64(packSize)
        var nextSize = UInt64(header.count)
        var nextCRC = CRC32.update(0, with: header)
        withUnsafeBytes(of: &nextOffset) { startHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &nextSize) { startHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &nextCRC) { startHeader.append(contentsOf: $0) }
        var startCRC = CRC32.update(0, with: startHeader)

        var signature = Data()
        signature.append(contentsOf: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) // '7z¼¯\x1C'
        signature.append(contentsOf: [0x00, 0x04])                          // version 0.4
        withUnsafeBytes(of: &startCRC) { signature.append(contentsOf: $0) }
        signature.append(startHeader)

        FileManager.default.createFile(atPath: url.path, contents: nil)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.write(contentsOf: signature)
        let packedReader = try FileHandle(forReadingFrom: packedURL)
        defer { try? packedReader.close() }
        while let chunk = try packedReader.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.write(contentsOf: header)
        archiveBytes = Int64(32) + packSize + Int64(header.count)
    }

    /// Builds a chunked reader for one pending file, feeding every chunk through
    /// `observe` so sizes and CRCs accumulate while the bytes stream past.
    private func makeReader(
        _ file: PendingFile,
        observe: @escaping (Data) -> Void
    ) throws -> () throws -> Data? {
        if let data = file.data {
            var offset = 0
            return {
                guard offset < data.count else { return nil }
                let end = min(offset + 256 * 1024, data.count)
                let chunk = data.subdata(in: offset..<end)
                offset = end
                observe(chunk)
                return chunk
            }
        }
        guard let source = file.url else {
            throw ArchiveError.fileNotFound(file.path)
        }
        let handle = try FileHandle(forReadingFrom: source)
        openHandles.append(handle)
        return {
            let chunk = try handle.read(upToCount: 256 * 1024)
            guard let chunk, !chunk.isEmpty else { return nil }
            observe(chunk)
            return chunk
        }
    }

    // MARK: - Header

    private func buildHeader(
        packSize: Int64,
        totalUnpack: UInt64,
        unpackSizes: [UInt64],
        crcs: [UInt32],
        compressed: Bool
    ) throws -> Data {
        var data = Data()
        // 7z numbers are NOT LEB128: the first byte's top bits count the
        // following little-endian bytes, and the first byte itself carries the
        // high part. Mirrors `ByteCursor.readSevenZipNumber` exactly.
        func number(_ value: Int) {
            let value = UInt64(max(0, value))
            if value < 0x80 {
                data.append(UInt8(value))
                return
            }
            var extra = 1
            while extra <= 7 {
                // Free bits in the first byte: 7 - extra.
                if value >> UInt64(8 * extra) < UInt64(1 << (7 - extra)) { break }
                extra += 1
            }
            if extra <= 7 {
                let mask = UInt8((0xFF << (8 - extra)) & 0xFF)
                data.append(mask | UInt8(value >> UInt64(8 * extra)))
            } else {
                data.append(0xFF)
            }
            var rest = value
            for _ in 0..<extra {
                data.append(UInt8(rest & 0xFF))
                rest >>= 8
            }
        }

        data.append(0x01) // kHeader
        data.append(0x04) // kMainStreamsInfo

        // PackInfo
        data.append(0x06)
        number(0)             // pack position
        number(1)             // one packed stream
        data.append(0x09)     // kSize
        number(Int(packSize))
        data.append(0x00)

        // UnpackInfo
        data.append(0x07)
        data.append(0x0B)     // kFolder
        number(1)             // one folder
        data.append(0x00)     // not external
        number(1)             // one coder
        if compressed {
            data.append(0x03) // idSize=3, no attributes
            data.append(contentsOf: Self.bzip2CoderID)
        } else {
            data.append(0x01) // idSize=1
            data.append(0x00) // Copy coder
        }
        // numBindPairs = 0 and a single packed stream are derived from the
        // coder topology, so nothing more is written here.
        data.append(0x0C)     // kCodersUnpackSize
        number(Int(totalUnpack))
        data.append(0x00)     // end of UnpackInfo

        // SubStreamsInfo
        data.append(0x08)
        data.append(0x0D)     // kNumUnpackStream
        number(files.count)   // every file is a substream of the one folder
        if files.count > 1 {
            data.append(0x09) // kSize: all but the last are explicit
            for size in unpackSizes.prefix(files.count - 1) {
                number(Int(size))
            }
        }
        if !files.isEmpty {
            data.append(0x0A)     // kCRC
            data.append(0x01)     // all defined
            for crc in crcs {
                withUnsafeBytes(of: crc) { data.append(contentsOf: $0) }
            }
        }
        data.append(0x00)     // end of SubStreamsInfo

        data.append(0x00)     // end of StreamsInfo

        // FilesInfo
        data.append(0x05)
        let entryTotal = files.count + dirs.count
        number(entryTotal)

        // kEmptyStream: one bit per entry, MSB first within each byte, set for
        // directories (they arrive after the files).
        var emptyBits = [UInt8](repeating: 0, count: (entryTotal + 7) / 8)
        for index in files.count..<entryTotal {
            emptyBits[index / 8] |= UInt8(1 << (7 - index % 8))
        }
        data.append(0x0E)
        number(emptyBits.count)
        data.append(contentsOf: emptyBits)

        if !dirs.isEmpty {
            // kEmptyFile: all zeros — the empty streams are directories.
            data.append(0x0F)
            number((dirs.count + 7) / 8)
            data.append(contentsOf: [UInt8](repeating: 0, count: (dirs.count + 7) / 8))
        }

        // kName
        data.append(0x11)
        var nameBlob = Data([0x00]) // not external
        for name in files.map(\.path) + dirs.map(\.path) {
            for unit in name.utf16 {
                var value = unit
                withUnsafeBytes(of: &value) { nameBlob.append(contentsOf: $0) }
            }
            nameBlob.append(contentsOf: [0x00, 0x00])
        }
        number(nameBlob.count)
        data.append(nameBlob)

        // kMTime
        var mtimes = Data()
        mtimes.append(0x01) // all defined
        mtimes.append(0x00) // not external
        for stamp in files.map(\.date) + dirs.map(\.date) {
            var filetime = Self.filetime(stamp)
            withUnsafeBytes(of: &filetime) { mtimes.append(contentsOf: $0) }
        }
        data.append(0x14)
        number(mtimes.count)
        data.append(mtimes)

        // kWinAttributes
        var attributes = Data()
        attributes.append(0x01) // all defined
        attributes.append(0x00) // not external
        for _ in files {
            var attrs: UInt32 = 0x20 // FILE_ATTRIBUTE_ARCHIVE
            withUnsafeBytes(of: &attrs) { attributes.append(contentsOf: $0) }
        }
        for _ in dirs {
            var attrs: UInt32 = 0x10 // FILE_ATTRIBUTE_DIRECTORY
            withUnsafeBytes(of: &attrs) { attributes.append(contentsOf: $0) }
        }
        data.append(0x15)
        number(attributes.count)
        data.append(attributes)
        data.append(0x00) // end of FilesInfo

        data.append(0x00) // end of header
        return data
    }

    private static func filetime(_ date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince1970 + 11_644_473_600
        return UInt64(max(0, seconds * 10_000_000))
    }
}
