// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZipVaneCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "ZipVaneCore", targets: ["ZipVaneCore"]),
        // 独立产品：文件类型知识与格式化（ArchiveFormat / ContentSniffer /
        // ContentInspector / FileSizeFormat）。文件层、预览层只链接它，
        // 不必拖上 CUnrar / CZlib 等引擎底座。
        .library(name: "ZipVaneFoundation", targets: ["ZipVaneFoundation"])
    ],
    dependencies: [
        // 多语言运行时：错误文案与格式/选项描述走 L10n 表（纯 Swift，零第三方）。
        .package(url: "https://github.com/Fyp111/ZipVaneL10n.git", from: "0.1.0")
    ],
    targets: [
        // Vendored UnRAR (freeware license, see unrar/license.txt). Built in
        // dll mode (-DRARDLL) and reached only through the plain C bridge in
        // include/unrar_bridge.h, so the Swift code never touches C++.
        .target(
            name: "CUnrar",
            exclude: [
                // Everything the UnRAR makefile does not build in dll mode:
                // Windows-only back ends, unity-compiled fragments (e.g.
                // unpack.cpp includes unpack30.cpp), recovery-volume tools and
                // the precompiled-header helper. Verified against the
                // OBJECTS/LIB_OBJ lists in unrar's makefile.
                "unrar/arccmt.cpp", "unrar/blake2s_sse.cpp", "unrar/blake2sp.cpp",
                "unrar/cmdfilter.cpp", "unrar/cmdmix.cpp", "unrar/coder.cpp",
                "unrar/crypt1.cpp", "unrar/crypt2.cpp", "unrar/crypt3.cpp",
                "unrar/crypt5.cpp", "unrar/hardlinks.cpp", "unrar/isnt.cpp",
                "unrar/log.cpp", "unrar/model.cpp", "unrar/motw.cpp",
                "unrar/rarpch.cpp", "unrar/recvol.cpp", "unrar/recvol3.cpp",
                "unrar/recvol5.cpp", "unrar/rs.cpp", "unrar/suballoc.cpp",
                "unrar/threadmisc.cpp", "unrar/uicommon.cpp", "unrar/uiconsole.cpp",
                "unrar/uisilent.cpp", "unrar/ulinks.cpp",
                "unrar/unpack15.cpp", "unrar/unpack20.cpp", "unrar/unpack30.cpp",
                "unrar/unpack50.cpp", "unrar/unpack50frag.cpp", "unrar/unpack50mt.cpp",
                "unrar/unpackinline.cpp", "unrar/uowners.cpp",
                "unrar/win32acl.cpp", "unrar/win32lnk.cpp", "unrar/win32stm.cpp",
                // Windows-only: Mark-of-the-Web 与系统版本探测在 Apple 上无意义。
                "unrar/motw.cpp", "unrar/isnt.cpp"
            ],
            cxxSettings: [
                .define("RARDLL"),
                .define("_FILE_OFFSET_BITS", to: "64"),
                .define("_LARGEFILE_SOURCE"),
                .define("RAR_SMP"),
                .headerSearchPath("unrar")
            ]
        ),
        .target(
            name: "CZlib",
            linkerSettings: [
                // System zlib: the only way to pick a DEFLATE level (Apple's
                // Compression framework has no level knob).
                .linkedLibrary("z")
            ]
        ),
        // 文件类型知识与格式化：引擎和业务层的共同底座，零 C/C++ 依赖。
        .target(
            name: "ZipVaneFoundation",
            dependencies: [
                .product(name: "ZipVaneL10n", package: "ZipVaneL10n")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ZipVaneCore",
            dependencies: [
                "CUnrar",
                "CZlib",
                "ZipVaneFoundation",
                .product(name: "ZipVaneL10n", package: "ZipVaneL10n")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                // System libbz2 for TAR.BZ2 packing (available on iOS and macOS).
                .linkedLibrary("bz2"),
                .linkedLibrary("c++")
            ]
        ),
        .testTarget(
            name: "ZipVaneCoreTests",
            dependencies: ["ZipVaneCore"],
            resources: [
                .copy("Resources/earth.jpg"),
                .copy("Resources/解压缩示例.zip"),
                .copy("TestArchives")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ],
    cxxLanguageStandard: .cxx17
)
