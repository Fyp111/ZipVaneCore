import Foundation
import ZipVaneL10n

/// LZMA2 framing on top of the LZMA1 engine: 2 types of chunk (uncompressed and
/// LZMA), dictionary/state resets, and property changes.
final class LZMA2Decoder {

    private let decoder: LZMADecoder
    private let expectedOutput: Int

    init(propertiesByte: UInt8, expectedOutput: Int, sink: @escaping (Data) throws -> Void) throws {
        let dictionarySize = LZMA2Decoder.dictionarySize(for: propertiesByte)
        self.expectedOutput = expectedOutput
        self.decoder = try LZMADecoder(
            properties: Data([LZMA2Decoder.lzmaPropertiesByte(from: propertiesByte)]),
            dictionarySize: dictionarySize,
            expectedOutput: expectedOutput,
            sink: sink
        )
    }

    /// LZMA2 props: 6-bit dictionary size code, higher bits reserved.
    static func dictionarySize(for byte: UInt8) -> Int {
        let code = Int(byte & 0x3F)
        if code == 40 { return Int(UInt32.max) }
        return (2 | (code & 1)) << ((code >> 1) + 11)
    }

    private static func lzmaPropertiesByte(from byte: UInt8) -> UInt8 {
        // 7-Zip always uses lc=3, lp=0, pb=2 for LZMA2 unless a chunk overrides it.
        _ = byte
        return (2 * 5 + 0) * 9 + 3
    }

    var propertiesSummary: String { decoder.propertiesSummary }

    /// - Parameter unpackedSize: pass 0 when the container does not state the
    ///   output size (XZ blocks often omit it); decoding then stops at the
    ///   stream's end marker.
    func decode(reader: SequentialReader, packedSize: Int, unpackedSize: Int) throws {
        var produced = 0
        while unpackedSize == 0 || produced < unpackedSize {
            let control = reader.readByte()
            if control == 0 { break }

            if control == 1 || control == 2 {
                let size = (Int(reader.readByte()) << 8 | Int(reader.readByte())) + 1
                if control == 1 {
                    decoder.resetDictionary()
                    decoder.resetState()
                }
                let data = reader.readData(size)
                try decoder.appendRaw(data)
                produced += data.count
                continue
            }

            guard control >= 0x80 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("LZMA2 控制字节无效"))
            }
            let unpackedHigh = Int(control & 0x1F)
            let unpackChunk = (unpackedHigh << 16
                | Int(reader.readByte()) << 8
                | Int(reader.readByte())) + 1
            let packChunk = (Int(reader.readByte()) << 8 | Int(reader.readByte())) + 1

            if control >= 0xE0 {
                let props = reader.readByte()
                try decoder.updateProperties(props, allowDictionaryReset: true)
            } else if control >= 0xC0 {
                let props = reader.readByte()
                try decoder.updateProperties(props, allowDictionaryReset: false)
            } else if control >= 0xA0 {
                decoder.resetState()
            }

            let packed = reader.readData(packChunk)
            let inner = SequentialReader(data: packed)
            let limited = LimitedReader(reader: inner, limit: packed.count)
            let rangeDecoder = try RangeDecoder(reader: limited)
            try decoder.decode(rangeDecoder, outputSize: unpackChunk)
            produced += unpackChunk
        }
        try decoder.flush()
    }
}

extension LZMADecoder {
    /// LZMA2 can change lc/lp/pb between chunks; the probability table is laid
    /// out for a fixed lc+lp, so a change to those two is rejected rather than
    /// silently mis-decoded. Real encoders never change them mid-stream.
    func updateProperties(_ byte: UInt8, allowDictionaryReset: Bool) throws {
        var value = byte
        let newLC = Int(value % 9)
        value /= 9
        let newLP = Int(value % 5)
        let newPB = Int(value / 5)
        if newLC != lc || newLP != lp {
            throw ArchiveError.unsupportedFeature(L10n.tr("LZMA2 中途切换 lc/lp"))
        }
        if allowDictionaryReset {
            resetDictionary()
        }
        setPositionBits(newPB)
        resetState()
    }

    /// Pushes a raw (uncompressed) LZMA2 chunk into the dictionary so later
    /// compressed chunks can reference it.
    func appendRaw(_ data: Data) throws {
        for byte in data { append(byte) }
        try flush()
    }
}
