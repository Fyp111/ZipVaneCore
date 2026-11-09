#ifndef UNRAR_BRIDGE_H
#define UNRAR_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// C bridge over the vendored UnRAR library. The interface is plain C so the
/// Swift package can import it without any C++ interop.

typedef struct unrar_bridge_callbacks {
    /// Opaque context passed back to every callback.
    void *context;
    /// Progress + cancellation. Called with the running number of processed
    /// bytes and the total declared by the archive headers. Return nonzero to
    /// abort the whole operation (the bridge then reports
    /// UNRAR_BRIDGE_CANCELLED).
    int (*on_progress)(void *context, uint64_t processed, uint64_t total);
    /// Called when the archive needs a password. Fill `out` (UTF-8, capacity
    /// bytes, NUL-terminated) and return its length, or return a negative
    /// value to fail with UNRAR_BRIDGE_MISSING_PASSWORD.
    int (*on_password)(void *context, char *out, int capacity);
} unrar_bridge_callbacks;

#define UNRAR_BRIDGE_OK                 0
#define UNRAR_BRIDGE_CANCELLED         -1
#define UNRAR_BRIDGE_MISSING_PASSWORD  -2
#define UNRAR_BRIDGE_BAD_ARGUMENT      -3
/* positive values (1..255) are UnRAR error codes (ERAR_*) forwarded as-is */

/* Mirror of the ERAR_* codes from dll.h that Swift needs. dll.h itself is a
   C++ header, so the Swift module only sees this one. */
#define UNRAR_BRIDGE_ERAR_BAD_DATA         12
#define UNRAR_BRIDGE_ERAR_BAD_ARCHIVE      13
#define UNRAR_BRIDGE_ERAR_EOPEN            15
#define UNRAR_BRIDGE_ERAR_MISSING_PASSWORD 22
#define UNRAR_BRIDGE_ERAR_BAD_PASSWORD     24

/// Extracts every entry of the archive into `destDir` (created on demand).
/// File timestamps and directory structure follow the archive.
int unrar_extract_all(const char *archivePath,
                      const char *destDir,
                      const char *password,          /* NULL when none */
                      const unrar_bridge_callbacks *callbacks, /* NULL allowed */
                      char *errText,                 /* NULL allowed */
                      int errTextCapacity);

/// Extracts one entry (matched by its exact stored name) into
/// `destDir/<basename>`. Returns UNRAR_BRIDGE_OK or an error code; when the
/// entry is not present the error is forwarded as ERAR_EOPEN with errText
/// "entry not found".
int unrar_extract_single(const char *archivePath,
                         const char *entryName,
                         const char *destDir,
                         const char *password,
                         char *errText,
                         int errTextCapacity);

/// Extracts one regular-file entry matched by (unpacked size, file CRC32,
/// occurrence) instead of its name. Legacy RAR4 names can be stored in a
/// non-UTF-8 code page (e.g. GBK); the host's decoded name and the name UnRAR
/// derives internally can disagree, while size + CRC stay byte-exact. When
/// several entries share the same pair, `occurrence` selects the n-th (0-based)
/// among files. The extracted data lands at `destDir/entry.bin`.
int unrar_extract_single_by_id(const char *archivePath,
                               const char *destDir,
                               uint64_t unpackedSize,
                               uint32_t fileCRC,
                               int occurrence,
                               const char *password,
                               char *errText,
                               int errTextCapacity);

#ifdef __cplusplus
}
#endif

#endif /* UNRAR_BRIDGE_H */
