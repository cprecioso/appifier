import Foundation

/// A folder that is held open. It stays the same folder when someone moves or
/// renames it, and is never mistaken for another one that takes its old place.
final class OpenFolder: Sendable {
    private let descriptor: Int32
    private let identity: Identity

    private struct Identity: Equatable {
        let device: dev_t, inode: ino_t
        init(_ status: stat) { (device, inode) = (status.st_dev, status.st_ino) }
    }

    init(at url: URL) throws {
        descriptor = Darwin.open(url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        var status = stat()
        guard descriptor >= 0, fstat(descriptor, &status) == 0 else { throw POSIXError.current }
        identity = Identity(status)
    }

    deinit { close(descriptor) }

    var inode: ino_t { identity.inode }
    func isSame(as other: OpenFolder) -> Bool { identity == other.identity }

    /// Where the folder is now. Nil when it was deleted.
    var url: URL? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN)), status = stat()
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0, stat(buffer, &status) == 0, Identity(status) == identity else { return nil }
        return URL(filePath: String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self), directoryHint: .isDirectory)
    }

    /// Opens a file in it. The caller closes it.
    func open(_ name: String, _ flags: Int32) throws -> Int32 {
        let file = openat(descriptor, name, flags | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError.current }
        return file
    }

    func read(_ name: String) throws -> Data {
        try FileHandle(fileDescriptor: open(name, O_RDONLY), closeOnDealloc: true).readToEnd() ?? Data()
    }

    /// Replaces a file in one step, so that it is always complete.
    func write(_ data: Data, to name: String) throws {
        let temporary = ".\(name).\(UUID().uuidString)"
        let file = try FileHandle(fileDescriptor: open(temporary, O_WRONLY | O_CREAT | O_EXCL), closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            guard renameat(descriptor, temporary, descriptor, name) == 0 else { throw POSIXError.current }
        } catch {
            unlinkat(descriptor, temporary, 0)
            throw error
        }
    }
}
