import Foundation
import Security
import Synchronization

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
/// Holding an instance means holding the lock. The document can be moved or renamed
/// meanwhile, like any other.
package final class LibraryPackage: Sendable {
    package struct Info: Codable, Sendable {
        static let plainFormat = 1
        static let encryptedFormat = 2

        var format: Int
        /// The app that made the document. Other apps cannot make sense of it.
        var app: String
        package var id: UUID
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

    /// Changes only when a deleted document is recovered.
    private let place: Mutex<Place>
    package let info: Info
    let key: LibraryKey?
    private let keyID: UUID?

    private struct Place {
        let folder: OpenFolder
        let lock: FileLock
        /// Keeps the data within reach even if someone deletes the document.
        let disk: FileHandle
        var keyFile: Data?
        /// Where it was last seen.
        var url: URL

        init?(_ folder: OpenFolder, at url: URL) throws {
            guard let lock = try FileLock("lock", in: folder) else { return nil }
            self.folder = folder
            self.lock = lock
            self.url = url
            disk = try FileHandle(fileDescriptor: folder.open("data.asif", O_RDONLY), closeOnDealloc: true)
            keyFile = try? folder.read("Key.age")
        }
    }

    private var folder: OpenFolder { place.withLock { $0.folder } }

    /// Where the document is now. Nil when it was deleted, which is also how a move
    /// to another disk ends.
    package var url: URL? {
        place.withLock { place in
            var status = stat()
            guard let url = place.folder.url, fstat(place.disk.fileDescriptor, &status) == 0, status.st_nlink > 0 else { return nil }
            place.url = url
            return url
        }
    }

    /// The disk image, named by its number instead of its path. The virtual machine
    /// opens it a moment later, and by then the document can have moved and another
    /// one can be in its place.
    func disk() throws -> URL {
        var status = stat()
        guard url != nil, place.withLock({ fstat($0.disk.fileDescriptor, &status) }) == 0 else {
            throw UserFacingError("The library is gone.", detail: "It was deleted or moved to another disk.")
        }
        return URL(filePath: "/.vol/\(status.st_dev)/\(status.st_ino)", directoryHint: .notDirectory)
    }

    package var isEncrypted: Bool { key != nil }

    private init(place: consuming sending Place, info: Info, key: LibraryKey?, keyID: UUID?) {
        self.place = Mutex(place)
        self.info = info
        self.key = key
        self.keyID = keyID
    }

    // MARK: Create

    /// What it takes to make an encrypted document.
    package struct Encryption: Sendable {
        let password: String
        let guestSystem: URL
        /// For temporary files, which hold nothing secret.
        let scratch: URL
    }

    /// Makes a new document. It appears at `url` in one step, complete. Returns
    /// its key if it is encrypted, and whether this Mac could save that.
    @discardableResult
    package static func create(at url: URL, resources: AppResources, encryption: Encryption? = nil) async throws -> (key: LibraryKey?, isRemembered: Bool) {
        // Whatever went wrong before this: never without a password then.
        guard encryption != nil || resources.manifest.configuration.encryption != .always else {
            throw UserFacingError("“\(url.lastPathComponent)” needs a password.", detail: "\(resources.manifest.app.name) encrypts every new library.")
        }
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
                secrets: Dictionary(uniqueKeysWithValues: manifest.composition.secrets.map { ($0, randomSecret()) }),
                images: [:]
            )
            let key = encryption.map { _ in LibraryKey() }, keyID = encryption.map { _ in UUID() }
            let folder = try OpenFolder(at: staged)
            try write(info, key: key, keyID: keyID, in: folder)
            let disk = staged.appending(path: "data.asif")
            try files.copyItem(at: encryption == nil ? resources.blankDisk : resources.emptyDisk, to: disk)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: disk.path(percentEncoded: false))
            var isRemembered = false
            if let encryption, let key, let keyID {
                _ = try writeKeyFile(key, password: encryption.password, in: folder)
                try await EncryptedDisk.format(disk, key: key.diskKey, resources: resources, guestSystem: encryption.guestSystem, scratch: encryption.scratch)
                let keychain = KeychainEntry(app: manifest.app.identifier, keyID: keyID)
                entry = keychain
                isRemembered = keychain.save(key, label: "Library “\(displayName(url))”")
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
    package static func open(at url: URL, manifest: Manifest, key: LibraryKey? = nil) throws -> LibraryPackage {
        let name = displayName(url)
        let (folder, data) = try readInfo(at: url, manifest: manifest)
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
        let opened: Place?
        do {
            opened = try Place(folder, at: url)
        } catch {
            throw UserFacingError("“\(name)” could not be opened.", cause: error)
        }
        guard let place = opened else {
            throw UserFacingError("“\(name)” is already open.", detail: "Another copy of \(manifest.app.name) is using it. Close it there first.")
        }
        let usedKey = keyID == nil ? nil : key
        // A newer build of the app can need secrets that older documents do not have.
        let missing = manifest.composition.secrets.filter { info.secrets[$0] == nil }
        if !missing.isEmpty {
            for name in missing { info.secrets[name] = randomSecret() }
            do {
                try write(info, key: usedKey, keyID: keyID, in: folder)
            } catch {
                throw UserFacingError("“\(name)” could not be updated for this version of \(manifest.app.name).", cause: error)
            }
        }
        return LibraryPackage(place: place, info: info, key: usedKey, keyID: keyID)
    }

    /// Reads Info.json and checks that this app can open the document.
    private static func readInfo(at url: URL, manifest: Manifest) throws -> (OpenFolder, Data) {
        let name = displayName(url)
        try checkLocation(url)
        let folder: OpenFolder, data: Data, header: Header
        do {
            folder = try OpenFolder(at: url)
            data = try folder.read("Info.json")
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
        return (folder, data)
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
        try Self.write(updated, key: key, keyID: keyID, in: folder)
    }

    // MARK: Encryption

    /// An encrypted document that is not open yet: finds its key.
    package struct Lock: Sendable {
        package enum Lookup: Sendable {
            case found(LibraryKey)
            /// This Mac never had the key, or lost it.
            case missing
            /// macOS did not let this build of the app read it.
            case refused
        }

        package let name: String
        private let folder: OpenFolder
        private let sealed: SealedInfo
        private var entry: KeychainEntry { KeychainEntry(app: sealed.app, keyID: sealed.keyID) }

        /// Nil if the document is not encrypted.
        package init?(url: URL, manifest: Manifest) throws {
            name = displayName(url)
            let (folder, data) = try readInfo(at: url, manifest: manifest)
            do {
                guard let sealed = try sealedInfo(data) else { return nil }
                self.sealed = sealed
            } catch {
                throw UserFacingError("“\(name)” is damaged.", detail: "Restore the library from a backup.")
            }
            self.folder = folder
        }

        /// Where the document is now, in case it was moved meanwhile.
        package var url: URL? { folder.url }
        package func isAt(_ url: URL) -> Bool { (try? OpenFolder(at: url))?.isSame(as: folder) == true }

        /// Looks in the Keychain. macOS may ask the user something meanwhile.
        @concurrent package func findKey() async -> Lookup {
            switch entry.find() {
            case .found(let key): opens(with: key) ? .found(key) : .missing
            case .missing: .missing
            case .refused: .refused
            }
        }

        @concurrent package func key(password: String) async throws -> LibraryKey {
            do {
                guard let key = LibraryKey(try PasswordFile.open(folder.read("Key.age"), password: password)) else { throw PasswordFile.Failure.damaged }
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
        @concurrent package func remember(_ key: LibraryKey) async -> Bool { entry.save(key, label: "Library “\(name)”") }

        /// Proves that a key is the right one before anything uses it.
        private func opens(with key: LibraryKey) -> Bool { (try? unseal(sealed, with: key)) != nil }
    }

    /// For automated tests: macOS then refuses where it would ask the user.
    package static func neverAskForKeychainAccess() { SecKeychainSetUserInteractionAllowed(false) }

    /// Whether the password can still work, as far as one can tell without it.
    package var hasKeyFile: Bool { (try? folder.read("Key.age")).map(PasswordFile.isWellFormed) ?? false }

    /// Does not need the old password, because this Mac has the key.
    @concurrent package func changePassword(to password: String) async throws {
        guard let key else { return }
        do {
            let file = try Self.writeKeyFile(key, password: password, in: folder)
            place.withLock { $0.keyFile = file }
        } catch {
            throw UserFacingError("The password could not be changed.", cause: error)
        }
    }

    /// Cookies and local storage of the page, from the last time. Only for encrypted
    /// documents: WebKit keeps those of others itself, readable for anyone.
    package var webData: Data? {
        guard let key, let sealed = try? folder.read("Web.sealed") else { return nil }
        return try? key.open(sealed, for: .web, library: info.id)
    }

    package func save(webData: Data) throws {
        guard let key else { return }
        try folder.write(key.seal(webData, for: .web, library: info.id), to: "Web.sealed")
    }

    private static func writeKeyFile(_ key: LibraryKey, password: String, in folder: OpenFolder) throws -> Data {
        let file = try PasswordFile.seal(key.data, password: password)
        // A password that does not work would only be noticed when it is needed.
        guard try PasswordFile.open(file, password: password) == key.data else { throw PasswordFile.Failure.damaged }
        try folder.write(file, to: "Key.age")
        return file
    }

    // MARK: Moved and deleted documents

    /// Throws when the document is now in a place where it cannot stay open.
    package func checkPlace() throws { if let url { try Self.checkLocation(url) } }

    /// Whether `url` is up to date.
    package func isAt(_ url: URL?) -> Bool {
        guard let url, let current = self.url else { return false }
        return url.lastPathComponent == current.lastPathComponent && (try? OpenFolder(at: url))?.isSame(as: folder) == true
    }

    /// Saves a deleted document in a new place, near the old one if possible. Only
    /// call this when nothing uses its disk any more. Returns the new place.
    @concurrent package func recover() async throws -> URL {
        let (last, disk, keyFile) = place.withLock { ($0.url, $0.disk, $0.keyFile) }
        let files = FileManager.default
        var parent = last.deletingLastPathComponent()
        if !files.isWritableFile(atPath: parent.path(percentEncoded: false)) || (try? Self.checkLocation(parent)) == nil { parent = .homeDirectory }
        var url: URL, number = 1
        repeat {
            url = parent.appending(path: "\(Self.displayName(last)) (recovered\(number > 1 ? " \(number)" : "")).\(last.pathExtension)", directoryHint: .isDirectory)
            number += 1
        } while files.fileExists(atPath: url.path(percentEncoded: false))

        let staged = parent.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        do {
            try files.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let folder = try OpenFolder(at: staged)
            let copy = try FileHandle(fileDescriptor: folder.open("data.asif", O_RDWR | O_CREAT | O_EXCL), closeOnDealloc: true)
            guard lseek(disk.fileDescriptor, 0, SEEK_SET) == 0,
                fcopyfile(disk.fileDescriptor, copy.fileDescriptor, nil, copyfile_flags_t(COPYFILE_DATA)) == 0
            else { throw POSIXError.current }
            try copy.synchronize()
            try Self.write(info, key: key, keyID: keyID, in: folder)
            if let keyFile { try folder.write(keyFile, to: "Key.age") }
            guard let recovered = try Place(folder, at: url) else { throw CocoaError(.fileLocking) }
            try files.moveItem(at: staged, to: url)
            place.withLock { $0 = recovered }
            return url
        } catch {
            try? files.removeItem(at: staged)
            throw UserFacingError("“\(Self.displayName(last))” could not be saved.", cause: error)
        }
    }

    // MARK: Files

    /// Identifies this copy of the document. Finder duplicates share `info.id`,
    /// but must not share cookies or be confused with each other.
    package var copyIdentifier: UUID {
        var bytes = info.id.uuid
        withUnsafeMutableBytes(of: &bytes) { bytes in
            withUnsafeBytes(of: folder.inode) { inode in
                for index in inode.indices { bytes[index] ^= inode[index] }
            }
        }
        return UUID(uuid: bytes)
    }

    /// Live databases need real file locks and flushes, which synced folders and
    /// network drives do not give. And the Trash can be emptied at any time.
    package static func checkLocation(_ url: URL) throws {
        if FileManager.default.isUbiquitousItem(at: url) || isInTestFolder(url) {
            throw UserFacingError("Libraries cannot be kept in iCloud Drive.", detail: "Move “\(displayName(url))” to a folder that is not synced, and open it there.")
        }
        if try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == false {
            throw UserFacingError("Libraries cannot be kept on a network drive.", detail: "Move “\(displayName(url))” to a disk of this Mac, and open it there.")
        }
        var relationship = FileManager.URLRelationship.other
        try? FileManager.default.getRelationship(&relationship, of: .trashDirectory, in: .allDomainsMask, toItemAt: url)
        if relationship == .contains {
            throw UserFacingError("“\(displayName(url))” is in the Trash.", detail: "Move it out of the Trash to open it.")
        }
    }

    /// Lets tests check what happens in iCloud Drive without uploading anything.
    private static func isInTestFolder(_ url: URL) -> Bool {
        guard let folder = ProcessInfo.processInfo.environment["APPIFIER_SYNCED_FOLDER"] else { return false }
        return url.path(percentEncoded: false).contains(folder)
    }

    private static func displayName(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    private static func write(_ info: Info, key: LibraryKey?, keyID: UUID?, in folder: OpenFolder) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(info)
        if let key, let keyID {
            let sealed = try key.seal(data, for: .info, library: info.id)
            data = try encoder.encode(SealedInfo(format: info.format, app: info.app, id: info.id, keyID: keyID, sealed: sealed))
        }
        try folder.write(data, to: "Info.json")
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
