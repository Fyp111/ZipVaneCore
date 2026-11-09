import Foundation

/// Pure-Swift XXH32 (the variant used by LZ4 frames and Zstandard frames).
/// Direct port of the reference algorithm; verified against the spec vectors and
/// against the block checksums stored in real LZ4 frames.
enum XXH32 {
    private static let prime1: UInt32 = 0x9E3779B1
    private static let prime2: UInt32 = 0x85EBCA77
    private static let prime3: UInt32 = 0xC2B2AE3D
    private static let prime4: UInt32 = 0x27D4EB2F
    private static let prime5: UInt32 = 0x165667B1

    static func checksum(_ data: [UInt8], seed: UInt32 = 0) -> UInt32 {
        var hash: UInt32
        var offset = 0
        let count = data.count

        if count >= 16 {
            var acc1 = seed &+ prime1 &+ prime2
            var acc2 = seed &+ prime2
            var acc3 = seed
            var acc4 = seed &- prime1
            let stripeEnd = count - 16
            while offset <= stripeEnd {
                acc1 = round(acc1, data, offset)
                acc2 = round(acc2, data, offset + 4)
                acc3 = round(acc3, data, offset + 8)
                acc4 = round(acc4, data, offset + 12)
                offset += 16
            }
            // XXH32 has no merge step (that is an XXH64-only stage); adding one
            // here produces a consistent but non-standard hash.
            hash = rotl(acc1, 1) &+ rotl(acc2, 7) &+ rotl(acc3, 12) &+ rotl(acc4, 18)
        } else {
            hash = seed &+ prime5
        }

        hash &+= UInt32(truncatingIfNeeded: count)
        while offset + 4 <= count {
            let word = UInt32(data[offset])
                | UInt32(data[offset + 1]) << 8
                | UInt32(data[offset + 2]) << 16
                | UInt32(data[offset + 3]) << 24
            hash &+= word &* prime3
            hash = rotl(hash, 17) &* prime4
            offset += 4
        }
        while offset < count {
            hash &+= UInt32(data[offset]) &* prime5
            hash = rotl(hash, 11) &* prime1
            offset += 1
        }
        return avalanche(hash)
    }

    private static func round(_ acc: UInt32, _ data: [UInt8], _ offset: Int) -> UInt32 {
        let word = UInt32(data[offset])
            | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
        return rotl(acc &+ word &* prime2, 13) &* prime1
    }

    private static func avalanche(_ hash: UInt32) -> UInt32 {
        var value = hash
        value ^= value >> 15
        value &*= prime2
        value ^= value >> 13
        value &*= prime3
        value ^= value >> 16
        return value
    }

    private static func rotl(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        (value << amount) | (value >> (32 - amount))
    }
}
