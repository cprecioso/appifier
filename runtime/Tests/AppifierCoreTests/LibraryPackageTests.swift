import Foundation
import Testing

@testable import AppifierCore

@Suite final class LibraryPackageTests {
    private let folder: URL
    private let resources: AppResources

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "appifier-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(ManifestTests.golden()).write(to: folder.appending(path: "manifest.json"))
        for name in ["blank.asif", "empty.asif"] { try Data("disk".utf8).write(to: folder.appending(path: name)) }
        resources = try AppResources(directory: folder)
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
        newer.secrets.append("NEW_PASSWORD")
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

    @Test func appsThatRequireEncryptionRefuseOthers() async throws {
        let url = try await create("a.lib")
        var strict = resources.manifest
        strict.encryption = .always
        #expect { try LibraryPackage.open(at: url, manifest: strict) } throws: { "\($0)".contains("not encrypted") }
        #expect { try LibraryPackage.Lock(url: url, manifest: strict) } throws: { "\($0)".contains("not encrypted") }
        #expect(try LibraryPackage.Lock(url: url, manifest: resources.manifest) == nil)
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
}
