import Foundation
import Testing

@testable import AppifierCore

@Suite final class LibraryPackageTests {
    private let folder: URL
    private let resources: AppResources

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "appifier-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var configuration = ManifestTests.configuration
        configuration.encryption = .optional
        try JSONEncoder().encode(ManifestTests.golden().composition).write(to: folder.appending(path: configuration.services))
        for name in ["blank.asif", "empty.asif"] { try Data("disk".utf8).write(to: folder.appending(path: name)) }
        resources = try AppResources(app: ManifestTests.app, configuration: configuration, directory: folder)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func create(_ name: String) async throws -> URL {
        let url = folder.appending(path: name)
        try await LibraryPackage.create(at: url, resources: resources)
        return url
    }

    @Test func everyDocumentGetsItsOwnSecrets() async throws {
        let first = try await LibraryPackage.open(at: create("a.lib"), manifest: resources.manifest)
        let second = try await LibraryPackage.open(at: create("b.lib"), manifest: resources.manifest)
        let secrets = [first, second].compactMap { $0.info.secrets["PAPERLESS_SECRET_KEY"] }
        #expect(secrets.count == 2)
        #expect(secrets.allSatisfy { $0.count == 64 })
        #expect(secrets[0] != secrets[1])
    }

    @Test func olderDocumentsGetNewSecrets() async throws {
        let url = try await create("a.lib")
        var newer = resources.manifest
        newer.composition.secrets.append("NEW_PASSWORD")
        let before = try LibraryPackage.open(at: url, manifest: resources.manifest).info.secrets
        let after = try LibraryPackage.open(at: url, manifest: newer).info.secrets
        #expect(after["NEW_PASSWORD"]?.count == 64)
        #expect(after.filter { $0.key != "NEW_PASSWORD" } == before)
        #expect(try LibraryPackage.open(at: url, manifest: newer).info.secrets == after)
    }

    @Test func opensOnlyOnceAtATime() async throws {
        let url = try await create("a.lib")
        do {
            let library = try LibraryPackage.open(at: url, manifest: resources.manifest)
            #expect { try LibraryPackage.open(at: url, manifest: resources.manifest) } throws: { "\($0)".contains("already open") }
            withExtendedLifetime(library) {}
        }
        _ = try LibraryPackage.open(at: url, manifest: resources.manifest)
    }

    @Test func neverReplacesADocument() async throws {
        let url = try await create("a.lib")
        let before = try Data(contentsOf: url.appending(path: "Info.json"))
        await #expect(throws: UserFacingError.self) { try await LibraryPackage.create(at: url, resources: resources) }
        #expect(try Data(contentsOf: url.appending(path: "Info.json")) == before)
    }

    @Test func refusesDocumentsOfOtherApps() async throws {
        let url = try await create("a.lib")
        var other = resources.manifest
        other.app.identifier = "com.example.other"
        #expect { try LibraryPackage.open(at: url, manifest: other) } throws: { "\($0)".contains("different app") }
    }

    @Test func appsThatRequireEncryptionOnlyMakeEncryptedDocuments() async throws {
        let existing = try await create("a.lib"), new = folder.appending(path: "b.lib")
        let strict = try AppResources(app: ManifestTests.app, configuration: ManifestTests.configuration, directory: folder)
        await #expect { try await LibraryPackage.create(at: new, resources: strict) } throws: { "\($0)".contains("needs a password") }
        #expect(!FileManager.default.fileExists(atPath: new.path(percentEncoded: false)))
        // Documents from before still open.
        #expect(try LibraryPackage.Lock(url: existing, manifest: strict.manifest) == nil)
        _ = try LibraryPackage.open(at: existing, manifest: strict.manifest)
    }

    @Test func refusesNewerFormats() async throws {
        let url = try await create("a.lib"), file = url.appending(path: "Info.json")
        let text = try String(contentsOf: file, encoding: .utf8).replacing("\"format\" : 1", with: "\"format\" : 3")
        try text.write(to: file, atomically: true, encoding: .utf8)
        #expect { try LibraryPackage.open(at: url, manifest: resources.manifest) } throws: { "\($0)".contains("newer version") }
    }

    @Test func onlyTheUserCanReadADocument() async throws {
        let url = try await create("a.lib")
        for path in ["", "Info.json", "data.asif"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.appending(path: path).path(percentEncoded: false))
            let permissions = try #require(attributes[.posixPermissions] as? Int)
            #expect(permissions & 0o077 == 0, "\(path)")
        }
    }

    @Test func finderDuplicatesAreToldApart() async throws {
        let url = try await create("a.lib")
        let copy = folder.appending(path: "a copy.lib")
        try FileManager.default.copyItem(at: url, to: copy)
        let original = try LibraryPackage.open(at: url, manifest: resources.manifest)
        let duplicate = try LibraryPackage.open(at: copy, manifest: resources.manifest)
        #expect(original.info.id == duplicate.info.id)
        #expect(original.copyIdentifier != duplicate.copyIdentifier)
    }

    @Test func followsADocumentThatIsMoved() async throws {
        let old = try await create("a.lib"), new = folder.appending(path: "b.lib")
        let library = try LibraryPackage.open(at: old, manifest: resources.manifest), identifier = library.copyIdentifier
        try FileManager.default.moveItem(at: old, to: new)
        _ = try await create("a.lib")
        let other = try Data(contentsOf: old.appending(path: "Info.json"))

        #expect(library.isAt(new) && !library.isAt(old))
        #expect(library.copyIdentifier == identifier)
        try library.record(images: ["db": "postgres:18"])
        #expect(try String(contentsOf: new.appending(path: "Info.json"), encoding: .utf8).contains("postgres:18"))
        #expect(try Data(contentsOf: old.appending(path: "Info.json")) == other)
        #expect(try library.disk().resourceValues(forKeys: [.fileSizeKey]).fileSize == 4)
        #expect { try LibraryPackage.open(at: new, manifest: resources.manifest) } throws: { "\($0)".contains("already open") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: new.path(percentEncoded: false)).sorted() == ["Info.json", "data.asif", "lock"])
    }

    @Test func recoversADeletedDocument() async throws {
        let url = try await create("a.lib")
        let library = try LibraryPackage.open(at: url, manifest: resources.manifest)
        try FileManager.default.removeItem(at: url)
        _ = try await create("a.lib")
        #expect(library.url == nil)
        #expect(throws: UserFacingError.self) { try library.disk() }
        #expect(throws: (any Error).self) { try library.record(images: ["db": "postgres:18"]) }

        let recovered = try await library.recover()
        #expect(recovered.lastPathComponent == "a (recovered).lib")
        #expect(library.isAt(recovered))
        #expect(try Data(contentsOf: recovered.appending(path: "data.asif")) == Data("disk".utf8))
        #expect { try LibraryPackage.open(at: recovered, manifest: resources.manifest) } throws: { "\($0)".contains("already open") }
    }
}
