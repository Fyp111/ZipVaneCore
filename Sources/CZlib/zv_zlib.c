#include "include/zv_zlib.h"

#include <stdlib.h>
#include <zlib.h>

/// zlib's own stream struct is hidden behind this pointer so Swift never has to
/// mirror `z_stream`'s layout (that is what would break between platforms).
struct zv_deflate_stream {
    z_stream z;
};

zv_deflate_stream *zv_deflate_open(int level) {
    if (level < 0) level = 0;
    if (level > 9) level = 9;

    zv_deflate_stream *stream = (zv_deflate_stream *)calloc(1, sizeof(*stream));
    if (stream == NULL) return NULL;

    // windowBits = -15: raw deflate, which is exactly what a ZIP method-8
    // payload and a GZIP body carry. memLevel 8 and the default strategy are
    // zlib's own defaults for the levels we expose.
    if (deflateInit2(&stream->z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        free(stream);
        return NULL;
    }
    return stream;
}

int zv_deflate_step(zv_deflate_stream *stream,
                    const uint8_t *src, size_t src_len,
                    int finish,
                    uint8_t *dst, size_t dst_cap,
                    size_t *consumed, size_t *produced, int *done) {
    if (stream == NULL || dst == NULL) return -1;

    z_stream *z = &stream->z;
    uInt input = (uInt)src_len;
    uInt output = (uInt)dst_cap;

    z->next_in = (Bytef *)src;
    z->avail_in = input;
    z->next_out = (Bytef *)dst;
    z->avail_out = output;

    int status = deflate(z, finish ? Z_FINISH : Z_NO_FLUSH);

    if (consumed != NULL) *consumed = (size_t)(input - z->avail_in);
    if (produced != NULL) *produced = (size_t)(output - z->avail_out);
    if (done != NULL) *done = (status == Z_STREAM_END) ? 1 : 0;

    if (status == Z_STREAM_ERROR || status == Z_DATA_ERROR || status == Z_MEM_ERROR) {
        return -1;
    }
    return 0;
}

void zv_deflate_close(zv_deflate_stream *stream) {
    if (stream == NULL) return;
    deflateEnd(&stream->z);
    free(stream);
}

// MARK: - Decoder

struct zv_inflate_stream {
    z_stream z;
};

zv_inflate_stream *zv_inflate_open(void) {
    zv_inflate_stream *stream = (zv_inflate_stream *)calloc(1, sizeof(*stream));
    if (stream == NULL) return NULL;
    if (inflateInit2(&stream->z, -15) != Z_OK) {
        free(stream);
        return NULL;
    }
    return stream;
}

int zv_inflate_step(zv_inflate_stream *stream,
                    const uint8_t *src, size_t src_len,
                    uint8_t *dst, size_t dst_cap,
                    size_t *consumed, size_t *produced, int *done) {
    if (stream == NULL || dst == NULL) return -1;

    z_stream *z = &stream->z;
    uInt input = (uInt)src_len;
    uInt output = (uInt)dst_cap;

    z->next_in = (Bytef *)src;
    z->avail_in = input;
    z->next_out = (Bytef *)dst;
    z->avail_out = output;

    int status = inflate(z, Z_NO_FLUSH);

    // zlib stops exactly at Z_STREAM_END, so avail_in is the honest leftover.
    if (consumed != NULL) *consumed = (size_t)(input - z->avail_in);
    if (produced != NULL) *produced = (size_t)(output - z->avail_out);
    if (done != NULL) *done = (status == Z_STREAM_END) ? 1 : 0;

    if (status == Z_STREAM_ERROR || status == Z_DATA_ERROR
        || status == Z_MEM_ERROR || status == Z_NEED_DICT) {
        return -1;
    }
    return 0;
}

void zv_inflate_close(zv_inflate_stream *stream) {
    if (stream == NULL) return;
    inflateEnd(&stream->z);
    free(stream);
}
