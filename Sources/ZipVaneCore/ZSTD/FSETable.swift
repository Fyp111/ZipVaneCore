import Foundation
import ZipVaneL10n

// MARK: - FSE tables

/// FSE decoding table: state machine fields (fseBase/fseBits) plus the
/// per-symbol semantic payload (semBase/semBits) resolved at build time.
struct FSETable {
    struct Entry {
        var semBase: Int
        var semBits: Int
        var fseBase: Int
        var fseBits: Int
    }

    let accuracyLog: Int
    let entries: [Entry]

    func initialState(_ reader: inout BackwardBitReader) -> Int {
        accuracyLog == 0 ? 0 : Int(reader.read(accuracyLog))
    }

    func update(_ state: Int, _ reader: inout BackwardBitReader) -> Int {
        let entry = entries[state]
        return entry.fseBase + Int(reader.read(entry.fseBits))
    }

    static func rle(symbol: Int, kind: ZSTDDecoder.SequenceKind) -> FSETable {
        let (base, bits) = ZSTDDecoder.Sequences.semantics(kind: kind, symbol: symbol)
        return FSETable(accuracyLog: 0, entries: [
            .init(semBase: base, semBits: bits, fseBase: 0, fseBits: 0)
        ])
    }
}

enum FSE {
    /// Built once, thread-safely (`static let` initialisation is atomic).
    /// The mutable-cache version this replaces was a data race under
    /// concurrent extractions.
    private static let predefinedTables: [ZSTDDecoder.SequenceKind: FSETable] = {
        var tables: [ZSTDDecoder.SequenceKind: FSETable] = [:]
        for kind in ZSTDDecoder.SequenceKind.allCases {
            // The distributions are compile-time constants from the ZSTD
            // spec; a failure here is a programmer error, not bad input.
            let table = try! buildTable(
                distribution: kind.defaultDistribution,
                accuracyLog: kind.defaultAccuracyLog,
                semantics: { ZSTDDecoder.Sequences.semantics(kind: kind, symbol: $0) }
            )
            tables[kind] = table
        }
        return tables
    }()

    static func predefinedTable(_ kind: ZSTDDecoder.SequenceKind) -> FSETable {
        predefinedTables[kind]!
    }

    /// Reads an FSE table description (accuracy log + normalized counts) and
    /// builds the decoding table. Returns the table and the cursor after it.
    static func readTable(
        data: [UInt8],
        cursor: Int,
        maxSymbolValue: Int,
        maxAccuracyLog: Int,
        semantics: (Int) -> (Int, Int)
    ) throws -> (FSETable, Int) {
        guard cursor < data.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 表头缺失"))
        }
        let accuracyLog = Int(data[cursor] & 0x0F) + 5
        guard accuracyLog <= maxAccuracyLog else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 精度过高"))
        }
        var reader = ForwardBitReader(data: data, startBit: cursor * 8 + 4)

        var normalized = [Int]()
        var remaining = (1 << accuracyLog) + 1
        var threshold = 1 << accuracyLog
        var nbBits = accuracyLog + 1
        var previous0 = false

        while true {
            if previous0 {
                var zeros = 0
                while true {
                    let flag = reader.read(2)
                    if flag == 3 {
                        zeros += 3
                    } else {
                        zeros += flag
                        break
                    }
                }
                normalized.append(contentsOf: [Int](repeating: 0, count: zeros))
                guard normalized.count <= maxSymbolValue + 1 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 符号范围越界"))
                }
                previous0 = false
            }

            let maxValue = (2 * threshold - 1) - remaining
            let window = reader.peek(nbBits)
            var count: Int
            if window & (threshold - 1) < maxValue {
                count = window & (threshold - 1)
                reader.consume(nbBits - 1)
            } else {
                count = window & ((2 * threshold) - 1)
                if count >= threshold { count -= maxValue }
                reader.consume(nbBits)
            }
            count -= 1
            normalized.append(count)
            remaining -= count >= 0 ? count : 1
            previous0 = count == 0

            if remaining < threshold {
                if remaining <= 1 { break }
                nbBits = remaining.bitWidth - remaining.leadingZeroBitCount   // highbit(remaining) + 1
                threshold = 1 << (nbBits - 1)
            }
            guard normalized.count <= maxSymbolValue + 1 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 符号范围越界"))
            }
        }
        guard remaining == 1 else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 概率不闭合"))
        }

        let table = try buildTable(
            distribution: normalized, accuracyLog: accuracyLog, semantics: semantics
        )
        let consumedBits = reader.bitPosition - cursor * 8
        let next = cursor + (consumedBits + 7) / 8
        // `ForwardBitReader.bit(at:)` 越过末尾时静默返回 0 且继续推进位游标，
        // 所以表描述本身完好也可能把游标算到数据之外。调用方紧接着会做
        // `data[next...]` 切片——游标越界即 fatalError，必须在这里拦。
        guard next <= data.count else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 表描述越界"))
        }
        return (table, next)
    }

    /// Builds a decoding table: spread symbols, then per-slot state ranges.
    static func buildTable(
        distribution: [Int],
        accuracyLog: Int,
        semantics: (Int) -> (Int, Int)
    ) throws -> FSETable {
        let tableSize = 1 << accuracyLog
        var slots = [Int](repeating: -1, count: tableSize)
        var symbolNext = [Int](repeating: 0, count: distribution.count)

        var highThreshold = tableSize - 1
        for (symbol, count) in distribution.enumerated() {
            if count == -1 {
                guard highThreshold >= 0 else {
                    throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 低概率符号过多"))
                }
                slots[highThreshold] = symbol
                highThreshold -= 1
                symbolNext[symbol] = 1
            } else if count > 0 {
                symbolNext[symbol] = count
            }
        }

        let step = (tableSize >> 1) + (tableSize >> 3) + 3
        let mask = tableSize - 1
        var position = 0
        for (symbol, count) in distribution.enumerated() where count > 0 {
            for _ in 0..<count {
                slots[position] = symbol
                repeat {
                    position = (position + step) & mask
                } while position > highThreshold
            }
        }

        var entries = [FSETable.Entry]()
        entries.reserveCapacity(tableSize)
        for slotSymbol in slots {
            guard slotSymbol >= 0, slotSymbol < distribution.count else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD FSE 表铺展不完整"))
            }
            let nextState = symbolNext[slotSymbol]
            symbolNext[slotSymbol] += 1
            let highBit = nextState.bitWidth - 1 - nextState.leadingZeroBitCount   // floor(log2)
            let nbBits = accuracyLog - highBit
            let baseline = (nextState << nbBits) - tableSize
            let (semBase, semBits) = semantics(slotSymbol)
            entries.append(.init(
                semBase: semBase, semBits: semBits,
                fseBase: baseline, fseBits: nbBits
            ))
        }
        return FSETable(accuracyLog: accuracyLog, entries: entries)
    }

    /// Decodes a generic FSE-compressed byte stream (used for Huffman
    /// weights): table description with identity semantics, then an
    /// interleaved two-state backward bitstream. Termination mirrors the
    /// reference decoder: symbols are emitted alternating between states;
    /// the first state update that overflows the stream stops decoding and
    /// contributes one final symbol from the other state.
    static func decodeBytes(_ bytes: [UInt8], maxSymbolValue: Int) throws -> [Int] {
        let (table, payloadCursor) = try readTable(
            data: bytes, cursor: 0,
            maxSymbolValue: maxSymbolValue,
            maxAccuracyLog: 6,   // HUF table log limit for weights
            semantics: { ($0, 0) }   // raw symbol payload
        )
        let payload = Array(bytes[payloadCursor...])
        var reader = try BackwardBitReader(bytes: payload)

        var state1 = table.initialState(&reader)
        var state2 = table.initialState(&reader)
        var output = [Int]()

        // Mirrors FSE_decompress_usingDTable_generic's tail loop: emit a symbol,
        // advance its state (consuming bits), and stop as soon as the bitstream
        // is exhausted — after emitting the trailing symbol of the other state.
        // The number of symbols is not stored anywhere, so this loop is the only
        // thing that decides how many weights the Huffman table gets.
        while true {
            output.append(table.entries[state1].semBase)
            let e1 = table.entries[state1]
            state1 = e1.fseBase + Int(reader.read(e1.fseBits))
            if reader.remainingBits < 0 {
                output.append(table.entries[state2].semBase)
                break
            }
            guard output.count <= 256 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重数量异常"))
            }

            output.append(table.entries[state2].semBase)
            let e2 = table.entries[state2]
            state2 = e2.fseBase + Int(reader.read(e2.fseBits))
            if reader.remainingBits < 0 {
                output.append(table.entries[state1].semBase)
                break
            }
            guard output.count <= 256 else {
                throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重数量异常"))
            }
        }
        guard output.count >= 2, output.count <= 255, output.allSatisfy({ $0 <= 11 }) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("ZSTD Huffman 权重非法"))
        }
        return output
    }
}

