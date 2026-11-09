import XCTest
@testable import ZipVaneCore

/// Stresses the preview export path: the same Archive instance gets concurrent
/// export requests (user taps files quickly, or extraction runs while
/// previewing). Every export must produce a complete file, never 0 bytes.
final class ExportRaceTests: XCTestCase {
    private func makeDemoCopy() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("ZipVane/Resources/解压专家压缩示例.zip")
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("race-\(UUID().uuidString).zip")
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    func testConcurrentExportsNeverProduceEmptyFiles() throws {
        let url = try makeDemoCopy()
        let archive = try Archive(url: url)
        let targets = archive.entries.filter { !$0.isDirectory }
        XCTAssertFalse(targets.isEmpty)
        let expected = Dictionary(uniqueKeysWithValues: targets.map { ($0.path, $0.uncompressedSize) })

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "race", attributes: .concurrent)
        let failures = DispatchQueue(label: "fail").sync { () -> [String] in
            var bad: [String] = []
            for round in 0..<6 {
                for entry in targets {
                    group.enter()
                    queue.async {
                        defer { group.leave() }
                        do {
                            let out = try archive.exportToTemporaryFile(entry: entry)
                            let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.int64Value ?? -1
                            if size != expected[entry.path] {
                                bad.append("\(round) \(entry.path): got \(size), want \(expected[entry.path] ?? -1)")
                            }
                            try? FileManager.default.removeItem(at: out.deletingLastPathComponent())
                        } catch {
                            bad.append("\(round) \(entry.path) threw \(error)")
                        }
                    }
                }
            }
            group.wait()
            return bad
        }
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(failures.isEmpty, "导出结果异常：\n" + failures.joined(separator: "\n"))
    }
}
