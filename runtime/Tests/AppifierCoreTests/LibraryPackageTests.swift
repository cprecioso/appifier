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
        try Data("disk".utf8).write(to: folder.appending(path: "blank.asif"))
        resources = try AppResources(directory: folder)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func create(_ name: String) throws -> URL {
        let url = folder.appending(path: name)
        try LibraryPackage.create(at: url, resources: resources)
        return url
    }

    @Test func everyDocumentGetsItsOwnSecrets() throws {
        let first = try LibraryPackage.open(at: create("a.lib"), manifest: resources.manifest)
        let second = try LibraryPackage.open(at: create("b.lib"), manifest: resources.manifest)
        let secrets = [first, second].compactMap { $0.info.secrets["PAPERLESS_SECRET_KEY"] }
        #expect(secrets.count == 2)
        #expect(secrets.allSatisfy { $0.count == 64 })
        #expect(secrets[0] != secrets[1])
        let users = [first, second].compactMap { $0.info.secrets["PAPERLESS_ADMIN_USER"] }
        #expect(users.count == 2 && users[0] != users[1])
        #expect(users.allSatisfy { $0.wholeMatch(of: /user-[a-z2-9]{6}/) != nil })
    }

    @Test func olderDocumentsGetNewSecrets() throws {
        let url = try create("a.lib")
        var newer = resources.manifest
        newer.secrets += [
            .init(name: "NEW_PASSWORD", kind: .password, olderDocuments: ""),
            .init(name: "NEW_USER", kind: .username, olderDocuments: "admin"),
        ]
        let before = try LibraryPackage.open(at: url, manifest: resources.manifest).info.secrets
        let after = try LibraryPackage.open(at: url, manifest: newer).info.secrets
        #expect(after["NEW_PASSWORD"]?.count == 64)
        #expect(after["NEW_USER"] == "admin")
        #expect(after.filter { !$0.key.hasPrefix("NEW_") } == before)
        #expect(try LibraryPackage.open(at: url, manifest: newer).info.secrets == after)
    }

    @Test func opensOnlyOnceAtATime() throws {
        let url = try create("a.lib")
        do {
            let library = try LibraryPackage.open(at: url, manifest: resources.manifest)
            #expect { try LibraryPackage.open(at: url, manifest: resources.manifest) } throws: { "\($0)".contains("already open") }
            withExtendedLifetime(library) {}
        }
        _ = try LibraryPackage.open(at: url, manifest: resources.manifest)
    }

    @Test func neverReplacesADocument() throws {
        let url = try create("a.lib")
        let before = try Data(contentsOf: url.appending(path: "Info.json"))
        #expect(throws: UserFacingError.self) { try LibraryPackage.create(at: url, resources: resources) }
        #expect(try Data(contentsOf: url.appending(path: "Info.json")) == before)
    }

    @Test func refusesDocumentsOfOtherApps() throws {
        let url = try create("a.lib")
        var other = resources.manifest
        other.app.identifier = "com.example.other"
        #expect { try LibraryPackage.open(at: url, manifest: other) } throws: { "\($0)".contains("different app") }
    }

    @Test func onlyTheUserCanReadADocument() throws {
        let url = try create("a.lib")
        for path in ["", "Info.json", "data.asif"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.appending(path: path).path(percentEncoded: false))
            let permissions = try #require(attributes[.posixPermissions] as? Int)
            #expect(permissions & 0o077 == 0, "\(path)")
        }
    }

    @Test func finderDuplicatesAreToldApart() throws {
        let url = try create("a.lib")
        let copy = folder.appending(path: "a copy.lib")
        try FileManager.default.copyItem(at: url, to: copy)
        let original = try LibraryPackage.open(at: url, manifest: resources.manifest)
        let duplicate = try LibraryPackage.open(at: copy, manifest: resources.manifest)
        #expect(original.info.id == duplicate.info.id)
        #expect(original.copyIdentifier != duplicate.copyIdentifier)
    }
}
