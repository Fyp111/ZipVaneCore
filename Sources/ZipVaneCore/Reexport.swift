import ZipVaneFoundation

/// 把 `ZipVaneFoundation`（ArchiveFormat / ContentSniffer / ContentInspector /
/// FileSizeFormat）随 `ZipVaneCore` 一起再导出：历史上这组类型住在 Core 里，
/// 全仓大量 `import ZipVaneCore` 的调用点无需逐个改 import。
///
/// 边界约定：**新代码**若只需要类型知识 / 格式化（不碰引擎），请直接
/// `import ZipVaneFoundation`——文件层与预览层已经只依赖它，不再链接
/// CUnrar / CZlib。此文件仅作存量兼容。
@_exported import ZipVaneFoundation
