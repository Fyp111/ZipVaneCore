# ZipVaneCore

ZipVane 的归档引擎与文件类型基础包。提供压缩、解压、加密 ZIP、文件类型嗅探和格式化能力。

## 平台

- iOS 17+
- macOS 14+

## 安装

```swift
dependencies: [
    .package(url: "https://github.com/fuyunpeng/ZipVaneCore.git", from: "0.1.0")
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
