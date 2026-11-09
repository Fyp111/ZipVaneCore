import Foundation
import Testing

@testable import ZipVaneCore

/// 「自动生成目录」开关：只改落点，不改包内结构。
struct ExtractionAutoFolderTests {

    private func entry(_ path: String, isDirectory: Bool = false) -> ArchiveEntry {
        ArchiveEntry(
            index: 0,
            path: path,
            isDirectory: isDirectory,
            uncompressedSize: 10,
            compressedSize: 5
        )
    }

    /// 每个用例一个干净的目标目录，撞名判断才有确定的答案。
    private func withDestination(_ body: (URL) throws -> Void) rethrows {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVaneAutoFolder-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url)
    }

    @Test("开关关闭：全散文件照旧平铺")
    func offKeepsFlatLayout() {
        withDestination { destination in
            let scattered = ExtractionLayout.make(
                entries: [entry("一.txt"), entry("二.txt")],
                destination: destination,
                options: ExtractOptions(containerName: "资料")
            )
            #expect(scattered.wrapper == nil)
            #expect(scattered.map("一.txt") == "一.txt")

            // 混装仍按既有规则兜一层，与这个开关无关。
            let mixed = ExtractionLayout.make(
                entries: [entry("说明.txt"), entry("照片/a.jpg")],
                destination: destination,
                options: ExtractOptions(containerName: "资料")
            )
            #expect(mixed.wrapper == "资料")
        }
    }

    @Test("开关打开：散文件收进以包名命名的目录")
    func onWrapsScatteredFiles() {
        withDestination { destination in
            let layout = ExtractionLayout.make(
                entries: [entry("一.txt"), entry("二.txt")],
                destination: destination,
                options: ExtractOptions(containerName: "资料", wrapInFolder: true)
            )
            #expect(layout.wrapper == "资料")
            #expect(layout.map("一.txt") == "资料/一.txt")
        }
    }

    @Test("开关打开：包里唯一顶层文件夹与包名同名时，不再套第二层")
    func onKeepsFolderNamedLikeContainer() {
        withDestination { destination in
            let layout = ExtractionLayout.make(
                entries: [entry("资料/", isDirectory: true), entry("资料/a.jpg")],
                destination: destination,
                options: ExtractOptions(containerName: "资料", wrapInFolder: true)
            )
            #expect(layout.wrapper == nil)
            #expect(layout.map("资料/a.jpg") == "资料/a.jpg")
        }
    }

    @Test("开关打开：唯一顶层文件夹名字不同，仍然收进以包名命名的目录")
    func onWrapsDifferentlyNamedTopFolder() {
        withDestination { destination in
            let layout = ExtractionLayout.make(
                entries: [entry("2024/", isDirectory: true), entry("2024/a.jpg")],
                destination: destination,
                options: ExtractOptions(containerName: "备份", wrapInFolder: true)
            )
            #expect(layout.wrapper == "备份")
            #expect(layout.map("2024/a.jpg") == "备份/2024/a.jpg")
        }
    }

    @Test("开关打开：兜底目录撞名时另找名字")
    func onRenamesExistingContainer() {
        withDestination { destination in
            try? FileManager.default.createDirectory(
                at: destination.appendingPathComponent("资料"), withIntermediateDirectories: true)

            let layout = ExtractionLayout.make(
                entries: [entry("一.txt")],
                destination: destination,
                options: ExtractOptions(containerName: "资料", wrapInFolder: true)
            )
            #expect(layout.wrapper == "资料 2")
        }
    }

    @Test("开关打开：多个顶层文件夹也收进一个目录")
    func onWrapsMultipleTopFolders() {
        withDestination { destination in
            let layout = ExtractionLayout.make(
                entries: [
                    entry("A/", isDirectory: true),
                    entry("A/x.txt"),
                    entry("B/", isDirectory: true),
                    entry("B/y.txt"),
                ],
                destination: destination,
                options: ExtractOptions(containerName: "资料", wrapInFolder: true)
            )
            #expect(layout.wrapper == "资料")
            #expect(layout.map("B/y.txt") == "资料/B/y.txt")
        }
    }
}
