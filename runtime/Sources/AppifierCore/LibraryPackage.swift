import Foundation
import Security

/// A document: a folder that Finder shows as one file.
///
///     Info.json   what it is, and its generated secrets
///     data.asif   disk image with one directory per volume
///     lock        held while the document is open
///
/// An encrypted document has format 2. Its secrets are sealed, its disk is
/// encrypted, and it has two more files:
///
///     Key.age     its key, protected by the password
///     Web.sealed  cookies and local storage of the page
///
/// Holding an instance means holding the lock.
public final class LibraryPackage: Sendable {
    public struct Info: Codable, Sendable {
        static let plainFormat = 1
        static let encryptedFormat = 2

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

    /// Info.json of an encrypted document.
    private struct SealedInfo: Codable {
        var format: Int
        var app: String
        var id: UUID
        /// Names the Keychain entry.
        var keyID: UUID
        /// The whole `Info`.
        var sealed: Data
    }

    /// What every version of Info.json has.
    private struct Header: Decodable {
        var format: Int
        var app: String
    }

    public let url: URL
    public let info: Info
    let key: LibraryKey?
    private let keyID: UUID?
    private let lock: FileLock

    var disk: URL { url.appending(path: "data.asif") }
    public var isEncrypted: Bool { key != nil }

    private init(url: URL, info: Info, key: LibraryKey?, keyID: UUID?, lock: FileLock) {
        self.url = url
        self.info = info
        self.key = key
        self.keyID = keyID
        self.lock = lock
    }

    // MARK: Create

    /// What it takes to make an encrypted document.
    public struct Encryption: Sendable {
        let password: String
        let guestSystem: URL
        /// For temporary files, which hold nothing secret.
        let scratch: URL
    }

    /// Makes a new document. It appears at `url` in one step, complete. Returns
    /// its key if it is encrypted, and whether this Mac could save that.
    @discardableResult
    public static func create(at url: URL, resources: AppResources, encryption: Encryption? = nil) async throws -> (key: LibraryKey?, isRemembered: Bool) {
        try checkLocation(url.deletingLastPathComponent())
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw UserFacingError("“\(url.lastPathComponent)” already exists.", detail: "Choose another name, or open the existing one.")
        }

        let staged = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        try files.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var entry: KeychainEntry?
        do {
            let manifest = resources.manifest
            let info = Info(
                format: encryption == nil ? Info.plainFormat : Info.encryptedFormat,
                app: manifest.app.identifier,
                id: UUID(),
                created: .now,
                secrets: Dictionary(uniqueKeysWithValues: manifest.secrets.map { ($0, randomSecret()) }),
                images: [:]
            )
            let key = encryption.map { _ in LibraryKey() }, keyID = encryption.map { _ in UUID() }
            try write(info, key: key, keyID: keyID, in: staged)
            let disk = staged.appending(path: "data.asif")
            try files.copyItem(at: encryption == nil ? resources.blankDisk : resources.emptyDisk, to: disk)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: disk.path(percentEncoded: false))
            var isRemembered = false
            if let encryption, let key, let keyID {
                try writeKeyFile(key, password: encryption.password, in: staged)
                try await EncryptedDisk.format(disk, key: key.diskKey, resources: resources, guestSystem: encryption.guestSystem, scratch: encryption.scratch)
                let keychain = KeychainEntry(app: manifest.app.identifier, keyID: keyID)
                entry = keychain
                isRemembered = keychain.save(key, label: label(url))
            }
            try files.moveItem(at: staged, to: url)
            return (key, isRemembered)
        } catch {
            try? files.removeItem(at: staged)
            entry?.delete()
            throw UserFacingError("“\(url.lastPathComponent)” could not be created.", cause: error)
        }
    }

    // MARK: Open

    /// Opens a document, or says why that is not possible. Encrypted ones need the
    /// key, which `LibraryLock` finds.
    public static func open(at url: URL, manifest: Manifest, key: LibraryKey? = nil) throws -> LibraryPackage {
        let name = displayName(url)
        let data = try readInfo(at: url, manifest: manifest)
        var info: Info, keyID: UUID?
        do {
            if let sealed = try sealedInfo(data) {
                guard let key else { throw UserFacingError("“\(name)” is locked.", detail: "Open it again to enter its password.") }
                info = try unseal(sealed, with: key)
                keyID = sealed.keyID
            } else {
                info = try JSONDecoder().decode(Info.self, from: data)
            }
        } catch {
            throw UserFacingError("“\(name)” is not a \(manifest.app.documentTypeName), or it is damaged.", cause: error)
        }
        guard let lock = try FileLock(at: url.appending(path: "lock")) else {
            throw UserFacingError("“\(name)” is already open.", detail: "Another copy of \(manifest.app.name) is using it. Close it there first.")
        }
        let usedKey = keyID == nil ? nil : key
        // A newer build of the app can need secrets that older documents do not have.
        let missing = manifest.secrets.filter { info.secrets[$0] == nil }
        if !missing.isEmpty {
            for name in missing { info.secrets[name] = randomSecret() }
            do {
                try write(info, key: usedKey, keyID: keyID, in: url)
            } catch {
                throw UserFacingError("“\(name)” could not be updated for this version of \(manifest.app.name).", cause: error)
            }
        }
        return LibraryPackage(url: url, info: info, key: usedKey, keyID: keyID, lock: lock)
    }

    /// Reads Info.json and checks that this app can open the document.
    private static func readInfo(at url: URL, manifest: Manifest) throws -> Data {
        let name = displayName(url)
        try checkLocation(url)
        let data: Data, header: Header
        do {
            data = try Data(contentsOf: infoFile(in: url))
            header = try JSONDecoder().decode(Header.self, from: data)
        } catch {
            throw UserFacingError("“\(name)” is not a \(manifest.app.documentTypeName), or it is damaged.", cause: error)
        }
        guard header.format <= Info.encryptedFormat else {
            throw UserFacingError("“\(name)” was made by a newer version of \(manifest.app.name).", detail: "Update the app to open it.")
        }
        guard header.app == manifest.app.identifier else {
            throw UserFacingError("“\(name)” belongs to a different app.", detail: "It was made by \(header.app).")
        }
        // Otherwise someone could replace a document with one that is not encrypted.
        guard header.format == Info.encryptedFormat || manifest.encryption != .always else {
            throw UserFacingError("“\(name)” is not encrypted.", detail: "\(manifest.app.name) only opens encrypted libraries.")
        }
        return data
    }

    /// Nil if the document is not encrypted.
    private static func sealedInfo(_ data: Data) throws -> SealedInfo? {
        guard try JSONDecoder().decode(Header.self, from: data).format == Info.encryptedFormat else { return nil }
        return try JSONDecoder().decode(SealedInfo.self, from: data)
    }

    private static func unseal(_ sealed: SealedInfo, with key: LibraryKey) throws -> Info {
        try JSONDecoder().decode(Info.self, from: key.open(sealed.sealed, for: .info, library: sealed.id))
    }

    /// Remembers which images have used the data.
    func record(images: [String: String]) throws {
        guard images != info.images else { return }
        var updated = info
        updated.images = images
        try Self.write(updated, key: key, keyID: keyID, in: url)
    }

    // MARK: Encryption

    /// An encrypted document that is not open yet: finds its key.
    public struct Lock: Sendable {
        public enum Lookup: Sendable {
            case found(LibraryKey)
            /// This Mac never had the key, or lost it.
            case missing
            /// macOS did not let this build of the app read it.
            case refused
        }

        public let name: String
        private let url: URL
        private let sealed: SealedInfo
        private var entry: KeychainEntry { KeychainEntry(app: sealed.app, keyID: sealed.keyID) }

        /// Nil if the document is not encrypted.
        public init?(url: URL, manifest: Manifest) throws {
            name = displayName(url)
            let data = try readInfo(at: url, manifest: manifest)
            do {
                guard let sealed = try sealedInfo(data) else { return nil }
                self.sealed = sealed
            } catch {
                throw UserFacingError("“\(name)” is damaged.", detail: "Restore the library from a backup.")
            }
            self.url = url
        }

        /// Looks in the Keychain. macOS may ask the user something meanwhile.
        @concurrent public func findKey() async -> Lookup {
            switch entry.find() {
            case .found(let key): opens(with: key) ? .found(key) : .missing
            case .missing: .missing
            case .refused: .refused
            }
        }

        @concurrent public func key(password: String) async throws -> LibraryKey {
            do {
                guard let key = LibraryKey(try PasswordFile.open(Data(contentsOf: keyFile(in: url)), password: password)) else { throw PasswordFile.Failure.damaged }
                guard opens(with: key) else { throw UserFacingError("“\(name)” is damaged.", detail: "Restore the library from a backup.") }
                return key
            } catch PasswordFile.Failure.wrongPassword {
                throw UserFacingError("That password is not right.", detail: "Passwords are case-sensitive.")
            } catch let error as UserFacingError {
                throw error
            } catch {
                throw UserFacingError("“\(name)” cannot be unlocked because its key file is damaged.", detail: "Restore the library from a backup.")
            }
        }

        /// False when macOS does not allow it. The document opens anyway.
        @concurrent public func remember(_ key: LibraryKey) async -> Bool { entry.save(key, label: label(url)) }

        /// Proves that a key is the right one before anything uses it.
        private func opens(with key: LibraryKey) -> Bool { (try? unseal(sealed, with: key)) != nil }
    }

    /// For automated tests: macOS then refuses where it would ask the user.
    public static func neverAskForKeychainAccess() { SecKeychainSetUserInteractionAllowed(false) }

    /// Whether the password can still work, as far as one can tell without it.
    public var hasKeyFile: Bool { (try? Data(contentsOf: Self.keyFile(in: url))).map(PasswordFile.isWellFormed) ?? false }

    /// Does not need the old password, because this Mac has the key.
    @concurrent public func changePassword(to password: String) async throws {
        guard let key else { return }
        do {
            try Self.writeKeyFile(key, password: password, in: url)
        } catch {
            throw UserFacingError("The password could not be changed.", cause: error)
        }
    }

    /// Cookies and local storage of the page, from the last time. Only for encrypted
    /// documents: WebKit keeps those of others itself, readable for anyone.
    public var webData: Data? {
        guard let key, let sealed = try? Data(contentsOf: url.appending(path: "Web.sealed")) else { return nil }
        return try? key.open(sealed, for: .web, library: info.id)
    }

    public func save(webData: Data) throws {
        guard let key else { return }
        try Self.write(key.seal(webData, for: .web, library: info.id), to: url.appending(path: "Web.sealed"))
    }

    private static func writeKeyFile(_ key: LibraryKey, password: String, in url: URL) throws {
        let file = try PasswordFile.seal(key.data, password: password)
        // A password that does not work would only be noticed when it is needed.
        guard try PasswordFile.open(file, password: password) == key.data else { throw PasswordFile.Failure.damaged }
        try write(file, to: keyFile(in: url))
    }

    /// What Keychain Access shows.
    private static func label(_ url: URL) -> String { "Library “\(displayName(url))”" }

    // MARK: Files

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

    private static func displayName(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
    private static func infoFile(in url: URL) -> URL { url.appending(path: "Info.json") }
    private static func keyFile(in url: URL) -> URL { url.appending(path: "Key.age") }

    private static func write(_ info: Info, key: LibraryKey?, keyID: UUID?, in url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(info)
        if let key, let keyID {
            let sealed = try key.seal(data, for: .info, library: info.id)
            data = try encoder.encode(SealedInfo(format: info.format, app: info.app, id: info.id, keyID: keyID, sealed: sealed))
        }
        try write(data, to: infoFile(in: url))
    }

    private static func write(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false))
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
