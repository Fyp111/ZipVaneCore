import Foundation
import ZipVaneL10n
import ZipVaneFoundation

/// Thread-safe cancel flag. Engines poll it between chunks so a 4 GB extraction
/// stops within a few kilobytes instead of at the end.
public final class ExtractionControl: @unchecked Sendable {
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
