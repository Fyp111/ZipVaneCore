import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// Cancel flag shared between the UI and a running packing job.
public final class ArchiveWriteControl: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    public init() {}

    public func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    public func checkCancellation() throws {
        if isCancelled { throw ArchiveError.cancelled }
    }
}

// MARK: - DOS timestamps

extension Date {
    /// ZIP stores MS-DOS date/time: two-second resolution, 1980 epoch.
    func dosDateTime() -> (time: UInt16, date: UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: self)
        let year = min(max((parts.year ?? 1980) - 1980, 0), 127)
        let month = min(max(parts.month ?? 1, 1), 12)
        let day = min(max(parts.day ?? 1, 1), 31)
        let hour = min(max(parts.hour ?? 0, 0), 23)
        let minute = min(max(parts.minute ?? 0, 0), 59)
        let second = min(max(parts.second ?? 0, 0), 59)
        let dosTime = UInt16(hour << 11 | minute << 5 | (second / 2))
        let dosDate = UInt16(year << 9 | month << 5 | day)
        return (dosTime, dosDate)
    }
}

extension ArchiveEncryption {
    /// Byte overhead per entry: 12-byte header for ZipCrypto, salt + verifier +
    /// MAC for WinZip AES. 引擎知识（WinZipAES）在 Core，词汇表不背它。
    var overhead: Int {
        switch self {
        case .none: return 0
        case .zipCrypto: return 12
        case .aes256: return WinZipAES.overhead
        }
    }
}
