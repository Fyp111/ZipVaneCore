#ifndef ZV_ZLIB_H
#define ZV_ZLIB_H

#include <stddef.h>
#include <stdint.h>

/// Minimal raw-DEFLATE encoder shim over the system zlib.
///
/// Apple's Compression framework exposes no compression level at all, but the
/// ZIP/GZIP formats expect raw deflate streams at a caller-chosen level — so
/// this C target wraps `deflateInit2` (windowBits = -15 → no zlib header, no
/// checksum) and lets Swift drive the loop. Linking is `-lz`, a system library
/// on both iOS and macOS; there is no third-party code here.
#ifdef __cplusplus
extern "C" {
#endif

typedef struct zv_deflate_stream zv_deflate_stream;

/// Opens an encoder. `level` is 0...9 (out-of-range values are clamped).
/// Returns NULL when zlib refuses to initialise.
zv_deflate_stream *zv_deflate_open(int level);

/// Feeds one buffer and drains into `dst`.
///
/// - `finish` = 1 flushes the final block (call again with empty input until
///   `done` is 1 when the output buffer filled up).
/// - `consumed` / `produced` report progress; `done` becomes 1 at stream end.
/// - Returns 0 on success, -1 on a zlib error.
int zv_deflate_step(zv_deflate_stream *stream,
                    const uint8_t *src, size_t src_len,
                    int finish,
                    uint8_t *dst, size_t dst_cap,
                    size_t *consumed, size_t *produced, int *done);

void zv_deflate_close(zv_deflate_stream *stream);

/// Raw-DEFLATE decoder over the system zlib.
///
/// Apple's Compression framework reports the input buffer as fully consumed when
/// the stream ends, so the caller cannot tell where the deflate data stopped —
/// which is exactly what a GZIP trailer / a second member hangs on. zlib's
/// `inflate` stops at `Z_STREAM_END` and leaves `avail_in` untouched, so the
/// exact boundary is available.
typedef struct zv_inflate_stream zv_inflate_stream;

/// Opens a raw-DEFLATE decoder (windowBits = -15). NULL on failure.
zv_inflate_stream *zv_inflate_open(void);

/// Feeds one buffer and drains into `dst`.
///
/// - `consumed` counts the bytes zlib actually used — the rest of the buffer is
///   untouched and belongs to whatever follows the stream.
/// - `done` becomes 1 at `Z_STREAM_END`.
/// - Returns 0 on success, -1 on a zlib error (invalid data included).
int zv_inflate_step(zv_inflate_stream *stream,
                    const uint8_t *src, size_t src_len,
                    uint8_t *dst, size_t dst_cap,
                    size_t *consumed, size_t *produced, int *done);

void zv_inflate_close(zv_inflate_stream *stream);

#ifdef __cplusplus
}
#endif

#endif /* ZV_ZLIB_H */
