import Foundation
import ZipVaneL10n

/// Decodes one 7z "folder" (a self contained compressed block, possibly holding
/// several files for solid archives).
final class SevenZipFolderDecoder {

    private let url: URL
    private let fileSize: UInt64

    /// 7z offsets are relative to the end of the 32 byte signature header.
    static let headerSize: UInt64 = 32

    init(url: URL) throws {
        self.url = url
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.fileSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    func packOffset(for folder: SevenZipFolder, streams: SevenZipStreams) -> UInt64 {
        // 前缀和来自头部声明，两个 5 EB 的 packSize 就能让 `reduce(0, +)` trap。
        let preceding = ArchiveMath.sum(
            streams.packSizes.prefix(max(0, folder.firstPackStreamIndex))
        )
        return ArchiveMath.add(ArchiveMath.add(SevenZipFolderDecoder.headerSize, streams.packPosition), preceding)
    }

    func packSize(for folder: SevenZipFolder, streams: SevenZipStreams) -> UInt64 {
        guard folder.firstPackStreamIndex < streams.packSizes.count else { return 0 }
        return streams.packSizes[folder.firstPackStreamIndex]
    }

    /// Emits the fully decoded folder content in order.
    func decode(
        folder: SevenZipFolder,
        streams: SevenZipStreams,
        emit: @escaping (Data) throws -> Void
    ) throws {
        guard folder.isLinear else {
            throw ArchiveError.unsupportedFeature(L10n.tr("7z 多输入编码器（如 BCJ2）"))
        }
        let offset = packOffset(for: folder, streams: streams)
        let packedSize = packSize(for: folder, streams: streams)
        guard ArchiveMath.offset(offset, adding: packedSize, atMost: fileSize) != nil else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 数据超出文件范围"))
        }
        let outputSizes = folder.unpackSizes
        // Sizes come straight from the header: convert them safely before they
        // become loop bounds or buffer capacities.
        let outputSize = try ArchiveMath.int(
            outputSizes.first ?? 0, L10n.tr("7z 解压输出尺寸")
        )
        // Validate the stream size once here; decodeCoder re-checks per coder.
        _ = try ArchiveMath.int(packedSize, L10n.tr("7z 压缩流尺寸"))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        if folder.coders.count == 1 {
            try decodeCoder(
                folder.coders[0],
                handle: handle,
                offset: offset,
                packedSize: packedSize,
                outputSize: outputSize,
                emit: emit
            )
            return
        }

        // Filters (BCJ/Delta) need random access to the whole block, so the
        // decompressed bytes are staged in memory. 256 MB is a deliberate cap to
        // stay inside an iOS app's memory budget.
        let intermediateSize = outputSize
        guard intermediateSize <= 256 * 1024 * 1024 else {
            throw ArchiveError.unsupportedFeature(L10n.tr("超过 256 MB 的固实压缩块"))
        }
        var buffer = Data()
        buffer.reserveCapacity(intermediateSize)
        try decodeCoder(
            folder.coders[0],
            handle: handle,
            offset: offset,
            packedSize: packedSize,
            outputSize: intermediateSize,
            emit: { buffer.append($0) }
        )
        for coder in folder.coders.dropFirst() {
            buffer = try SevenZipFilters.apply(coder: coder, to: buffer)
        }
        if !buffer.isEmpty { try emit(buffer) }
    }

    func decodeToData(folder: SevenZipFolder, streams: SevenZipStreams, limit: Int) throws -> Data {
        var result = Data()
        try decode(folder: folder, streams: streams) { chunk in
            result.append(chunk)
            if result.count > limit { throw ArchiveError.unsupportedFeature(L10n.tr("7z 头部异常巨大")) }
        }
        return result
    }

    // MARK: - Single coder

    private func decodeCoder(
        _ coder: SevenZipCoder,
        handle: FileHandle,
        offset: UInt64,
        packedSize: UInt64,
        outputSize: Int,
        emit: @escaping (Data) throws -> Void
    ) throws {
        guard outputSize >= 0, packedSize <= fileSize else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 尺寸异常"))
        }
        let packedLimit = try ArchiveMath.int(packedSize, L10n.tr("7z 压缩流尺寸"))

        switch coder.identifier {
        case "00": // Copy
            let source = try FileSource(handle: handle, offset: offset, length: packedSize)
            var remaining = outputSize
            while remaining > 0 {
                guard let chunk = try source.read(upTo: min(256 * 1024, remaining)) else { break }
                try emit(chunk)
                remaining -= chunk.count
            }
            guard remaining == 0 else { throw ArchiveError.corruptArchive(reason: L10n.tr("7z Copy 数据不足")) }

        case "21": // LZMA2
            guard coder.properties.count >= 1 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z LZMA2 属性缺失"))
            }
            let source = try FileSource(handle: handle, offset: offset, length: packedSize)
            let reader = SequentialReader(source: source)
            let decoder = try LZMA2Decoder(
                propertiesByte: coder.properties[coder.properties.startIndex],
                expectedOutput: outputSize,
                sink: emit
            )
            try decoder.decode(reader: reader, packedSize: packedLimit, unpackedSize: outputSize)

        case "030101": // LZMA1
            let source = try FileSource(handle: handle, offset: offset, length: packedSize)
            let reader = SequentialReader(source: source)
            let decoder = try LZMADecoder(
                properties: coder.properties,
                dictionarySize: 0,
                expectedOutput: outputSize,
                sink: emit
            )
            let limited = LimitedReader(reader: reader, limit: packedLimit)
            let rangeDecoder = try RangeDecoder(reader: limited)
            try decoder.decode(rangeDecoder, outputSize: outputSize)
            try decoder.flush()

        case "040108": // Deflate
            let source = try FileSource(handle: handle, offset: offset, length: packedSize)
            try Inflater.inflate(next: {
                try source.read(upTo: 128 * 1024)
            }, sink: emit)

        case "040109": // Deflate64
            throw ArchiveError.unsupportedMethod(format: "7z", method: "Deflate64")

        case "040202": // BZip2 — a complete bzip2 stream
            let packed = try readPacked(handle: handle, offset: offset, count: packedLimit)
            let decoder = BZ2Decoder(data: packed)
            try decoder.run { block in
                try emit(block)
            }

        case "04F71101": // Zstandard (7-Zip 22+ / 7-Zip ZS) — one zstd frame
            let packed = try readPacked(handle: handle, offset: offset, count: packedLimit)
            try ZSTDDecoder.decode(packed) { block in
                try emit(Data(block))
            }

        case "030401":
            throw ArchiveError.unsupportedMethod(format: "7z", method: "PPMd")

        case "06F10701":
            throw ArchiveError.passwordRequired

        default:
            throw ArchiveError.unsupportedMethod(format: "7z", method: L10n.tr("编码器 %@", coder.identifier))
        }
    }

    /// Whole-stream decoders need the packed bytes up front.
    private func readPacked(handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 压缩流不完整"))
        }
        return data
    }
}

/// Post-decompression filters. Only Delta (and the no-op) are implemented; the
/// BCJ family is reported explicitly so we never emit silently wrong bytes.
enum SevenZipFilters {
    static func apply(coder: SevenZipCoder, to data: Data) throws -> Data {
        switch coder.identifier {
        case "00":
            return data
        case "03": // Delta
            guard let distanceByte = coder.properties.first else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z Delta 属性缺失"))
            }
            let distance = Int(distanceByte) + 1
            var bytes = [UInt8](data)
            guard bytes.count > distance else { return data }
            for i in distance..<bytes.count {
                bytes[i] = bytes[i] &+ bytes[i - distance]
            }
            return Data(bytes)
        case "03030103": // BCJ x86
            return BCJX86Filter.decode(data)
        // 7-Zip's filter ids differ from xz's: ARM is 0x03030501 here, while xz
        // uses 0x07. Getting this wrong silently corrupts the output, so the ids
        // are pinned to 7-Zip's Bra*.c (and cross-checked against py7zr).
        case "03030501": // BCJ ARM
            return BCJFilters.arm(data)
        case "03030701": // BCJ ARM Thumb
            return BCJFilters.armThumb(data)
        case "03030205": // BCJ PowerPC
            return BCJFilters.powerPC(data)
        case "03030805": // BCJ SPARC
            return BCJFilters.sparc(data)
        case "03030401", "0303011B": // IA64, BCJ2
            throw ArchiveError.unsupportedFeature(L10n.tr("7z IA64 / BCJ2 过滤器"))
        case "21", "030101":
            // Compression after a filter is not a valid ordering.
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 编码器顺序异常"))
        default:
            throw ArchiveError.unsupportedMethod(format: "7z", method: L10n.tr("过滤器 %@", coder.identifier))
        }
    }
}
