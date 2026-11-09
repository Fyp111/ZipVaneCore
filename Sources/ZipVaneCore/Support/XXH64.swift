import Foundation

/// Pure-Swift XXH64 (used by Zstandard frame content checksums).
enum XXH64 {
    private static let p1: UInt64 = 0x9E3779B1_85EBCA87
    private static let p2: UInt64 = 0xC2B2AE3D_27D4EB4F
    private static let p3: UInt64 = 0x165667B1_9E3779F9
    private static let p4: UInt64 = 0x85EBCA77_C2B2AE63
    private static let p5: UInt64 = 0x27D4EB2F_165667C5

    static func checksum(_ data: [UInt8], seed: UInt64 = 0) -> UInt64 {
        var offset = 0
        let count = data.count
        var hash: UInt64

        if count >= 32 {
            var acc1 = seed &+ p1 &+ p2
            var acc2 = seed &+ p2
            var acc3 = seed
            var acc4 = seed &- p1
            let stripeEnd = count - 32
            while offset <= stripeEnd {
                acc1 = roundAcc(acc1, data, offset)
                acc2 = roundAcc(acc2, data, offset + 8)
                acc3 = roundAcc(acc3, data, offset + 16)
                acc4 = roundAcc(acc4, data, offset + 24)
                offset += 32
            }
            hash = rotl(acc1, 1) &+ rotl(acc2, 7) &+ rotl(acc3, 12) &+ rotl(acc4, 18)
            hash = mergeRound(hash, acc1)
            hash = mergeRound(hash, acc2)
            hash = mergeRound(hash, acc3)
            hash = mergeRound(hash, acc4)
        } else {
            hash = seed &+ p5
        }

        hash &+= UInt64(truncatingIfNeeded: count)
        while offset + 8 <= count {
            var word = readU64(data, offset)
            word = rotl(word &* p2, 31) &* p1
            hash ^= word
            hash = rotl(hash, 27) &* p1 &+ p4
            offset += 8
        }
        while offset + 4 <= count {
            hash ^= readU32(data, offset) &* p1
            hash = rotl(hash, 23) &* p2 &+ p3
            offset += 4
        }
        while offset < count {
            hash ^= UInt64(data[offset]) &* p5
            hash = rotl(hash, 11) &* p1
            offset += 1
        }
        return avalanche(hash)
    }

    /// Streaming variant — ZSTD verifies the whole frame content at the end.
    struct Streaming {
        private var buffer: [UInt8] = []
        private var acc1: UInt64 = 0
        private var acc2: UInt64 = 0
        private var acc3: UInt64 = 0
        private var acc4: UInt64 = 0
        private var totalLength = 0
        private var seeded = false

        mutating func update(_ bytes: [UInt8]) {
            totalLength += bytes.count
            var data = bytes

            if !buffer.isEmpty {
                let needed = 32 - buffer.count
                let take = min(needed, data.count)
                buffer.append(contentsOf: data.prefix(take))
                data = Array(data.dropFirst(take))
                guard buffer.count == 32 else { return }   // still short: keep buffering
                consumeStripe(buffer, 0)
                buffer.removeAll(keepingCapacity: true)
            }

            var offset = 0
            while offset + 32 <= data.count {
                consumeStripe(data, offset)
                offset += 32
            }
            // Whatever does not fill a whole stripe is carried over. Clearing the
            // buffer here matters: a stale stripe would be hashed twice.
            buffer = offset < data.count ? Array(data[offset...]) : []
        }

        mutating func digest() -> UInt64 {
            var hash: UInt64
            if totalLength >= 32 {
                hash = rotl(acc1, 1) &+ rotl(acc2, 7) &+ rotl(acc3, 12) &+ rotl(acc4, 18)
                hash = mergeRound(hash, acc1)
                hash = mergeRound(hash, acc2)
                hash = mergeRound(hash, acc3)
                hash = mergeRound(hash, acc4)
            } else {
                hash = 0 &+ p5
            }
            hash &+= UInt64(truncatingIfNeeded: totalLength)
            var offset = 0
            let data = buffer
            while offset + 8 <= data.count {
                var word = readU64(data, offset)
                word = rotl(word &* p2, 31) &* p1
                hash ^= word
                hash = rotl(hash, 27) &* p1 &+ p4
                offset += 8
            }
            while offset + 4 <= data.count {
                hash ^= readU32(data, offset) &* p1
                hash = rotl(hash, 23) &* p2 &+ p3
                offset += 4
            }
            while offset < data.count {
                hash ^= UInt64(data[offset]) &* p5
                hash = rotl(hash, 11) &* p1
                offset += 1
            }
            return avalanche(hash)
        }

        private mutating func initAccumulators() {
            acc1 = 0 &+ p1 &+ p2
            acc2 = 0 &+ p2
            acc3 = 0
            acc4 = 0 &- p1
            seeded = true
        }

        private mutating func consumeStripe(_ data: [UInt8], _ offset: Int) {
            if !seeded { initAccumulators() }
            acc1 = round(acc1, data, offset)
            acc2 = round(acc2, data, offset + 8)
            acc3 = round(acc3, data, offset + 16)
            acc4 = round(acc4, data, offset + 24)
        }

        private func round(_ acc: UInt64, _ data: [UInt8], _ offset: Int) -> UInt64 {
            XXH64.rotl(acc &+ XXH64.readU64(data, offset) &* p2, 31) &* p1
        }

        private func mergeRound(_ acc: UInt64, _ value: UInt64) -> UInt64 {
            let merged = XXH64.rotl(value &* p2, 31) &* p1
            return (acc ^ merged) &* p1 &+ p4
        }
    }

    private static func roundAcc(_ acc: UInt64, _ data: [UInt8], _ offset: Int) -> UInt64 {
        rotl(acc &+ readU64(data, offset) &* p2, 31) &* p1
    }

    private static func mergeRound(_ acc: UInt64, _ value: UInt64) -> UInt64 {
        let merged = rotl(value &* p2, 31) &* p1
        return (acc ^ merged) &* p1 &+ p4
    }

    private static func readU64(_ data: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in (0..<8).reversed() {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return value
    }

    private static func readU32(_ data: [UInt8], _ offset: Int) -> UInt64 {
        UInt64(data[offset])
            | UInt64(data[offset + 1]) << 8
            | UInt64(data[offset + 2]) << 16
            | UInt64(data[offset + 3]) << 24
    }

    private static func rotl(_ value: UInt64, _ amount: UInt64) -> UInt64 {
        (value << amount) | (value >> (64 - amount))
    }

    private static func avalanche(_ hash: UInt64) -> UInt64 {
        var value = hash
        value ^= value >> 33
        value &*= p2
        value ^= value >> 29
        value &*= p3
        value ^= value >> 32
        return value
    }
}
