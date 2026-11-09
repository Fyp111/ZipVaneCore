import Foundation
import ZipVaneL10n
import CUnrar

/// Swift wrapper over the vendored UnRAR C bridge (`CUnrar`).
///
/// The vendored library is reached exclusively through this file; RarEngine
/// never calls the C API directly. Callbacks are C function pointers, so
/// closures travel through an unmanaged context box.
enum UnrarBridge {

    struct Callbacks {
        var onProgress: ((UInt64, UInt64) -> Bool)?
        var onPassword: (() -> String?)?

        init(
            onProgress: ((UInt64, UInt64) -> Bool)? = nil,
            onPassword: (() -> String?)? = nil
        ) {
            self.onProgress = onProgress
            self.onPassword = onPassword
        }
    }

    /// Context handed to the C callbacks. UnRAR invokes them on the calling
    /// thread only, so no locking is needed.
    private final class Context {
        let callbacks: Callbacks
        init(callbacks: Callbacks) { self.callbacks = callbacks }
    }

    /// Extracts the whole archive into `destDir`, creating it on demand.
    static func extractAll(
        archivePath: String,
        destDir: String,
        password: String?,
        callbacks: Callbacks = Callbacks()
    ) throws {
        try FileManager.default.createDirectory(
            atPath: destDir, withIntermediateDirectories: true
        )
        try withCallbacks(callbacks) { cCallbacks in
            var errText = [CChar](repeating: 0, count: 512)
            let code = errText.withUnsafeMutableBufferPointer { buffer in
                unrar_extract_all(
                    archivePath, destDir, password,
                    cCallbacks, buffer.baseAddress, Int32(buffer.count)
                )
            }
            return (code, errText)
        }
    }

    /// Extracts one entry (matched by its stored name) flat into `destDir`.
    /// Returns the written file's URL.
    @discardableResult
    static func extractSingle(
        archivePath: String,
        entryName: String,
        destDir: String,
        password: String?
    ) throws -> URL {
        try FileManager.default.createDirectory(
            atPath: destDir, withIntermediateDirectories: true
        )
        // The C bridge for single-entry extraction takes no callbacks.
        var errText = [CChar](repeating: 0, count: 512)
        let code = errText.withUnsafeMutableBufferPointer { buffer in
            unrar_extract_single(
                archivePath, entryName, destDir, password,
                buffer.baseAddress, Int32(buffer.count)
            )
        }
        if code != UNRAR_BRIDGE_OK {
            throw error(forCode: code, detail: String(cString: errText))
        }
        let base = (entryName as NSString).lastPathComponent
        return URL(fileURLWithPath: destDir).appendingPathComponent(base)
    }

    /// Extracts one entry matched by (unpacked size, CRC32, occurrence) —
    /// immune to legacy code-page name divergence between the host's decoded
    /// name and UnRAR's internal one. Returns the flat output file's URL.
    @discardableResult
    static func extractSingleById(
        archivePath: String,
        destDir: String,
        unpackedSize: UInt64,
        fileCRC: UInt32,
        occurrence: Int,
        password: String?
    ) throws -> URL {
        try FileManager.default.createDirectory(
            atPath: destDir, withIntermediateDirectories: true
        )
        var errText = [CChar](repeating: 0, count: 512)
        let code = errText.withUnsafeMutableBufferPointer { buffer in
            unrar_extract_single_by_id(
                archivePath, destDir, unpackedSize, fileCRC, Int32(occurrence), password,
                buffer.baseAddress, Int32(buffer.count)
            )
        }
        if code != UNRAR_BRIDGE_OK {
            throw error(forCode: code, detail: String(cString: errText))
        }
        return URL(fileURLWithPath: destDir).appendingPathComponent("entry.bin")
    }

    // MARK: - Error mapping

    static func error(forCode code: Int32, detail: String) -> ArchiveError {
        switch code {
        case UNRAR_BRIDGE_CANCELLED:
            return .cancelled
        case UNRAR_BRIDGE_MISSING_PASSWORD, UNRAR_BRIDGE_ERAR_MISSING_PASSWORD:
            return .passwordRequired
        case UNRAR_BRIDGE_ERAR_BAD_PASSWORD:
            return .wrongPassword
        case UNRAR_BRIDGE_ERAR_BAD_DATA:
            return .corruptArchive(reason: "RAR 数据校验失败\(detail.isEmpty ? "" : "：\(detail)")")
        case UNRAR_BRIDGE_ERAR_EOPEN where detail == "entry not found":
            return .entryNotFound(detail)
        case UNRAR_BRIDGE_ERAR_BAD_ARCHIVE, UNRAR_BRIDGE_ERAR_EOPEN:
            return .corruptArchive(reason: L10n.tr("RAR 文件损坏或不是有效的 RAR 归档"))
        default:
            return .corruptArchive(reason: "UnRAR 错误 \(code)\(detail.isEmpty ? "" : "：\(detail)")")
        }
    }

    // MARK: - Plumbing

    /// Builds the C callback struct around `callbacks`, runs `body` with it and
    /// maps non-zero exit codes onto `ArchiveError`.
    private static func withCallbacks(
        _ callbacks: Callbacks,
        body: (UnsafeMutablePointer<unrar_bridge_callbacks>?) -> (Int32, [CChar])
    ) throws {
        // The C API takes bare function pointers, so closures ride through an
        // unmanaged box passed as the user-data pointer.
        let context = Context(callbacks: callbacks)
        let contextPointer = Unmanaged.passUnretained(context).toOpaque()

        var cCallbacks = unrar_bridge_callbacks()
        cCallbacks.context = contextPointer
        if callbacks.onProgress != nil {
            cCallbacks.on_progress = { rawContext, processed, total in
                let box = Unmanaged<Context>.fromOpaque(rawContext!).takeUnretainedValue()
                guard let onProgress = box.callbacks.onProgress else { return 0 }
                return onProgress(processed, total) ? 0 : 1
            }
        }
        if callbacks.onPassword != nil {
            cCallbacks.on_password = { rawContext, out, capacity in
                let box = Unmanaged<Context>.fromOpaque(rawContext!).takeUnretainedValue()
                guard let onPassword = box.callbacks.onPassword,
                      let out, capacity > 0,
                      let provided = onPassword()
                else { return -1 }
                let utf8 = Array(provided.utf8.prefix(Int(capacity) - 1))
                utf8.withUnsafeBufferPointer { buffer in
                    if let base = buffer.baseAddress {
                        memcpy(out, base, utf8.count)
                    }
                }
                out[utf8.count] = 0
                return Int32(utf8.count)
            }
        }

        // The struct only has to live as long as the call; UnRAR uses it
        // strictly during the synchronous extract.
        let (code, errText) = withUnsafeMutablePointer(to: &cCallbacks) { pointer in
            body(pointer)
        }
        guard code == UNRAR_BRIDGE_OK else {
            throw error(forCode: code, detail: String(cString: errText))
        }
    }
}
