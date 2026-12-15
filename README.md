# ZipVaneCore

[![CI](https://github.com/Fyp111/ZipVaneCore/actions/workflows/ci.yml/badge.svg)](https://github.com/Fyp111/ZipVaneCore/actions/workflows/ci.yml)

ZipVane 的归档引擎与文件类型基础包。提供压缩、解压、加密 ZIP、文件类型嗅探和格式化能力。

## 定位（先看这里）

- **一句话**：ZipVane 的**解压/压缩引擎**——整套 App 里真正"干活"的底层，负责读各种压缩包并写出内容。
- **它解决什么**：把 ZIP / TAR / GZ / BZ2 / XZ / 7Z / RAR 的解码，以及 ZSTD / LZ4 / LZMA2 / AES 加密等算法封装成统一的 `Archive` 接口；上层不用碰 C 源码和字节流。
- **在体系中的位置**：引擎层，依赖 `ZipVaneL10n`（用于错误信息本地化）；`ZipVaneFiles` / `ZipVanePreview` / `ZipVaneKit` 都建立在它之上。
- **什么时候用**：需要打开某个压缩包、列出条目、解压、或创建压缩文件，且需要不依赖 UI、可后台执行。
- **什么时候不用**：只是浏览普通文件夹（用 `ZipVaneFiles`）、或要显示预览界面（用 `ZipVanePreview`）。
- **体系全图**：见 [ZipVaneKit 的整套体系地图](https://github.com/Fyp111/ZipVaneKit#整套体系地图)。

## 平台

- iOS 17+
- macOS 14+

## 安装

```swift
dependencies: [
    .package(url: "https://github.com/Fyp111/ZipVaneCore.git", from: "0.1.0")
]
```

## 产品

| Product | 说明 |
| --- | --- |
| `ZipVaneCore` | 归档引擎，包含 ZIP、TAR、GZ、BZ2、XZ、7Z 与 RAR 解压能力 |
| `ZipVaneFoundation` | 文件类型知识、格式词汇与格式化，不链接 C/C++ 引擎 |

## 依赖

- `ZipVaneL10n`

## 第三方组件

RAR 解压包含 UnRAR 免费版源码，许可全文位于 `Sources/CUnrar/unrar/license.txt`。

## 测试

```bash
swift test
```
