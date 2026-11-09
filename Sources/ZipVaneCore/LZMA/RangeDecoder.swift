import Foundation
import ZipVaneL10n

/// Sequential byte reader with a hard limit, used by the LZMA range decoder.
/// The decoder reads a few bytes past the last symbol for lookahead, so an
/// exhausted reader returns 0 instead of failing — the caller validates the
/// produced symbol count instead.
final class LimitedReader {
    private let reader: SequentialReader
    private(set) var remaining: Int

    init(reader: SequentialReader, limit: Int) {
        self.reader = reader
        self.remaining = limit
    }

    @inline(__always)
    func readByte() -> UInt8 {
        guard remaining > 0 else { return 0 }
        remaining -= 1
        return reader.readByte()
    }

    func readBytes(_ count: Int) -> Data {
        var data = Data()
        data.reserveCapacity(count)
        for _ in 0..<count { data.append(readByte()) }
        return data
    }

    var consumed: Int {
        // The underlying reader knows how many bytes it handed out; callers use
        // this to advance the outer stream past a chunk.
        reader.consumed
    }
}

/// Buffered sequential reader over a `FileSource`. Keeps memory flat while still
/// letting the range decoder ask for one byte at a time.
final class SequentialReader {
    private let source: FileSource?
    private var buffer: Data
    private var index: Int = 0
    private var eof = false
    private let chunkSize: Int
    private(set) var consumed: Int = 0

    init(data: Data) {
        self.source = nil
        self.buffer = data
        self.chunkSize = 0
    }

    init(source: FileSource, chunkSize: Int = 256 * 1024) {
        self.source = source
        self.buffer = Data()
        self.chunkSize = chunkSize
    }

    @inline(__always)
    func readByte() -> UInt8 {
        if index >= buffer.count {
            guard refill() else { return 0 }
        }
        let byte = buffer[buffer.startIndex + index]
        index += 1
        consumed += 1
        return byte
    }

    @discardableResult
    private func refill() -> Bool {
        guard let source, !eof else { return false }
        guard let chunk = try? source.read(upTo: chunkSize), !chunk.isEmpty else {
            eof = true
            return false
        }
        buffer = chunk
        index = 0
        return true
    }

    /// Reads a raw block (used for LZMA2 uncompressed chunks).
    func readData(_ count: Int) -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            if index >= buffer.count, !refill() { break }
            let available = min(buffer.count - index, count - data.count)
            data.append(buffer.subdata(in: (buffer.startIndex + index)..<(buffer.startIndex + index + available)))
            index += available
            consumed += available
        }
        return data
    }

    /// Copies everything that is left — used for stored 7z folders.
    func readAll(limit: Int, sink: (Data) throws -> Void) throws {
        var written = 0
        while written < limit {
            if index >= buffer.count, !refill() { break }
            let available = min(buffer.count - index, limit - written)
            let chunk = buffer.subdata(in: (buffer.startIndex + index)..<(buffer.startIndex + index + available))
            index += available
            consumed += available
            written += available
            try sink(chunk)
        }
    }

    func skip(_ count: Int) {
        var left = count
        while left > 0 {
            if index >= buffer.count, !refill() { return }
            let available = min(buffer.count - index, left)
            index += available
            consumed += available
            left -= available
        }
    }
}

/// LZMA range decoder (the arithmetic coder defined by the LZMA SDK).
final class RangeDecoder {
    private var range: UInt32 = 0xFFFF_FFFF
    private var code: UInt32 = 0
    private let reader: LimitedReader
    private(set) var isCorrupt = false

    init(reader: LimitedReader) throws {
        self.reader = reader
        guard reader.readByte() == 0 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("LZMA 范围编码器起始字节无效"))
        }
        for _ in 0..<4 {
            code = (code << 8) | UInt32(reader.readByte())
        }
        if code == 0xFFFF_FFFF { isCorrupt = true }
    }

    @inline(__always)
    private func normalize() {
        if range < 0x0100_0000 {
            range <<= 8
            code = (code << 8) | UInt32(reader.readByte())
        }
    }

    @inline(__always)
    func decodeBit(_ probability: UnsafeMutablePointer<UInt16>) -> UInt32 {
        let prob = UInt32(probability.pointee)
        let bound = (range >> 11) &* prob
        var bit: UInt32
        if code < bound {
            range = bound
            probability.pointee = UInt16(prob + ((2048 - prob) >> 5))
            bit = 0
        } else {
            range &-= bound
            code &-= bound
            probability.pointee = UInt16(prob - (prob >> 5))
            bit = 1
        }
        normalize()
        return bit
    }

    /// Bit tree: MSB first, `numBits` deep, probabilities stored at index 1...2^n-1.
    @inline(__always)
    func decodeBitTree(_ probs: UnsafeMutablePointer<UInt16>, bits: Int) -> UInt32 {
        var symbol: UInt32 = 1
        for _ in 0..<bits {
            symbol = (symbol << 1) | decodeBit(probs + Int(symbol))
        }
        return symbol - (1 << bits)
    }

    @inline(__always)
    func decodeReverseBitTree(_ probs: UnsafeMutablePointer<UInt16>, bits: Int) -> UInt32 {
        var symbol: UInt32 = 1
        var result: UInt32 = 0
        for i in 0..<bits {
            let bit = decodeBit(probs + Int(symbol))
            symbol = (symbol << 1) | bit
            result |= bit << i
        }
        return result
    }

    @inline(__always)
    func decodeDirectBits(_ count: Int) -> UInt32 {
        var result: UInt32 = 0
        for _ in 0..<count {
            range >>= 1
            let bit: UInt32
            if code >= range {
                code &-= range
                bit = 1
            } else {
                bit = 0
            }
            result = (result << 1) | bit
            normalize()
        }
        return result
    }
}

/// One contiguous block of UInt16 probabilities. A single allocation avoids
/// copy-on-write checks on every decoded bit.
final class ProbabilityTable {
    let pointer: UnsafeMutablePointer<UInt16>
    let count: Int

    init(count: Int) {
        self.count = count
        self.pointer = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
        self.pointer.initialize(repeating: 1024, count: count)
    }

    deinit {
        pointer.deinitialize(count: count)
        pointer.deallocate()
    }

    func reset() {
        pointer.update(repeating: 1024, count: count)
    }
}
