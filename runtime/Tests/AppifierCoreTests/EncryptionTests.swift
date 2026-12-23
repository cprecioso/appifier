import Foundation
import Testing

@testable import AppifierCore

@Suite struct PasswordFileTests {
    private let key = Data((0..<32).map { UInt8($0) })

    @Test func opensOnlyWithThePassword() throws {
        let file = try PasswordFile.seal(key, password: "correct horse battery")
        #expect(PasswordFile.isWellFormed(file))
        #expect(try PasswordFile.open(file, password: "correct horse battery") == key)
        #expect(throws: PasswordFile.Failure.wrongPassword) { try PasswordFile.open(file, password: "Correct horse battery") }
        #expect(try PasswordFile.seal(key, password: "correct horse battery") != file)
    }

    /// Keyboards and systems differ in how they put an é together.
    @Test func acceptsEveryFormOfALetter() throws {
        let file = try PasswordFile.seal(key, password: "caf\u{e9} caf\u{e9} caf\u{e9}")
        #expect(try PasswordFile.open(file, password: "cafe\u{301} cafe\u{301} cafe\u{301}") == key)
    }

    @Test func noticesDamage() throws {
        let file = try PasswordFile.seal(key, password: "correct horse battery")
        // Not every byte, because each try takes a second.
        for index in [0, 10, 30, file.count / 2, file.count - 20, file.count - 1] {
            var damaged = file
            damaged[index] ^= 1
            #expect(throws: PasswordFile.Failure.self, "byte \(index)") { try PasswordFile.open(damaged, password: "correct horse battery") }
        }
        for count in [0, 20, file.count - 1] {
            #expect(!PasswordFile.isWellFormed(file.prefix(count)), "\(count) bytes")
        }
    }
}

@Suite struct LibraryKeyTests {
    @Test func bindsDataToItsUseAndLibrary() throws {
        let key = LibraryKey(), library = UUID(), data = Data("secret".utf8)
        let sealed = try key.seal(data, for: .info, library: library)
        #expect(try key.open(sealed, for: .info, library: library) == data)
        #expect(throws: (any Error).self) { try key.open(sealed, for: .web, library: library) }
        #expect(throws: (any Error).self) { try key.open(sealed, for: .info, library: UUID()) }
        #expect(throws: (any Error).self) { try LibraryKey().open(sealed, for: .info, library: library) }
        for index in sealed.indices {
            var changed = sealed
            changed[index] ^= 1
            #expect(throws: (any Error).self) { try key.open(changed, for: .info, library: library) }
        }
    }

    @Test func derivesTheDiskKey() throws {
        // Libraries become unreadable if this ever changes.
        let key = try #require(LibraryKey(Data((0..<32).map { UInt8($0) })))
        let hex = key.diskKey.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        #expect(hex == "d488bd22b1d072d678a910daba6d01b48c57b727d4d63316b49a30f32b8542bfc04583d3462b8bef1b7df2d6feffcc2e262536031c3ebef3251cb8969712b7ea")
    }
}
