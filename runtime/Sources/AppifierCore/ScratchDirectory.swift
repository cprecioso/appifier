import Foundation

/// Disks of running containers. Removed when closed, and after a crash by the next
/// launch.
///
/// A folder belongs to a running app for as long as its lock is held. The system lets
/// go of that when the process is gone, and not before. Making folders and cleaning up
/// take turns, so that nobody sees a folder that is not locked yet.
final class ScratchDirectory: Sendable {
    let url: URL
    private let lock: FileLock

    static func make(in parent: URL) async throws -> ScratchDirectory {
        try await inTurn(parent) {
            await removeAbandoned(in: parent)
            return try ScratchDirectory(new: parent.appending(path: UUID().uuidString))
        }
    }

    static func cleanUp(in parent: URL) async throws { try await inTurn(parent) { await removeAbandoned(in: parent) } }

    private init(new url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard let lock = try FileLock(at: url.appending(path: "lock")) else { throw CocoaError(.fileLocking) }
        (self.url, self.lock) = (url, lock)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    private static func inTurn<Result>(_ parent: URL, _ body: () async throws -> Result) async throws -> Result {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let turn = try await FileLock.acquire(at: parent.appending(path: "lock"))
        defer { withExtendedLifetime(turn) {} }
        return try await body()
    }

    private static func removeAbandoned(in parent: URL) async {
        for entry in (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [] {
            guard let lock = try? FileLock(at: entry.appending(path: "lock")) else { continue }
            // A folder says which disks are attached, so it stays until they are not.
            if await EncryptedDisks.cleanUp(entry) { try? FileManager.default.removeItem(at: entry) }
            withExtendedLifetime(lock) {}
        }
    }
}
