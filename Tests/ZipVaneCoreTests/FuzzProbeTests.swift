import XCTest
@testable import ZipVaneCore

/// Fuzz entry point: runs exactly one mutated sample, named by the
/// `ZV_FUZZ_SAMPLE` environment variable. The runner in the shell spawns one
/// process per file so a crash is contained and attributable.
final class FuzzProbeTests: XCTestCase {

    func testOne() throws {
        guard let path = ProcessInfo.processInfo.environment["ZV_FUZZ_SAMPLE"] else {
            throw XCTSkip("设置 ZV_FUZZ_SAMPLE 指向一个变异样本后单独运行")
        }
        let url = URL(fileURLWithPath: path)
        let name = url.deletingPathExtension().lastPathComponent
        let dest = URL(fileURLWithPath: "/tmp/zvfuzz-out/\(name)", isDirectory: true)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        let control = ExtractionControl()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { control.cancel() }

        do {
            let archive = try Archive(url: url)
            for entry in archive.entries.prefix(40) where !entry.isDirectory {
                _ = try? archive.readData(of: entry)
            }
            _ = try? archive.extractSync(to: dest, control: control)
            print("FUZZ-OK \(name) entries=\(archive.entries.count)")
        } catch {
            print("FUZZ-REJECT \(name) \(type(of: error))")
        }
    }
}
