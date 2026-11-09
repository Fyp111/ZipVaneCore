import XCTest
@testable import ZipVaneCore

/// Deterministic fuzzing: hostile headers must fail with an `ArchiveError`,
/// never with a trap (index out of range, integer overflow, huge allocation).
final class ArchiveFuzzTests: XCTestCase {

    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed &* 6_364_136_223_846_793_005 &+ 1 }
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zipvane-fuzz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testGarbageWithKnownSignaturesThrowsInsteadOfTrapping() throws {
        var rng = SeededGenerator(seed: 0xC0FFEE)
        let signatures: [[UInt8]] = [
            [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C],               // 7z
            [0x50, 0x4B, 0x03, 0x04],                           // zip local header
            [0x50, 0x4B, 0x05, 0x06],                           // empty zip / EOCD
            [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00],         // rar4
            [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00],   // rar5
            [0x1F, 0x8B]                                        // gzip
        ]

        for iteration in 0..<60 {
            let signature = signatures[iteration % signatures.count]
            let fillerCount = Int.random(in: 0...1024, using: &rng)
            var bytes = signature
            for _ in 0..<fillerCount {
                bytes.append(UInt8.random(in: 0...255, using: &rng))
            }
            let name = "case-\(iteration).\(["7z", "zip", "zip", "rar", "rar", "gz"][iteration % 6])"
            let url = directory.appendingPathComponent(name)
            try Data(bytes).write(to: url)

            do {
                let archive = try Archive(url: url)
                // If it opened, the directory must still be walkable.
                _ = ArchiveEntryIndex(entries: archive.entries)
            } catch is ArchiveError {
                continue
            } catch {
                XCTFail("unexpected error type for \(name): \(error)")
            }
        }
    }

    func testTruncatedZipDoesNotCrash() throws {
        // A valid empty archive, then cut short at every boundary.
        var bytes: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        bytes.append(contentsOf: Array(repeating: 0, count: 18))
        for cut in stride(from: 4, through: bytes.count - 1, by: 2) {
            let url = directory.appendingPathComponent("cut-\(cut).zip")
            try Data(bytes.prefix(cut)).write(to: url)
            XCTAssertThrowsError(try Archive(url: url))
        }
    }
}
