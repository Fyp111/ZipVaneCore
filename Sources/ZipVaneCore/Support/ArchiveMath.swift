import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// Every number that comes out of a file header is untrusted. A crafted archive
/// can claim a 4 EB entry or a folder with billions of coders; converting that
/// straight to `Int` traps the process, and allocating from it exhausts memory.
/// Everything numeric that crosses the "header → memory" boundary goes through
/// this helper so a bad archive fails with an error instead of a crash.
public enum ArchiveMath {

    /// Hard ceiling for anything we materialise in memory at once.
    public static let maxInMemoryBytes: UInt64 = 1 << 30   // 1 GiB
    /// Ceiling for structural counts (entries, folders, packed streams).
    public static let maxEntryCount = 2_000_000
    /// Ceiling for a single header field we are willing to trust.
    public static let maxHeaderField: UInt64 = 1 << 40    // 1 TiB

    /// `Int` conversion that throws instead of trapping.
    public static func int(
        _ value: UInt64,
        limit: UInt64 = maxHeaderField,
        _ what: String
    ) throws -> Int {
        guard value <= limit else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@超出上限（%@）", what, String(value)))
        }
        guard value <= UInt64(Int.max) else {
            throw ArchiveError.corruptArchive(reason: L10n.tr("%@超出可表示范围", what))
        }
        return Int(value)
    }

    /// Same as `int(_:limit:_:)` but for structural counts, with the entry cap.
    public static func count(_ value: UInt64, _ what: String = L10n.tr("数量")) throws -> Int {
        try int(value, limit: UInt64(maxEntryCount), what)
    }

    /// A size that will be allocated in one buffer.
    public static func allocation(_ value: UInt64, _ what: String) throws -> Int {
        try int(value, limit: maxInMemoryBytes, L10n.tr("%@过大", what))
    }

    /// Saturating sum: two hostile 5 EB entries must not overflow `Int64` and
    /// trap while the UI merely tries to show a total.
    public static func total<S: Sequence>(_ sizes: S) -> Int64 where S.Element == Int64 {
        var total: Int64 = 0
        for size in sizes where size > 0 {
            let (sum, overflow) = total.addingReportingOverflow(size)
            total = overflow ? Int64.max : sum
        }
        return total
    }

    /// Saturating subtraction for `packedTotal - sum(subSizes)` style maths.
    public static func subtract(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        lhs >= rhs ? lhs - rhs : 0
    }

    /// Sizing addition that never traps.
    ///
    /// Offsets and sizes read from a header are attacker-controlled; a plain
    /// `offset + size` on two hostile 64-bit values traps the process before
    /// any validation can run. Returns `nil` when the sum overflows or lands
    /// past `limit`, which callers turn into "data out of bounds".
    public static func offset(_ base: UInt64, adding delta: UInt64, atMost limit: UInt64) -> UInt64? {
        let (sum, overflow) = base.addingReportingOverflow(delta)
        guard !overflow, sum <= limit else { return nil }
        return sum
    }

    /// Saturating `UInt64` sum, for the "add up header-declared sizes" steps.
    ///
    /// `reduce(0, +)` on two hostile sizes traps before any check can run —
    /// 7z headers list pack/substream sizes that we sum *before* validating the
    /// total against the file size. Saturating keeps the sum usable (it will
    /// fail the later bounds check) instead of killing the process.
    public static func sum<S: Sequence>(_ values: S) -> UInt64 where S.Element == UInt64 {
        var total: UInt64 = 0
        for value in values {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    /// Saturating `UInt64` addition (same reasoning as `sum`).
    public static func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    /// Listing an archive must not fail because one entry claims a size beyond
    /// `Int64`. Clamping keeps the directory readable; extraction still refuses
    /// the impossible entry with a proper error.
    public static func clampedInt64(_ value: UInt64) -> Int64 {
        value > UInt64(Int64.max) ? Int64.max : Int64(value)
    }
}

public extension Sequence where Element == ArchiveEntry {
    /// Total uncompressed size, saturating instead of overflowing.
    var totalUncompressedSize: Int64 {
        ArchiveMath.total(map(\.uncompressedSize))
    }
}
