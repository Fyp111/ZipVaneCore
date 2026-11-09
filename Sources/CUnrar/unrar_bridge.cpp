// C++ bridge between Swift and the vendored UnRAR library (dll mode).
//
// The vendored sources live in the `unrar/` folder and are compiled with
// -DRARDLL, which exposes the stable C API declared in dll.hpp while
// excluding the command-line main(). This file is the only translation unit
// that talks to UnRAR; everything Swift sees is the plain C header in
// include/unrar_bridge.h.
#include "rar.hpp"   // defines _UNIX and, under RARDLL, pulls in dll.hpp
#include <string>
#include <cstring>

#include "unrar_bridge.h"

namespace {

struct BridgeState {
    unrar_bridge_callbacks callbacks{};
    uint64_t processed = 0;
    uint64_t total = 0;
};

int CALLBACK bridgeCallback(UINT msg, LPARAM userData, LPARAM p1, LPARAM p2) {
    auto *state = reinterpret_cast<BridgeState *>(userData);
    if (state == nullptr) {
        return 1;
    }
    switch (msg) {
    case UCM_PROCESSDATA:
        // P2 carries the number of bytes processed in this chunk.
        state->processed += static_cast<uint64_t>(p2);
        if (state->callbacks.on_progress != nullptr &&
            state->callbacks.on_progress(state->callbacks.context,
                                         state->processed, state->total) != 0) {
            return -1; // non-zero aborts the current operation
        }
        return 1;
    case UCM_NEEDPASSWORDW: {
        auto *out = reinterpret_cast<wchar_t *>(p1);
        const int capacity = static_cast<int>(p2);
        if (capacity <= 0 || state->callbacks.on_password == nullptr) {
            return -1;
        }
        char utf8[MAXPASSWORD * 4];
        const int length = state->callbacks.on_password(state->callbacks.context,
                                                        utf8, static_cast<int>(sizeof(utf8)));
        if (length < 0) {
            return -1;
        }
        std::string narrow(utf8, static_cast<size_t>(length));
        std::wstring wide;
        if (!CharToWide(narrow, wide) || wide.empty()) {
            return -1;
        }
        wcsncpy(out, wide.c_str(), static_cast<size_t>(capacity) - 1);
        out[capacity - 1] = L'\0';
        return 1;
    }
    default:
        return 1;
    }
}

void copyError(char *errText, int capacity, const char *message) {
    if (errText == nullptr || capacity <= 0) {
        return;
    }
    std::strncpy(errText, message, static_cast<size_t>(capacity - 1));
    errText[capacity - 1] = '\0';
}

HANDLE openArchive(const char *archivePath, int mode, BridgeState *state, int *openResult) {
    RAROpenArchiveDataEx open{};
    open.ArcName = const_cast<char *>(archivePath);
    open.OpenMode = mode;
    open.Callback = state != nullptr ? bridgeCallback : nullptr;
    open.UserData = reinterpret_cast<LPARAM>(state);
    if (state != nullptr) {
        state->callbacks.on_progress = nullptr; // set per use below
        state->callbacks.on_password = nullptr;
    }
    HANDLE archive = RAROpenArchiveEx(&open);
    *openResult = open.OpenResult;
    return archive;
}

uint64_t headerUnpSize(const RARHeaderDataEx &header) {
    return (static_cast<uint64_t>(header.UnpSizeHigh) << 32) | header.UnpSize;
}

/// Walks the whole archive once (skipping payloads) to sum the declared
/// output sizes so the progress callbacks have a denominator. The archive is
/// closed again; callers reopen it for the real extraction pass.
int measureTotal(const char *archivePath, const unrar_bridge_callbacks *callbacks,
                 uint64_t *total, char *errText, int errTextCapacity) {
    BridgeState probe;
    if (callbacks != nullptr) {
        probe.callbacks = *callbacks;
        probe.callbacks.on_progress = nullptr; // no progress while measuring
    }
    int openResult = 0;
    HANDLE archive = openArchive(archivePath, RAR_OM_LIST_INCSPLIT, &probe, &openResult);
    if (openResult != 0) {
        copyError(errText, errTextCapacity, "cannot open archive");
        return openResult;
    }
    RARHeaderDataEx header{};
    int result = 0;
    while ((result = RARReadHeaderEx(archive, &header)) == ERAR_SUCCESS) {
        if ((header.Flags & RHDF_DIRECTORY) == 0) {
            *total += headerUnpSize(header);
        }
        if (RARProcessFile(archive, RAR_SKIP, nullptr, nullptr) != 0) {
            result = ERAR_UNKNOWN;
            break;
        }
    }
    RARCloseArchive(archive);
    if (result != ERAR_END_ARCHIVE && result != ERAR_SUCCESS) {
        if (result == ERAR_MISSING_PASSWORD || result == ERAR_BAD_PASSWORD) {
            return result;
        }
        copyError(errText, errTextCapacity, "cannot list archive contents");
        return result != ERAR_SUCCESS ? result : ERAR_UNKNOWN;
    }
    return 0;
}

int runExtract(HANDLE archive, const char *destDir, const char *onlyEntry,
               const uint64_t *matchSize, const uint32_t *matchCRC, int matchOccurrence,
               bool *matched, char *errText, int errTextCapacity) {
    RARHeaderDataEx header{};
    int result = 0;
    int identitySeen = 0;
    while ((result = RARReadHeaderEx(archive, &header)) == ERAR_SUCCESS) {
        bool selected;
        if (matchSize != nullptr) {
            // Identity match by (unpacked size, CRC32, occurrence) — immune to
            // legacy code-page name mismatches. Directories carry no payload
            // and BLAKE2-hashed RAR5 entries report FileCRC == 0.
            const bool isFile = (header.Flags & RHDF_DIRECTORY) == 0;
            const bool idMatch = headerUnpSize(header) == *matchSize &&
                                 static_cast<uint32_t>(header.FileCRC) == *matchCRC;
            if (isFile && idMatch) {
                selected = identitySeen >= matchOccurrence;
                identitySeen++;
            } else {
                selected = false;
            }
        } else if (onlyEntry != nullptr) {
            selected = std::strcmp(header.FileName, onlyEntry) == 0;
        } else {
            selected = true;
        }
        if (!selected) {
            if (RARProcessFile(archive, RAR_SKIP, nullptr, nullptr) != 0) {
                copyError(errText, errTextCapacity, header.FileName);
                return ERAR_UNKNOWN;
            }
            continue;
        }
        std::string target;
        std::wstring wideTarget;
        if (matchSize != nullptr) {
            // Identity-matched extraction lands flat under a fixed ASCII name;
            // the caller reads the only file in destDir afterwards.
            target = std::string(destDir) + "/entry.bin";
            if (!CharToWide(target, wideTarget)) {
                copyError(errText, errTextCapacity, "cannot encode destination path");
                return ERAR_ECREATE;
            }
            result = RARProcessFileW(archive, RAR_EXTRACT, nullptr, &wideTarget[0]);
        } else if (onlyEntry != nullptr) {
            // Write the single entry flat into destDir under its base name.
            const char *slash = std::strrchr(onlyEntry, '/');
            target = std::string(destDir) + "/" + (slash != nullptr ? slash + 1 : onlyEntry);
            if (!CharToWide(target, wideTarget)) {
                copyError(errText, errTextCapacity, "cannot encode destination path");
                return ERAR_ECREATE;
            }
            result = RARProcessFileW(archive, RAR_EXTRACT, nullptr, &wideTarget[0]);
        } else {
            result = RARProcessFile(archive, RAR_EXTRACT, const_cast<char *>(destDir), nullptr);
        }
        if (result != ERAR_SUCCESS && result != ERAR_END_ARCHIVE) {
            copyError(errText, errTextCapacity, header.FileName);
            return result;
        }
        if (onlyEntry != nullptr || matchSize != nullptr) {
            *matched = true;
            return ERAR_SUCCESS;
        }
    }
    if ((onlyEntry != nullptr || matchSize != nullptr) && !*matched) {
        copyError(errText, errTextCapacity, "entry not found");
        return ERAR_EOPEN;
    }
    if (result != ERAR_END_ARCHIVE) {
        copyError(errText, errTextCapacity, "cannot read archive header");
        return result != ERAR_SUCCESS ? result : ERAR_UNKNOWN;
    }
    return ERAR_SUCCESS;
}

int extractCommon(const char *archivePath, const char *destDir, const char *onlyEntry,
                  const uint64_t *matchSize, const uint32_t *matchCRC, int matchOccurrence,
                  const char *password, const unrar_bridge_callbacks *callbacks,
                  char *errText, int errTextCapacity) {
    if (archivePath == nullptr || destDir == nullptr) {
        copyError(errText, errTextCapacity, "bad argument");
        return UNRAR_BRIDGE_BAD_ARGUMENT;
    }
    if (onlyEntry == nullptr && matchSize == nullptr) {
        ::mkdir(destDir, 0755); // unrar creates nested directories itself
    }

    uint64_t total = 0;
    if (onlyEntry == nullptr && matchSize == nullptr) {
        int measured = measureTotal(archivePath, callbacks, &total, errText, errTextCapacity);
        if (measured != 0) {
            return measured;
        }
    }

    BridgeState state;
    if (callbacks != nullptr) {
        state.callbacks = *callbacks;
    }
    state.total = total;

    int openResult = 0;
    HANDLE archive = openArchive(archivePath, RAR_OM_EXTRACT, &state, &openResult);
    if (openResult != 0) {
        copyError(errText, errTextCapacity, "cannot open archive");
        return openResult;
    }
    if (password != nullptr && *password != '\0') {
        RARSetPassword(archive, const_cast<char *>(password));
    }
    bool matched = false;
    const int result = runExtract(archive, destDir, onlyEntry, matchSize, matchCRC,
                                  matchOccurrence, &matched, errText, errTextCapacity);
    RARCloseArchive(archive);
    return result;
}

} // namespace

int unrar_extract_all(const char *archivePath, const char *destDir, const char *password,
                      const unrar_bridge_callbacks *callbacks,
                      char *errText, int errTextCapacity) {
    return extractCommon(archivePath, destDir, nullptr, nullptr, nullptr, 0,
                         password, callbacks, errText, errTextCapacity);
}

int unrar_extract_single(const char *archivePath, const char *entryName, const char *destDir,
                         const char *password, char *errText, int errTextCapacity) {
    if (entryName == nullptr) {
        copyError(errText, errTextCapacity, "bad argument");
        return UNRAR_BRIDGE_BAD_ARGUMENT;
    }
    return extractCommon(archivePath, destDir, entryName, nullptr, nullptr, 0,
                         password, nullptr, errText, errTextCapacity);
}

int unrar_extract_single_by_id(const char *archivePath, const char *destDir,
                               uint64_t unpackedSize, uint32_t fileCRC, int occurrence,
                               const char *password, char *errText, int errTextCapacity) {
    if (destDir == nullptr || occurrence < 0) {
        copyError(errText, errTextCapacity, "bad argument");
        return UNRAR_BRIDGE_BAD_ARGUMENT;
    }
    return extractCommon(archivePath, destDir, nullptr, &unpackedSize, &fileCRC,
                         occurrence, password, nullptr, errText, errTextCapacity);
}
