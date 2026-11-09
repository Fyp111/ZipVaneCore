import Foundation
import ZipVaneL10n

// MARK: - Model

struct SevenZipCoder {
    var id: [UInt8]
    var numIn: Int
    var numOut: Int
    var properties: Data

    var identifier: String {
        id.map { String(format: "%02X", $0) }.joined()
    }
}

struct SevenZipFolder {
    var coders: [SevenZipCoder]
    var bindPairs: [(inIndex: Int, outIndex: Int)]
    var packedStreamIndices: [Int]
    var unpackSizes: [UInt64]
    var crc: UInt32?
    var numSubstreams: Int = 1
    var subSizes: [UInt64] = []
    var subCRCs: [UInt32?] = []
    var firstPackStreamIndex: Int = 0

    var unpackedTotal: UInt64 { unpackSizes.last ?? 0 }
    var isLinear: Bool {
        coders.allSatisfy { $0.numIn == 1 && $0.numOut == 1 } && packedStreamIndices.count == 1
    }
}

struct SevenZipStreams {
    var packPosition: UInt64 = 0
    var packSizes: [UInt64] = []
    var folders: [SevenZipFolder] = []

    var allSubstreams: [(folder: Int, offset: UInt64, size: UInt64, crc: UInt32?)] {
        var result: [(Int, UInt64, UInt64, UInt32?)] = []
        for (index, folder) in folders.enumerated() {
            var offset: UInt64 = 0
            for s in 0..<folder.numSubstreams {
                let size = s < folder.subSizes.count ? folder.subSizes[s] : 0
                let crc = s < folder.subCRCs.count ? folder.subCRCs[s] : nil
                result.append((index, offset, size, crc))
                offset = ArchiveMath.add(offset, size)
            }
        }
        return result
    }
}

struct SevenZipFileInfo {
    var name: String = ""
    var isEmptyStream = false
    var isEmptyFile = false
    var isDirectory = false
    var size: UInt64 = 0
    var crc: UInt32?
    var modDate: Date?
    var folderIndex: Int?
    var offsetInFolder: UInt64 = 0
}

// MARK: - Parser

enum SevenZipParser {

    static func parseHeader(_ data: Data) throws -> (streams: SevenZipStreams?, files: [SevenZipFileInfo]) {
        var cursor = ByteCursor(data)
        var streams: SevenZipStreams?
        var files: [SevenZipFileInfo] = []

        while cursor.remaining > 0 {
            let id = try cursor.readByte()
            switch id {
            case 0x00:
                return (streams, files)
            case 0x02: // archive properties
                try skipProperties(&cursor)
            case 0x03: // additional streams (usually empty)
                _ = try parseStreamsInfo(&cursor)
            case 0x04:
                streams = try parseStreamsInfo(&cursor)
            case 0x05:
                files = try parseFilesInfo(&cursor)
            default:
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z 头部字段 0x%@ 未知", String(id, radix: 16)))
            }
        }
        return (streams, files)
    }

    private static func skipProperties(_ cursor: inout ByteCursor) throws {
        while true {
            let id = try cursor.readByte()
            if id == 0 { return }
            let size = try ArchiveMath.int(
                try cursor.readSevenZipNumber(), limit: 1 << 20, L10n.tr("7z 属性块尺寸")
            )
            try cursor.skip(size)
        }
    }

    static func parseStreamsInfo(_ cursor: inout ByteCursor) throws -> SevenZipStreams {
        var streams = SevenZipStreams()
        while true {
            let id = try cursor.readByte()
            switch id {
            case 0x00:
                return streams
            case 0x06:
                try parsePackInfo(&cursor, into: &streams)
            case 0x07:
                try parseUnpackInfo(&cursor, into: &streams)
            case 0x08:
                try parseSubStreamsInfo(&cursor, into: &streams)
            default:
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z StreamsInfo 字段 0x%@ 未知", String(id, radix: 16)))
            }
        }
    }

    private static func parsePackInfo(_ cursor: inout ByteCursor, into streams: inout SevenZipStreams) throws {
        streams.packPosition = try cursor.readSevenZipNumber()
        let count = try ArchiveMath.count(try cursor.readSevenZipNumber(), L10n.tr("7z 打包流数量"))
        streams.packSizes = Array(repeating: 0, count: count)

        while true {
            let id = try cursor.readByte()
            switch id {
            case 0x00:
                return
            case 0x09:
                for i in 0..<count {
                    streams.packSizes[i] = try cursor.readSevenZipNumber()
                }
            case 0x0A:
                _ = try readDigests(&cursor, count: count)
            default:
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z PackInfo 字段未知"))
            }
        }
    }

    private static func parseUnpackInfo(_ cursor: inout ByteCursor, into streams: inout SevenZipStreams) throws {
        guard try cursor.readByte() == 0x0B else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 缺少 Folder 标记"))
        }
        let numFolders = try ArchiveMath.count(try cursor.readSevenZipNumber(), L10n.tr("7z 文件夹数量"))
        let external = try cursor.readByte()
        guard external == 0 else {
            throw ArchiveError.unsupportedFeature(L10n.tr("7z 使用外部文件夹表"))
        }

        var folders: [SevenZipFolder] = []
        var packStreamCursor = 0
        for _ in 0..<numFolders {
            var folder = try parseFolder(&cursor)
            folder.firstPackStreamIndex = packStreamCursor
            packStreamCursor += folder.packedStreamIndices.count
            folders.append(folder)
        }
        streams.folders = folders

        while true {
            let id = try cursor.readByte()
            switch id {
            case 0x00:
                return
            case 0x0C:
                for f in 0..<folders.count {
                    let outCount = folders[f].unpackSizes.count
                    var sizes: [UInt64] = []
                    for _ in 0..<max(1, outCount) {
                        sizes.append(try cursor.readSevenZipNumber())
                    }
                    folders[f].unpackSizes = sizes
                }
                streams.folders = folders
            case 0x0A:
                for f in 0..<folders.count {
                    let crcs = try readDigests(&cursor, count: 1)
                    folders[f].crc = crcs.first ?? nil
                }
                streams.folders = folders
            default:
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z UnpackInfo 字段未知"))
            }
        }
    }

    private static func parseFolder(_ cursor: inout ByteCursor) throws -> SevenZipFolder {
        let numCoders = try ArchiveMath.count(try cursor.readSevenZipNumber(), L10n.tr("7z 编码器数量"))
        guard numCoders > 0, numCoders < 64 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 编码器数量异常"))
        }
        var coders: [SevenZipCoder] = []
        var totalIn = 0
        var totalOut = 0
        for _ in 0..<numCoders {
            let flags = try cursor.readByte()
            let idSize = Int(flags & 0x0F)
            guard idSize > 0 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z 编码器 ID 为空"))
            }
            let id = [UInt8](try cursor.readBytes(idSize))
            var numIn = 1
            var numOut = 1
            if flags & 0x10 != 0 {
                numIn = try ArchiveMath.int(try cursor.readSevenZipNumber(), limit: 256, L10n.tr("7z 编码器输入数"))
                numOut = try ArchiveMath.int(try cursor.readSevenZipNumber(), limit: 256, L10n.tr("7z 编码器输出数"))
            }
            var properties = Data()
            if flags & 0x20 != 0 {
                let size = try ArchiveMath.int(
                    try cursor.readSevenZipNumber(), limit: 1 << 20, L10n.tr("7z 编码器属性尺寸")
                )
                properties = try cursor.readBytes(size)
            }
            coders.append(SevenZipCoder(id: id, numIn: numIn, numOut: numOut, properties: properties))
            totalIn += numIn
            totalOut += numOut
        }

        guard totalOut >= 1 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 编码器没有输出"))
        }
        var bindPairs: [(Int, Int)] = []
        for _ in 0..<(totalOut - 1) {
            let inIndex = try ArchiveMath.int(try cursor.readSevenZipNumber(), limit: UInt64(totalIn), L10n.tr("7z 绑定输入索引"))
            let outIndex = try ArchiveMath.int(try cursor.readSevenZipNumber(), limit: UInt64(totalOut), L10n.tr("7z 绑定输出索引"))
            bindPairs.append((inIndex, outIndex))
        }
        guard totalIn >= totalOut - 1 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("7z 编码器输入输出不匹配"))
        }
        let numPacked = totalIn - (totalOut - 1)
        var packedIndices: [Int] = []
        if numPacked == 1 {
            let bound = Set(bindPairs.map(\.0))
            for i in 0..<totalIn where !bound.contains(i) {
                packedIndices.append(i)
                break
            }
        } else {
            for _ in 0..<numPacked {
                packedIndices.append(
                    try ArchiveMath.int(try cursor.readSevenZipNumber(), limit: UInt64(totalIn), L10n.tr("7z 打包流索引"))
                )
            }
        }
        return SevenZipFolder(
            coders: coders,
            bindPairs: bindPairs,
            packedStreamIndices: packedIndices,
            unpackSizes: Array(repeating: 0, count: totalOut),
            crc: nil
        )
    }

    private static func parseSubStreamsInfo(_ cursor: inout ByteCursor, into streams: inout SevenZipStreams) throws {
        var folders = streams.folders

        while true {
            let id = try cursor.readByte()
            switch id {
            case 0x00:
                for f in 0..<folders.count {
                    if folders[f].subSizes.count != folders[f].numSubstreams {
                        var sizes: [UInt64] = []
                        if folders[f].numSubstreams == 1 {
                            sizes = [folders[f].unpackedTotal]
                        } else {
                            sizes = folders[f].subSizes
                            let sum = ArchiveMath.sum(sizes)
                            if sum < folders[f].unpackedTotal {
                                sizes.append(folders[f].unpackedTotal - sum)
                            }
                        }
                        folders[f].subSizes = sizes
                    }
                    if folders[f].subCRCs.isEmpty {
                        folders[f].subCRCs = Array(repeating: nil, count: folders[f].numSubstreams)
                    }
                }
                streams.folders = folders
                return
            case 0x0D:
                for f in 0..<folders.count {
                    folders[f].numSubstreams = try ArchiveMath.count(
                        try cursor.readSevenZipNumber(), L10n.tr("7z 子流数量")
                    )
                }
            case 0x09:
                for f in 0..<folders.count {
                    let n = folders[f].numSubstreams
                    guard n > 0 else { continue }
                    var sizes: [UInt64] = []
                    for _ in 0..<(n - 1) {
                        sizes.append(try cursor.readSevenZipNumber())
                    }
                    // A hostile header can claim sub-sizes bigger than the folder;
                    // saturating maths keeps that a corrupt archive, not a crash.
                    let sum = sizes.reduce(UInt64(0)) { running, value in
                        let (next, overflow) = running.addingReportingOverflow(value)
                        return overflow ? UInt64.max : next
                    }
                    sizes.append(ArchiveMath.subtract(folders[f].unpackedTotal, sum))
                    folders[f].subSizes = sizes
                }
            case 0x0A:
                let total = folders.reduce(0) { running, folder in
                    let (next, overflow) = running.addingReportingOverflow(folder.numSubstreams)
                    return overflow ? Int.max : next
                }
                let digests = try readDigests(&cursor, count: total)
                var index = 0
                for f in 0..<folders.count {
                    var crcs: [UInt32?] = []
                    for _ in 0..<folders[f].numSubstreams {
                        crcs.append(digests[index])
                        index += 1
                    }
                    folders[f].subCRCs = crcs
                }
            default:
                throw ArchiveError.corruptArchive(reason: L10n.tr("7z SubStreamsInfo 字段未知"))
            }
        }
    }

    private static func parseFilesInfo(_ cursor: inout ByteCursor) throws -> [SevenZipFileInfo] {
        let numFiles = try ArchiveMath.count(try cursor.readSevenZipNumber(), L10n.tr("7z 文件数量"))
        var files = Array(repeating: SevenZipFileInfo(), count: numFiles)
        var emptyStreamBits: [Bool] = []
        var emptyFileBits: [Bool] = []

        while true {
            let id = try cursor.readSevenZipNumber()
            if id == 0 { break }
            let size = try ArchiveMath.int(
                try cursor.readSevenZipNumber(), limit: UInt64(cursor.remaining), L10n.tr("7z 文件属性尺寸")
            )
            let payload = try cursor.readBytes(size)
            var pc = ByteCursor(payload)

            switch id {
            case 0x0E:
                emptyStreamBits = try readBitVector(&pc, count: numFiles)
            case 0x0F:
                let emptyCount = emptyStreamBits.filter { $0 }.count
                emptyFileBits = try readBitVector(&pc, count: emptyCount)
            case 0x11:
                let external = try pc.readByte()
                if external != 0 {
                    throw ArchiveError.unsupportedFeature(L10n.tr("7z 外部文件名表"))
                }
                var names: [String] = []
                var current: [UInt16] = []
                while pc.remaining >= 2 {
                    let unit = UInt16(try pc.readByte()) | (UInt16(try pc.readByte()) << 8)
                    if unit == 0 {
                        names.append(String(decoding: current, as: UTF16.self))
                        current.removeAll(keepingCapacity: true)
                    } else {
                        current.append(unit)
                    }
                }
                for i in 0..<min(names.count, numFiles) {
                    files[i].name = names[i]
                }
            case 0x14: // mtime
                let definedByte = try pc.readByte()
                var defined: [Bool]
                if definedByte != 0 {
                    defined = Array(repeating: true, count: numFiles)
                } else {
                    defined = try readBitVector(&pc, count: numFiles)
                }
                let external = try pc.readByte()
                guard external == 0 else { break }
                for i in 0..<numFiles where defined[i] {
                    let ticks = try pc.readUInt64LE()
                    files[i].modDate = Date.fromWindowsFileTime(ticks)
                }
            case 0x15: // Windows attributes
                let definedByte = try pc.readByte()
                var defined: [Bool]
                if definedByte != 0 {
                    defined = Array(repeating: true, count: numFiles)
                } else {
                    defined = try readBitVector(&pc, count: numFiles)
                }
                let external = try pc.readByte()
                guard external == 0 else { break }
                for i in 0..<numFiles where defined[i] {
                    let attributes = try pc.readUInt32LE()
                    if attributes & 0x10 != 0 {
                        files[i].isDirectory = true
                    }
                }
            default:
                break
            }
        }

        for i in 0..<numFiles {
            files[i].isEmptyStream = i < emptyStreamBits.count ? emptyStreamBits[i] : false
            if files[i].isEmptyStream {
                let emptyStreamIndex = emptyStreamBits.prefix(i).filter { $0 }.count
                let isEmptyFile = emptyStreamIndex < emptyFileBits.count ? emptyFileBits[emptyStreamIndex] : false
                files[i].isEmptyFile = isEmptyFile
                if !isEmptyFile { files[i].isDirectory = true }
            }
            if files[i].name.hasSuffix("/") { files[i].isDirectory = true }
        }
        return files
    }

    // MARK: - Bit level helpers

    static func readBitVector(_ cursor: inout ByteCursor, count: Int) throws -> [Bool] {
        var bits: [Bool] = []
        bits.reserveCapacity(count)
        var byte: UInt8 = 0
        var mask: UInt8 = 0
        for _ in 0..<count {
            if mask == 0 {
                byte = try cursor.readByte()
                mask = 0x80
            }
            bits.append(byte & mask != 0)
            mask >>= 1
        }
        return bits
    }

    static func readDigests(_ cursor: inout ByteCursor, count: Int) throws -> [UInt32?] {
        guard count > 0 else { return [] }
        let allDefined = try cursor.readByte()
        var defined: [Bool]
        if allDefined != 0 {
            defined = Array(repeating: true, count: count)
        } else {
            defined = try readBitVector(&cursor, count: count)
        }
        var result: [UInt32?] = []
        for isDefined in defined {
            result.append(isDefined ? try cursor.readUInt32LE() : nil)
        }
        return result
    }
}
