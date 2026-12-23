import Foundation

/// A document: a folder that Finder shows as one file.
///
///     Info.json   what it is, and its generated secrets
///     data.asif   disk image with one directory per volume
///     lock        held while the document is open
///
/// Holding an instance means holding the lock.
public final class LibraryPackage: Sendable {
    public struct Info: Codable, Sendable {
        static let currentFormat = 1

        var format: Int
        /// The app that made the document. Other apps cannot make sense of it.
        var app: String
        public var id: UUID
        var created: Date
        var secrets: [String: String]
        /// The images that last ran on this data, by service. Newer versions of
        /// a database often cannot be undone, so this helps to diagnose problems.
        var images: [String: String]
    }

    public let url: URL
    public let info: Info
    private let lock: FileLock

    var disk: URL { url.appending(path: "data.asif") }

    private init(url: URL, info: Info, lock: FileLock) {
        self.url = url
        self.info = info
        self.lock = lock
    }

    /// Makes a new document. It appears at `url` in one step, complete.
    public static func create(at url: URL, resources: AppResources) throws {
        try checkLocation(url.deletingLastPathComponent())
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw UserFacingError("“\(url.lastPathComponent)” already exists.", detail: "Choose another name, or open the existing one.")
        }

        let staged = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        try files.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let manifest = resources.manifest
            let info = Info(
                format: Info.currentFormat,
                app: manifest.app.identifier,
                id: UUID(),
                created: .now,
                secrets: Dictionary(uniqueKeysWithValues: manifest.secrets.map { ($0.name, random($0.kind)) }),
                images: [:]
            )
            try write(info, in: staged)
            try files.copyItem(at: resources.blankDisk, to: staged.appending(path: "data.asif"))
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.appending(path: "data.asif").path(percentEncoded: false))
            try files.moveItem(at: staged, to: url)
        } catch {
            try? files.removeItem(at: staged)
            throw UserFacingError("“\(url.lastPathComponent)” could not be created.", cause: error)
        }
    }

    /// Opens a document, or says why that is not possible.
    public static func open(at url: URL, manifest: Manifest) throws -> LibraryPackage {
        let name = url.deletingPathExtension().lastPathComponent
        try checkLocation(url)
        var info: Info
        do {
            info = try JSONDecoder().decode(Info.self, from: Data(contentsOf: infoFile(in: url)))
        } catch {
            throw UserFacingError("“\(name)” is not a \(manifest.app.documentTypeName), or it is damaged.", cause: error)
        }
        guard info.format <= Info.currentFormat else {
            throw UserFacingError("“\(name)” was made by a newer version of \(manifest.app.name).", detail: "Update the app to open it.")
        }
        guard info.app == manifest.app.identifier else {
            throw UserFacingError("“\(name)” belongs to a different app.", detail: "It was made by \(info.app).")
        }
        guard let lock = try FileLock(at: url.appending(path: "lock")) else {
            throw UserFacingError("“\(name)” is already open.", detail: "Another copy of \(manifest.app.name) is using it. Close it there first.")
        }
        // A newer build of the app can need secrets that older documents do not have.
        let missing = manifest.secrets.filter { info.secrets[$0.name] == nil }
        if !missing.isEmpty {
            for secret in missing { info.secrets[secret.name] = secret.olderDocuments.isEmpty ? random(secret.kind) : secret.olderDocuments }
            do {
                try write(info, in: url)
            } catch {
                throw UserFacingError("“\(name)” could not be updated for this version of \(manifest.app.name).", cause: error)
            }
        }
        return LibraryPackage(url: url, info: info, lock: lock)
    }

    /// Remembers which images have used the data.
    func record(images: [String: String]) throws {
        guard images != info.images else { return }
        var updated = info
        updated.images = images
        try Self.write(updated, in: url)
    }

    /// Identifies this copy of the document. Finder duplicates share `info.id`,
    /// but must not share cookies or be confused with each other.
    public var copyIdentifier: UUID {
        var status = stat()
        stat(url.path(percentEncoded: false), &status)
        var bytes = info.id.uuid
        withUnsafeMutableBytes(of: &bytes) { bytes in
            withUnsafeBytes(of: status.st_ino) { inode in
                for index in inode.indices { bytes[index] ^= inode[index] }
            }
        }
        return UUID(uuid: bytes)
    }

    /// Live databases need real file locks and flushes, which synced folders and
    /// network drives do not give.
    private static func checkLocation(_ url: URL) throws {
        if FileManager.default.isUbiquitousItem(at: url) {
            throw UserFacingError("Libraries cannot be kept in iCloud Drive.", detail: "Move it to a folder that is not synced, and open it there.")
        }
        if try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == false {
            throw UserFacingError("Libraries cannot be kept on a network drive.", detail: "Move it to a disk of this Mac, and open it there.")
        }
    }

    private static func infoFile(in url: URL) -> URL { url.appending(path: "Info.json") }

    private static func write(_ info: Info, in url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = infoFile(in: url)
        try encoder.encode(info).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false))
    }

    private static func random(_ kind: Manifest.Secret.Kind) -> String {
        switch kind {
        case .password: randomSecret()
        // Without vowels, so that it never spells a word, and without 0 and 1.
        case .username: "user-" + String((0..<6).map { _ in "bcdfghjkmnpqrstvwxz23456789".randomElement()! })
        }
    }

    /// 256 bits, in characters that are safe in URLs and configuration files.
    static func randomSecret() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<4).map { _ in
            let word = String(generator.next() as UInt64, radix: 16)
            return String(repeating: "0", count: 16 - word.count) + word
        }.joined()
    }
}
