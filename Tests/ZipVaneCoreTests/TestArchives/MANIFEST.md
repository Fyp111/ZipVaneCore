# 测试压缩包清单

由 `Tools/make_test_archives.py` 自动生成，请勿手工修改。

| 文件 | 说明 | 条目 | 大小 | CRC32 | SHA-256（前 16 位）|
| --- | --- | --- | --- | --- | --- |
| `supported/01_zip_store.zip` | ZIP 未压缩（store） | 15 项 | 812.0 KB | BA47A977 | `3b0609412c67663a` |
| `supported/02_zip_deflate.zip` | ZIP Deflate，最常用 | 15 项 | 142.0 KB | 9CE1D6F3 | `a17149bff608f3d1` |
| `supported/03_zip_zip64.zip` | ZIP64 扩展字段 | 15 项 | 142.0 KB | 9CE1D6F3 | `a17149bff608f3d1` |
| `supported/04_zip_encrypted.zip` | 传统 ZipCrypto 加密，密码 zipvane | 19 项 | 144.7 KB | D1750601 | `0b5742bd76143ece` |
| `supported/05_zip_unicode.zip` | 中文文件名与内容 | 15 项 | 142.0 KB | 9CE1D6F3 | `a17149bff608f3d1` |
| `supported/08_zip_bzip2.zip` | ZIP method 12（BZIP2），zipx 常见 | 15 项 | 123.3 KB | C31DE48B | `724846f38539c5a1` |
| `supported/09_zip_lzma.zip` | ZIP method 14（LZMA），zipx 常见 | 15 项 | 104.1 KB | C715A188 | `391bf98893d5f19d` |
| `supported/06_zip_many_entries.zip` | 2000 个小文件，解析性能 | 2000 项 | 248.9 KB | 217C930B | `495e2cab4317f06b` |
| `supported/07_zip_empty.zip` | 合法空包，空状态界面 | 0 项 | 22 B | D7CBC50E | `8739c76e681f9009` |
| `supported/10_tar.tar` | TAR（PAX 扩展头） | 19 项 | 850.0 KB | 60C7D96B | `92a67f810614c5fa` |
| `supported/11_tar_gz.tar.gz` | TAR + GZIP | 19 项 | 144.6 KB | 2392AC67 | `c1a6f1139b22d16f` |
| `supported/12_tgz.tgz` | TAR + GZIP 复合后缀 | 19 项 | 144.6 KB | 167F0794 | `6f3a28305a93ec50` |
| `supported/13_single.gz` | 裸 GZIP（内层非 TAR） | 单文件 | 42.8 KB | 6EBD7849 | `ee8493eff6326bdc` |
| `supported/20_7z_lzma2.7z` | 7z / LZMA2（默认） | 20 项 | 102.9 KB | 02B9B1FF | `932f72b31981a929` |
| `supported/21_7z_lzma1.7z` | 7z / LZMA1 | 20 项 | 103.5 KB | BE3B97ED | `87f49442861e5acc` |
| `supported/22_7z_copy.7z` | 7z / 仅封装不压缩 | 20 项 | 810.9 KB | 9B6F06E0 | `55b02d96fea1796c` |
| `supported/23_7z_delta.7z` | 7z / Delta 滤波 | 20 项 | 110.8 KB | 58DFF066 | `4ea95f28d2530c6d` |
| `supported/24_7z_solid_lzma2.7z` | 7z / 高压缩比固实包 | 20 项 | 102.3 KB | BC569B37 | `f326d028b1b089a0` |
| `supported/25_7z_bzip2.7z` | 7z / BZip2 编码 | 20 项 | 124.4 KB | 3CD53523 | `1ecacf59d0170553` |
| `supported/26_7z_zstd.7z` | 7z / Zstandard 编码（7-Zip ZS） | 20 项 | 123.3 KB | 801F5145 | `386853e743bec34d` |
| `supported/30_rar4_store.rar` | RAR4 未压缩条目（手工构造） | store 条目 | 811.4 KB | BCF1C7E9 | `3a67b4e999220d97` |
| `supported/40_tar_bz2.tar.bz2` | TAR + BZIP2 | 19 项 | 125.2 KB | 853641E4 | `8db8a50c009378b1` |
| `supported/41_tar_xz.tar.xz` | TAR + XZ | 19 项 | 103.8 KB | 6751295F | `2b65bb6eeeab463a` |
| `supported/42_single.bz2` | 裸 BZIP2（内层非 TAR） | 单文件 | 24.6 KB | FFFE6AD2 | `11bc453662b7f785` |
| `supported/43_single.xz` | 裸 XZ（内层非 TAR） | 单文件 | 4.8 KB | AB3E2B5F | `daf3fb7267043b98` |
| `supported/44_7z_bcj_x86.7z` | 7z BCJ x86 滤波 | 20 项 | 102.9 KB | 2A85C9A3 | `a1827873dd39f20d` |
| `supported/57_7z_bcj_arm.7z` | 7z BCJ ARM 滤波 | 20 项 | 102.9 KB | 18AE41B3 | `d7824d9ffd97ef21` |
| `supported/58_7z_bcj_armthumb.7z` | 7z BCJ ARMThumb 滤波 | 20 项 | 102.9 KB | E5CADF82 | `98216ca5dc9e64e0` |
| `supported/59_7z_bcj_sparc.7z` | 7z BCJ SPARC 滤波 | 20 项 | 102.9 KB | 084E75A2 | `40137ac99f2e6f63` |
| `supported/45_xz_bcj_arm.tar.xz` | XZ + BCJ ARM 滤波 | 19 项 | 103.8 KB | 02CDD6FC | `2e54ec88a086f762` |
| `supported/46_xz_bcj_armthumb.tar.xz` | XZ + BCJ ARMThumb 滤波 | 19 项 | 103.8 KB | 16AA61AD | `299650b6559dacff` |
| `supported/47_xz_bcj_ppc.tar.xz` | XZ + BCJ PowerPC 滤波 | 19 项 | 103.8 KB | 3631EE62 | `fd2c2a92ad922428` |
| `supported/48_xz_bcj_sparc.tar.xz` | XZ + BCJ SPARC 滤波 | 19 项 | 103.8 KB | 8EE49637 | `e2de70484b3421a9` |
| `supported/49_zip_zstd.zip` | ZIP method 93（Zstandard），Win11 资源管理器可打开 | 8 项 | 124.2 KB | 60383488 | `cb589aaa7ab5e007` |
| `supported/50_single.zst` | 裸 ZSTD，不写内容大小（走窗口描述符） | 单文件 | 27.0 KB | 3E521477 | `42fa67f214e4fba0` |
| `supported/51_multi_frame.zst` | ZSTD 多帧串联（两个 frame） | 单文件 | 25.8 KB | F653CBCA | `f5cb224a59222dfb` |
| `supported/52_checksum.zst` | ZSTD XXH64 内容校验 | 单文件 | 27.0 KB | 757F1FF6 | `2de3e6403c9f9004` |
| `supported/53_tar_zst.tar.zst` | TAR + ZSTD | 19 项 | 124.8 KB | 807B8F97 | `831d92b27c21cdb3` |
| `supported/54_single.lz4` | 裸 LZ4，依赖块（linked）+ 块/内容校验 | 单文件 | 73.8 KB | 5A4015F1 | `6ca718ef335ce4d4` |
| `supported/55_indep.lz4` | 裸 LZ4，独立块（independent），64 KB 块 | 单文件 | 74.1 KB | E804A647 | `12f9cff1ef6b16da` |
| `supported/56_tar_lz4.tar.lz4` | TAR + LZ4 | 19 项 | 174.1 KB | 4105EBAD | `d8aadc3a9f5b7e49` |
| `limited/60_xz_bcj_ia64.tar.xz` | XZ + BCJ IA64，解码器在路线图中 | 19 项 | 103.8 KB | 4513AA9A | `9ca1dc651a6dca82` |
| `limited/61_7z_bcj_ia64.7z` | 7z BCJ IA64，解码器在路线图中 | 20 项 | 102.9 KB | D29CC37D | `49a7e2b357bd7f65` |
| `limited/62_7z_brotli.7z` | 7z Brotli 编码，缺少解码器 | 20 项 | 129.8 KB | 11983477 | `f3f0df5f64e2d21a` |
| `limited/63_7z_ppmd.7z` | 7z PPMd 编码，缺少解码器 | 20 项 | 131.1 KB | 91B34701 | `5fcb7ca1f4553fb9` |
| `broken/90_truncated.zip` | 截断的 ZIP，应报错不崩溃 | 无法解析（BadZipFile） | 78.1 KB | D5DF2669 | `9493b922e7363a01` |
| `broken/91_corrupt_crc.zip` | 数据被篡改，CRC 校验应失败 | 15 项 | 142.0 KB | 72DA61FF | `bfd5d25a2c45bb5a` |
| `broken/92_zip_slip.zip` | 路径穿越（../ 与绝对路径） | 3 项 | 423 B | A62B61D0 | `5715104358978e76` |
| `broken/93_random.bin` | 随机字节，不应被识别为压缩包 | - | 4.0 KB | 4A9D36C6 | `f600eca824e84a43` |
| `broken/94_tar_huge_size.tar` | TAR 声明 64 位超大 size，绝不能崩溃 | 无法解析（ValueError） | 1.0 KB | 8F985FF4 | `8b6d9ba1f7a6c8ff` |
| `broken/95_tar_size_round_up.tar` | TAR size 在 512 对齐时溢出 | 无法解析（ValueError） | 1.0 KB | FC3082B5 | `8aac311e25566f63` |
| `broken/96_zip64_bad_offset.zip` | ZIP64 本地头偏移为 2^64-1 | 1 项 | 173 B | FEF91E87 | `f0708793661eac3a` |
| `broken/97_deflate_bomb.zip` | 声明 100 字节却解出 16 MB，必须被上限拦住 | 1 项 | 16.0 KB | 02A8FBDA | `118eeaed80d914d0` |
| `broken/98_tar_symlink_escape.tar` | TAR 符号链接指向包外，不得创建也不得逃逸 | 2 项 | 2.5 KB | CFB45875 | `5705da982e003efc` |
| `broken/99_tar_special_entries.tar` | TAR fifo / 设备节点，应跳过而不是造 0 字节文件 | 3 项 | 3.0 KB | 66385B7C | `13bb8bdebdb1398e` |
| `broken/100_zip_long_name.zip` | 文件名超过 APFS 上限，只应跳过该条目 | 1 项 | 715 B | 89873908 | `6cb21521e9e70316` |

## 说明

- 加密样本的密码统一为 `zipvane`。
- `supported/` 中的文件当前版本必须能正常浏览与解压。
- `limited/` 中的文件能被识别，但内层编码（BCJ IA64 / Brotli / PPMd）尚无解码器，用于验证 App 的「暂不支持」提示而不是静默出错。
- RAR 只有 store 条目可解；RAR 压缩数据（method 0x31-0x35）仍不支持，工具链里没有可用的打包器，因此没有样本。
- `broken/` 用于验证容错：不应崩溃、不应写到目标目录之外。

重新生成：`python3 Tools/make_test_archives.py`
