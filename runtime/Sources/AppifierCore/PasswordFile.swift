import CryptoExtras
import CryptoKit
import Foundation

/// Protects a small secret with a password.
///
/// The result is a standard age v1 file (https://age-encryption.org/v1), so
/// `age -d` opens it without this app. scrypt comes from Apple's swift-crypto,
/// everything else from CryptoKit.
enum PasswordFile {
    enum Failure: Error, Equatable { case wrongPassword, damaged }

    /// scrypt with 256 MiB of memory, like the age tool.
    static let workFactor = 18
    private static let intro = "age-encryption.org/v1"
    private static let maximumSize = 65536

    static func seal(_ secret: Data, password: String, workFactor: Int = workFactor) throws -> Data {
        // Everything fits in one chunk of the format.
        precondition(!secret.isEmpty && secret.count <= maximumSize)
        let fileKey = SymmetricKey(size: .bits128)
        let salt = random(16), nonce = random(16)
        let wrapKey = try scrypt(password, salt: salt, workFactor: workFactor)
        let stanza = try fileKey.withUnsafeBytes { try ChaChaPoly.seal($0, using: wrapKey, nonce: .init(data: Data(count: 12))) }
        var file = Data("\(intro)\n-> scrypt \(base64(salt)) \(workFactor)\n\(base64(stanza.ciphertext + stanza.tag))\n---".utf8)
        let code = HMAC<SHA256>.authenticationCode(for: file, using: derive(fileKey, salt: Data(), info: "header"))
        file += Data(" \(base64(Data(code)))\n".utf8)
        let payload = try ChaChaPoly.seal(secret, using: derive(fileKey, salt: nonce, info: "payload"), nonce: lastChunk)
        return file + nonce + payload.ciphertext + payload.tag
    }

    static func open(_ file: Data, password: String) throws -> Data {
        let parts = try Parts(file)
        let wrapKey = try scrypt(password, salt: parts.salt, workFactor: parts.workFactor)
        guard
            let opened = try? ChaChaPoly.open(
                .init(nonce: .init(data: Data(count: 12)), ciphertext: parts.wrappedKey.prefix(16), tag: parts.wrappedKey.suffix(16)), using: wrapKey)
        else { throw Failure.wrongPassword }
        let fileKey = SymmetricKey(data: opened)
        guard HMAC<SHA256>.isValidAuthenticationCode(parts.code, authenticating: parts.header, using: derive(fileKey, salt: Data(), info: "header")),
            let secret = try? ChaChaPoly.open(
                .init(nonce: lastChunk, ciphertext: parts.payload.dropLast(16), tag: parts.payload.suffix(16)),
                using: derive(fileKey, salt: parts.nonce, info: "payload"))
        else { throw Failure.damaged }
        return secret
    }

    /// Whether the file has the right form for a key. Only opening it tells if it
    /// still works.
    static func isWellFormed(_ file: Data) -> Bool { (try? Parts(file))?.payload.count == 32 + 16 }

    private struct Parts {
        /// What the code authenticates.
        let header: Data
        let salt: Data
        let workFactor: Int
        let wrappedKey: Data
        let code: Data
        let nonce: Data
        let payload: Data

        init(_ file: Data) throws {
            guard let end = file.range(of: Data("\n--- ".utf8)), let newline = file[end.upperBound...].firstIndex(of: UInt8(ascii: "\n")) else { throw Failure.damaged }
            let lines = String(decoding: file[..<end.lowerBound], as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count == 3, lines[0] == intro else { throw Failure.damaged }
            let stanza = lines[1].split(separator: " ", omittingEmptySubsequences: false)
            let rest = file[(newline + 1)...]
            guard stanza.count == 4, stanza[0] == "->", stanza[1] == "scrypt",
                let salt = decode(stanza[2]), salt.count == 16,
                // A manipulated file must not make the app use all memory.
                let workFactor = Int(stanza[3]), String(workFactor) == stanza[3], (10...22).contains(workFactor),
                let wrappedKey = decode(lines[2]), wrappedKey.count == 32,
                let code = decode(Substring(decoding: file[end.upperBound..<newline], as: UTF8.self)),
                rest.count > 32, rest.count <= 32 + maximumSize
            else { throw Failure.damaged }
            header = Data(file[..<(end.upperBound - 1)])
            (self.salt, self.workFactor, self.wrappedKey, self.code) = (salt, workFactor, wrappedKey, code)
            nonce = Data(rest.prefix(16))
            payload = Data(rest.dropFirst(16))
        }
    }

    /// The first chunk of the payload, and also the last.
    private static var lastChunk: ChaChaPoly.Nonce { try! .init(data: Data(count: 11) + [1]) }

    private static func scrypt(_ password: String, salt: Data, workFactor: Int) throws -> SymmetricKey {
        // The same letters can be stored in two ways. Always use one of them.
        let bytes = Data(password.precomposedStringWithCanonicalMapping.utf8)
        return try KDF.Scrypt.deriveKey(
            from: bytes, salt: Data("\(intro)/scrypt".utf8) + salt, outputByteCount: 32,
            rounds: 1 << workFactor, blockSize: 8, parallelism: 1, maxMemory: (1 << workFactor) * 1024 + (64 << 20))
    }

    private static func derive(_ key: SymmetricKey, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data(info.utf8), outputByteCount: 32)
    }

    private static func random(_ count: Int) -> Data { SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) } }

    // The format leaves out the padding, and allows only one spelling of the same bytes.
    private static func base64(_ data: Data) -> String { data.base64EncodedString().replacing("=", with: "") }
    private static func decode(_ text: Substring) -> Data? {
        guard let data = Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4)) else { return nil }
        return base64(data) == text ? data : nil
    }
}
