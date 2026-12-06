import Darwin
import Foundation

/// Serializes read-modify-write operations on the App Group files across processes.
enum SharedStateLock {
    static func withLock<T>(in directory: URL, _ operation: () throws -> T) throws -> T {
        let path = directory.appendingPathComponent(".state.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw failure() }
        }
        return try operation()
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
