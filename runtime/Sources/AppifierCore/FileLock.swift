import Foundation

/// An exclusive lock on a file. The system releases it when the process ends,
/// however it ends, so a crash never leaves anything locked.
final class FileLock: Sendable {
    private let descriptor: Int32

    /// Returns nil when someone else holds the lock.
    convenience init?(at url: URL) throws {
        try self.init(open(url.path(percentEncoded: false), O_CREAT | O_RDWR | O_CLOEXEC, 0o600))
    }

    convenience init?(_ name: String, in folder: OpenFolder) throws {
        try self.init(folder.open(name, O_CREAT | O_RDWR))
    }

    private init?(_ descriptor: Int32) throws {
        self.descriptor = descriptor
        guard descriptor >= 0 else { throw POSIXError.current }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = POSIXError.current
            close(descriptor)
            if error.code == .EWOULDBLOCK { return nil }
            throw error
        }
    }

    /// Waits until the lock is free.
    static func acquire(at url: URL) async throws -> FileLock {
        while true {
            if let lock = try FileLock(at: url) { return lock }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    deinit { close(descriptor) }
}

extension POSIXError {
    static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
