import Foundation
import ZipVaneL10n

extension ZSTDDecoder {
    // MARK: - Sequences section

    enum SequenceKind: CaseIterable {
        case literalsLength
        case offset
        case matchLength

        var maxSymbol: Int { self == .matchLength ? 52 : (self == .offset ? 31 : 35) }
        var maxAccuracyLog: Int { self == .offset ? 8 : 9 }
        /// LL/ML use 64 slots, offset codes only 32 (OF_DEFAULTNORMLOG = 5).
        var defaultAccuracyLog: Int { self == .offset ? 5 : 6 }

        var defaultDistribution: [Int] {
            switch self {
            case .literalsLength:
                // zstd LL_defaultNorm (36 entries, sum 64 at accuracy 6)
                return [4, 3, 2, 2, 2, 2, 2, 2,
                        2, 2, 2, 2, 2, 1, 1, 1,
                        2, 2, 2, 2, 2, 2, 2, 2,
                        2, 3, 2, 1, 1, 1, 1, 1,
                        -1, -1, -1, -1]
            case .matchLength:
                // zstd ML_defaultNorm (53 entries, sum 64 at accuracy 6)
                return [1, 4, 3, 2, 2, 2, 2, 2,
                        2, 1, 1, 1, 1, 1, 1, 1,
                        1, 1, 1, 1, 1, 1, 1, 1,
                        1, 1, 1, 1, 1, 1, 1, 1,
                        1, 1, 1, 1, 1, 1, 1, 1,
                        1, 1, 1, 1, 1, 1, -1, -1,
                        -1, -1, -1, -1, -1]
            case .offset:
                // zstd OF_defaultNorm (29 entries, sum 32 at accuracy 5)
                return [1, 1, 1, 1, 1, 1, 2, 2,
                        2, 1, 1, 1, 1, 1, 1, 1,
                        1, 1, 1, 1, 1, 1, 1, 1,
                        -1, -1, -1, -1, -1]
            }
        }
    }

    struct Sequences {
        let data: [UInt8]
        let window: [UInt8]
        let context: FrameContext

        func decode(_ start: Int) throws -> ([SequenceCommand], Int) {
            var cursor = start
            func byte() throws -> Int {
                guard cursor < data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 序列头越界"))
                }
                defer { cursor += 1 }
                return Int(data[cursor])
            }

            let first = try byte()
            var count = 0
            if first == 0 {
                return ([], cursor)
            } else if first < 128 {
                count = first
            } else if first < 255 {
                count = ((first - 128) << 8)
                count += try byte()
            } else {
                let b1 = try byte()
                let b2 = try byte()
                count = b1 + (b2 << 8) + 0x7F00
            }
            guard count > 0 else { return ([], cursor) }

            let modes = try byte()
            guard modes & 0b11 == 0 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 序列模式保留位非零"))
            }
            let llMode = Mode(rawValue: (modes >> 6) & 0b11) ?? .repeatMode
            let ofMode = Mode(rawValue: (modes >> 4) & 0b11) ?? .repeatMode
            let mlMode = Mode(rawValue: (modes >> 2) & 0b11) ?? .repeatMode

            let llTable = try table(for: .literalsLength, mode: llMode, cursor: &cursor)
            let ofTable = try table(for: .offset, mode: ofMode, cursor: &cursor)
            let mlTable = try table(for: .matchLength, mode: mlMode, cursor: &cursor)

            let bitstream = Array(data[cursor...])
            var reader = try BackwardBitReader(bytes: bitstream)

            // Initial states are read in order LL → OF → ML (reference order).
            var stateLL = llTable.initialState(&reader)
            var stateOF = ofTable.initialState(&reader)
            var stateML = mlTable.initialState(&reader)

            // Repeat offsets are frame-scoped: they carry over between blocks and
            // only reset at a new frame.
            var commands = [SequenceCommand]()
            commands.reserveCapacity(count)

            for index in 0..<count {
                let isLast = index == count - 1
                var reps = context.repeatOffsets
                let llEntry = llTable.entries[stateLL]
                let mlEntry = mlTable.entries[stateML]
                let ofEntry = ofTable.entries[stateOF]

                // --- Offset ---
                var offset = 0
                let ll0 = llEntry.semBase == 0   // literals length == 0
                if ofEntry.semBits > 1 {
                    // Full offset (code ≥ 2): base is already (1<<c) - 3
                    offset = ofEntry.semBase + Int(reader.read(ofEntry.semBits))
                    reps[2] = reps[1]
                    reps[1] = reps[0]
                    reps[0] = offset
                } else if ofEntry.semBits == 0 {
                    // Offset code 0: rep1, or rep2 when literals length == 0
                    if ll0 {
                        offset = reps[1]
                        reps.swapAt(0, 1)
                    } else {
                        offset = reps[0]
                    }
                } else {
                    // Offset code 1: designator 1 + ll0 + one bit
                    let o = 1 + (ll0 ? 1 : 0) + Int(reader.read(1))
                    switch o {
                    case 1:
                        offset = reps[1]
                        reps.swapAt(0, 1)
                    case 2:
                        offset = reps[2]
                        reps = [reps[2], reps[0], reps[1]]
                    case 3:
                        offset = reps[0] - 1
                        reps = [offset, reps[0], reps[1]]
                    default:
                        offset = reps[0]
                    }
                    guard offset >= 1 else {
                        throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 重复偏移回退到 0"))
                    }
                }

                // --- Match length, then literals length ---
                let matchLength = mlEntry.semBase
                    + (mlEntry.semBits > 0 ? Int(reader.read(mlEntry.semBits)) : 0)
                let literalsLength = llEntry.semBase
                    + (llEntry.semBits > 0 ? Int(reader.read(llEntry.semBits)) : 0)

                commands.append(.init(
                    literalsLength: literalsLength,
                    matchLength: matchLength,
                    offset: offset
                ))

                context.repeatOffsets = reps

                // State updates: LL → ML → OF, skipped for the last sequence.
                if !isLast {
                    stateLL = llTable.update(stateLL, &reader)
                    stateML = mlTable.update(stateML, &reader)
                    stateOF = ofTable.update(stateOF, &reader)
                }
            }
            guard reader.bitsFromEnd == bitstream.count * 8 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD 序列位流未消费完整"))
            }
            return (commands, cursor)
        }

        enum Mode: Int {
            case predefined = 0
            case rle = 1
            case fse = 2
            case repeatMode = 3
        }

        private func table(
            for kind: SequenceKind,
            mode: Mode,
            cursor: inout Int
        ) throws -> FSETable {
            switch mode {
            case .predefined:
                return FSE.predefinedTable(kind)
            case .rle:
                guard cursor < data.count else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD RLE 序列表缺字节"))
                }
                let symbol = Int(data[cursor])
                cursor += 1
                guard symbol <= kind.maxSymbol else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD RLE 序列符号非法"))
                }
                return FSETable.rle(symbol: symbol, kind: kind)
            case .fse:
                let (table, next) = try FSE.readTable(
                    data: data, cursor: cursor,
                    maxSymbolValue: kind.maxSymbol,
                    maxAccuracyLog: kind.maxAccuracyLog,
                    semantics: { ZSTDDecoder.Sequences.semantics(kind: kind, symbol: $0) }
                )
                cursor = next
                context.sequenceTables[kind] = table
                return table
            case .repeatMode:
                guard let cached = context.sequenceTables[kind] else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Repeat 缺少上一张序列表"))
                }
                return cached
            }
        }

        /// LL/ML/OF semantic payload (baseline + extra bits) per symbol.
        static func semantics(kind: SequenceKind, symbol: Int) -> (Int, Int) {
            switch kind {
            case .literalsLength:
                let baselines: [Int] = [
                    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
                    16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512,
                    1024, 2048, 4096, 8192, 16384, 32768, 65536
                ]
                let bits: [Int] = [
                    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                    1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
                    13, 14, 15, 16
                ]
                return (baselines[symbol], bits[symbol])
            case .matchLength:
                let baselines: [Int] = [
                    3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
                    19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
                    33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131,
                    259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539
                ]
                let bits: [Int] = [
                    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                    1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
                    12, 13, 14, 15, 16
                ]
                return (baselines[symbol], bits[symbol])
            case .offset:
                // Ported from zstd OF_base/OF_bits: code 0 → rep designator,
                // code 1 → base 1 with 1 bit, code c≥2 → (1<<c)-3 with c bits.
                switch symbol {
                case 0: return (0, 0)
                case 1: return (1, 1)
                default: return ((1 << symbol) - 3, symbol)
                }
            }
        }
    }
}
