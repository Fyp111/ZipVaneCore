import XCTest
@testable import ZipVaneCore

final class ArchiveWriterTests: XCTestCase {

    private var workRoot: URL!

    override func setUpWithError() throws {
        workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipVanePackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workRoot { try? FileManager.default.removeItem(at: workRoot) }
    }

    // MARK: - Helpers

    /// Source tree with the cases that break naive writers: CJK names, an empty
    /// file, an empty directory, deep nesting and a highly compressible payload.
    @discardableResult
    private func makeSourceTree(named name: String = "src") throws -> (root: URL, files: [String: Data]) {
        let root = workRoot.appendingPathComponent(name, isDirectory: true)
        let files: [String: Data] = [
            "docs/readme.txt": Data("ZipVane 压缩测试\n第二行\n".utf8),
            "docs/中文 文件名.txt": Data("中文文件名\n".utf8),
            "data/numbers.txt": Data((1...2000).map { "\($0)\n" }.joined().utf8),
            "data/pattern.bin": Data(repeating: 0x5A, count: 200_000),
            "empty/empty.txt": Data(),
            "deep/a/b/c/d/nested.txt": Data("nested\n".utf8)
        ]
        for (path, payload) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: url)
        }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("empty/empty-dir"),
            withIntermediateDirectories: true
        )
        return (root, files)
    }

    private func readTree(_ root: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [:] }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let full = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard full.hasPrefix(base) else { continue }
            let relative = full.dropFirst(base.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            files[relative] = try Data(contentsOf: url)
        }
        return files
    }

    private func extractedTree(_ archive: URL, password: String? = nil) throws -> [String: Data] {
        let handle = try Archive(url: archive)
        let destination = workRoot.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = try handle.extractSync(to: destination, options: ExtractOptions(password: password))
        return try readTree(destination)
    }

    private func assertTreesMatch(_ actual: [String: Data], _ expected: [String: Data],
                                  _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Set(actual.keys), Set(expected.keys), "\(label)：文件列表不一致", file: file, line: line)
        for (path, payload) in expected {
            XCTAssertEqual(actual[path], payload, "\(label)：\(path) 内容不一致", file: file, line: line)
        }
    }

    // MARK: - Plain archives

    func testZipRoundTripWithoutEncryption() throws {
        let (source, expected) = try makeSourceTree()

        for mode in CompressionMode.allCases {
            let target = workRoot.appendingPathComponent("plain-\(mode.rawValue).zip")
            let options = ArchiveWriteOptions(format: .zip, compression: mode, encryption: .none)
            let writer = try ArchiveWriter(destination: target, options: options)
            try writer.add(source, as: "src")
            let result = try writer.finish()

            // Every folder is written explicitly, so the count is files + folders.
            XCTAssertGreaterThan(result.entryCount, expected.count, "目录条目也应写入")
            XCTAssertFalse(result.isEncrypted)
            XCTAssertEqual(result.archiveBytes, Int64(try Data(contentsOf: target).count))

            // No encryption metadata may leak into a plain archive.
            let bytes = try Data(contentsOf: target)
            XCTAssertFalse(bytes.contains(Data([0x01, 0x99, 0x07, 0x00])), "出现了 AES 扩展字段")
            let archive = try Archive(url: target)
            XCTAssertFalse(archive.isEncrypted)

            let tree = try extractedTree(target)
            let stripped = Dictionary(uniqueKeysWithValues: tree.map {
                ($0.key.hasPrefix("src/") ? String($0.key.dropFirst(4)) : $0.key, $0.value)
            })
            assertTreesMatch(stripped, expected, "ZIP \(mode.rawValue)")
        }
    }

    func testCompressionActuallyShrinksRedundantData() throws {
        let source = workRoot.appendingPathComponent("redundant.bin")
        try Data(repeating: 0x41, count: 400_000).write(to: source)

        let target = workRoot.appendingPathComponent("redundant.zip")
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .zip, compression: .standard, encryption: .none)
        )
        try writer.add(source)
        let result = try writer.finish()
        XCTAssertLessThan(result.archiveBytes, 20_000, "40 万字节的重复数据应被压到很小")
    }

    /// 三档必须真的不同：同样的输入，「强力」要明显小于「一般」。
    /// 用词表拼接而不是纯重复字节——纯重复字节三档都会压到极限，看不出差距。
    func testCompressionLevelsProduceDifferentSizes() throws {
        let source = workRoot.appendingPathComponent("words.txt")
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        func random() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed >> 16
        }
        let words = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa",
                     "lambda", "micron", "nu", "xi", "omicron", "pi", "rho", "sigma", "tau", "upsilon"]
        var text = ""
        for index in 0..<90_000 {
            text += words[Int(random() % UInt64(words.count))]
            text += (index % 12 == 11) ? "\n" : " "
        }
        try Data(text.utf8).write(to: source)

        var sizes: [CompressionMode: Int64] = [:]
        for mode in CompressionMode.allCases {
            let target = workRoot.appendingPathComponent("words-\(mode.rawValue).zip")
            let writer = try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: .zip, compression: mode)
            )
            try writer.add(source)
            sizes[mode] = try writer.finish().archiveBytes
        }

        let normal = try XCTUnwrap(sizes[.normal])
        let standard = try XCTUnwrap(sizes[.standard])
        let strong = try XCTUnwrap(sizes[.strong])
        XCTAssertLessThan(strong, normal, "强力档必须比一般档小（实际 强力=\(strong) 一般=\(normal)）")
        XCTAssertLessThan(normal, standard, "一般档必须比标准档小（实际 一般=\(normal) 标准=\(standard)）")
        XCTAssertGreaterThan(normal, 0)
    }

    /// 已压格式（这里用 .jpg 伪装 200 KB 随机字节）压不出任何重复模式：
    /// 标准档直接存储，一般/强力的 deflate 与 BZIP2 都压不小、回退存储——
    /// 三档输出逐字节相同。真 JPEG 上三档是递减的（见 CompressionTiersTests）。
    func testPrecompressedEntryIgnoresLevel() throws {
        let source = workRoot.appendingPathComponent("photo.jpg")
        var seed: UInt64 = 0x1234_5678_9ABC_DEF1
        var bytes = Data(capacity: 200_000)
        for _ in 0..<200_000 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes.append(UInt8(truncatingIfNeeded: seed >> 33))
        }
        try bytes.write(to: source)

        var sizes: [Int64] = []
        for mode in CompressionMode.allCases {
            let target = workRoot.appendingPathComponent("photo-\(mode.rawValue).zip")
            let writer = try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: .zip, compression: mode)
            )
            try writer.add(source)
            sizes.append(try writer.finish().archiveBytes)
            XCTAssertEqual(try extractedTree(target)["photo.jpg"], bytes, "\(mode.rawValue) 档解出内容必须一致")
        }

        XCTAssertEqual(Set(sizes).count, 1, "已压格式在三档下应当同样大小（实际 \(sizes)）")
        XCTAssertLessThanOrEqual(sizes[0], Int64(bytes.count) + 1_024, "不应比原文件大")
    }

    /// 压不动的文件（已压缩内容）应回退成存储，而不是越压越大。
    func testIncompressibleEntryFallsBackToStore() throws {
        let source = workRoot.appendingPathComponent("noise.bin")
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var bytes = Data(capacity: 200_000)
        for _ in 0..<200_000 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes.append(UInt8(truncatingIfNeeded: seed >> 33))
        }
        try bytes.write(to: source)

        let target = workRoot.appendingPathComponent("noise.zip")
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .zip, compression: .strong)
        )
        try writer.add(source)
        let result = try writer.finish()

        // 存储开销只有本地头 + 中央目录 + EOCD，几百字节量级；
        // 真压的话 deflate 对不可压数据会涨几个百分点。
        XCTAssertLessThanOrEqual(
            result.archiveBytes,
            Int64(bytes.count) + 1_024,
            "不可压数据应走存储，而不是膨胀"
        )
        XCTAssertEqual(try extractedTree(target)["noise.bin"], bytes, "存储回退后内容必须逐字节一致")
    }

    // MARK: - Encryption

    func testZipCryptoRoundTrip() throws {
        let (source, expected) = try makeSourceTree()
        let target = workRoot.appendingPathComponent("zipcrypto.zip")
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .zip, compression: .standard,
                                         encryption: .zipCrypto(password: "秘密 pass"))
        )
        try writer.add(source, as: "src")
        let result = try writer.finish()
        XCTAssertTrue(result.isEncrypted)

        let archive = try Archive(url: target)
        XCTAssertTrue(archive.isEncrypted)
        XCTAssertThrowsError(try archive.extractSync(
            to: workRoot.appendingPathComponent("no-password"),
            options: ExtractOptions()
        )) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired) }

        let tree = try extractedTree(target, password: "秘密 pass")
        let stripped = Dictionary(uniqueKeysWithValues: tree.map {
            ($0.key.hasPrefix("src/") ? String($0.key.dropFirst(4)) : $0.key, $0.value)
        })
        assertTreesMatch(stripped, expected, "ZipCrypto")
    }

    func testAES256RoundTrip() throws {
        let (source, expected) = try makeSourceTree()
        let target = workRoot.appendingPathComponent("aes.zip")
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .zip, compression: .standard,
                                         encryption: .aes256(password: "correct horse"))
        )
        try writer.add(source, as: "src")
        _ = try writer.finish()

        let archive = try Archive(url: target)
        XCTAssertTrue(archive.isEncrypted)
        XCTAssertThrowsError(try archive.extractSync(
            to: workRoot.appendingPathComponent("aes-wrong"),
            options: ExtractOptions(password: "wrong")
        )) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword) }

        let tree = try extractedTree(target, password: "correct horse")
        let stripped = Dictionary(uniqueKeysWithValues: tree.map {
            ($0.key.hasPrefix("src/") ? String($0.key.dropFirst(4)) : $0.key, $0.value)
        })
        assertTreesMatch(stripped, expected, "AES-256")
    }

    func testEncryptionIsRejectedForFormatsWithoutSupport() throws {
        let source = workRoot.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: source)
        for format in [ArchiveWriteFormat.tar, .tarGz, .tarBz2, .tarXz, .sevenZip] {
            let target = workRoot.appendingPathComponent("rejected.\(format.fileExtension)")
            XCTAssertThrowsError(try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: format, encryption: .aes256(password: "x"))
            )) { error in
                guard case .unsupportedFeature = (error as? ArchiveError) else {
                    return XCTFail("\(format) 应拒绝加密，实际 \(error)")
                }
            }
        }
    }

    func testEmptyPasswordIsRejected() throws {
        let target = workRoot.appendingPathComponent("empty-password.zip")
        for encryption in [ArchiveEncryption.zipCrypto(password: ""), .aes256(password: "")] {
            XCTAssertThrowsError(try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(encryption: encryption)
            ))
        }
    }

    // MARK: - TAR / TAR.GZ

    func testTarAndTarGzRoundTrip() throws {
        let (source, expected) = try makeSourceTree()
        for format in [ArchiveWriteFormat.tar, .tarGz, .tarBz2, .tarXz] {
            let target = workRoot.appendingPathComponent("pack.\(format.fileExtension)")
            let writer = try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: format, compression: .standard)
            )
            try writer.add(source, as: "src")
            let result = try writer.finish()

            XCTAssertGreaterThan(result.entryCount, expected.count)
            let archive = try Archive(url: target)
            let tree = try extractedTree(target)
            let stripped = Dictionary(uniqueKeysWithValues: tree.map {
                ($0.key.hasPrefix("src/") ? String($0.key.dropFirst(4)) : $0.key, $0.value)
            })
            assertTreesMatch(stripped, expected, format.displayName)
        }
    }

    // MARK: - 7Z

    func testSevenZipRoundTripAllModes() throws {
        let (source, expected) = try makeSourceTree()
        for mode in CompressionMode.allCases {
            let label = "7Z \(mode.rawValue)"
            let target = workRoot.appendingPathComponent("pack-\(mode.rawValue).7z")
            let writer = try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: .sevenZip, compression: mode)
            )
            try writer.add(source, as: "src")
            let result = try writer.finish()
            XCTAssertGreaterThan(result.entryCount, expected.count, "\(label)：文件与目录都应写入")
            XCTAssertEqual(result.format, .sevenZip)

            let archive = try Archive(url: target)
            XCTAssertEqual(archive.format, .sevenZip, label)
            let tree = try extractedTree(target)
            let stripped = Dictionary(uniqueKeysWithValues: tree.map {
                ($0.key.hasPrefix("src/") ? String($0.key.dropFirst(4)) : $0.key, $0.value)
            })
            assertTreesMatch(stripped, expected, label)
        }
    }

    func testSevenZipBZip2ShrinksRedundantData() throws {
        let source = workRoot.appendingPathComponent("redundant-7z.bin")
        try Data(repeating: 0x41, count: 400_000).write(to: source)
        let target = workRoot.appendingPathComponent("redundant.7z")
        // 7z 的标准档是 Copy（不压），压到极小的是 BZIP2 档。
        let writer = try ArchiveWriter(
            destination: target,
            options: ArchiveWriteOptions(format: .sevenZip, compression: .normal)
        )
        try writer.add(source)
        let result = try writer.finish()
        XCTAssertLessThan(result.archiveBytes, 5_000, "40 万字节重复数据经 BZIP2 应压到极小")
    }

    // MARK: - External validation

    /// The point of writing a real format is that other software can read it.
    func testSystemUnzipCanReadPlainAndZipCryptoArchives() throws {
        let (source, _) = try makeSourceTree()

        for (name, encryption, password) in [
            ("plain.zip", ArchiveEncryption.none, nil),
            ("legacy.zip", .zipCrypto(password: "hunter2"), "hunter2")
        ] as [(String, ArchiveEncryption, String?)] {
            let target = workRoot.appendingPathComponent(name)
            let writer = try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: .zip, compression: .standard, encryption: encryption)
            )
            try writer.add(source, as: "src")
            _ = try writer.finish()

            var args = ["-t", target.path]
            if let password { args = ["-P", password] + args }
            let result = try run("/usr/bin/unzip", args)
            XCTAssertEqual(result.status, 0, "\(name) 未被系统 unzip 接受：\(result.output)")
            XCTAssertTrue(result.output.contains("No errors detected"), result.output)
        }
    }

    func testBsdtarCanReadTarAndGz() throws {
        let (source, _) = try makeSourceTree()
        for format in [ArchiveWriteFormat.tar, .tarGz, .tarBz2, .tarXz] {
            let target = workRoot.appendingPathComponent("external.\(format.fileExtension)")
            let writer = try ArchiveWriter(
                destination: target,
                options: ArchiveWriteOptions(format: format)
            )
            try writer.add(source, as: "src")
            _ = try writer.finish()

            let result = try run("/usr/bin/bsdtar", ["-tf", target.path])
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains("src/docs/中文 文件名.txt"), result.output)
            XCTAssertTrue(result.output.contains("src/deep/a/b/c/d/nested.txt"), result.output)
        }
    }

    // MARK: - Misc

    func testCancellationStopsTheJob() throws {
        let (source, _) = try makeSourceTree()
        let target = workRoot.appendingPathComponent("cancelled.zip")
        let writer = try ArchiveWriter(destination: target, options: ArchiveWriteOptions())
        writer.cancel()
        XCTAssertThrowsError(try writer.add(source, as: "src")) { error in
            XCTAssertEqual(error as? ArchiveError, .cancelled)
        }
    }

    func testExistingTargetIsNotSilentlyOverwritten() throws {
        let target = workRoot.appendingPathComponent("exists.zip")
        try Data("keep me".utf8).write(to: target)
        XCTAssertThrowsError(try ArchiveWriter(destination: target, options: ArchiveWriteOptions()))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep me")
    }

    // MARK: - Process

    private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
