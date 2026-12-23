import CryptoKit
import Foundation
import Security

/// The key of one encrypted document. It never changes. Everything that is
/// encrypted uses a key of its own that is derived from this one.
package struct LibraryKey: Sendable {
    private let key: SymmetricKey

    init() { key = SymmetricKey(size: .bits256) }

    init?(_ data: Data) {
        guard data.count == 32 else { return nil }
        key = SymmetricKey(data: data)
    }

    var data: Data { key.withUnsafeBytes { Data($0) } }

    /// What is encrypted on the Mac, outside the disk.
    enum Purpose: String {
        case info = "appifier info v1"
        case web = "appifier web v1"
    }

    /// The password of the disk image. macOS wants text.
    var diskKey: String { derive("appifier disk v2", count: 32).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } }

    /// `library` is the document's id, so that nothing can be moved to another one.
    func seal(_ data: Data, for purpose: Purpose, library: UUID) throws -> Data {
        guard let sealed = try AES.GCM.seal(data, using: derive(purpose.rawValue, count: 32), authenticating: Data(library.uuidString.utf8)).combined
        else { throw CocoaError(.coderInvalidValue) }
        return sealed
    }

    /// Throws when the key is wrong or the data was changed.
    func open(_ sealed: Data, for purpose: Purpose, library: UUID) throws -> Data {
        try AES.GCM.open(.init(combined: sealed), using: derive(purpose.rawValue, count: 32), authenticating: Data(library.uuidString.utf8))
    }

    private func derive(_ use: String, count: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data(use.utf8), outputByteCount: count)
    }
}

/// The entry in the login keychain that lets this Mac open a document without
/// asking for its password. macOS may show a dialog of its own while these run,
/// so never call them on the main thread.
struct KeychainEntry: Sendable {
    enum Lookup {
        case found(LibraryKey)
        case missing
        /// The user said no, or this build of the app may not read it: without a
        /// signing identity, macOS takes every build for a different app.
        case refused
    }

    let app: String
    let keyID: UUID

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "\(app).library", kSecAttrAccount: keyID.uuidString]
    }

    func find() -> Lookup {
        var result: CFTypeRef?
        switch SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result) {
        case errSecSuccess: return (result as? Data).flatMap(LibraryKey.init).map(Lookup.found) ?? .missing
        case errSecItemNotFound: return .missing
        default: return .refused
        }
    }

    /// False when macOS does not allow it. It does not let a different build of an
    /// app replace an entry either.
    func save(_ key: LibraryKey, label: String) -> Bool {
        delete()
        let entry: [CFString: Any] = [kSecValueData: key.data, kSecAttrLabel: label, kSecAttrDescription: "library key"]
        return SecItemAdd(query.merging(entry) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    func delete() { SecItemDelete(query as CFDictionary) }
}
