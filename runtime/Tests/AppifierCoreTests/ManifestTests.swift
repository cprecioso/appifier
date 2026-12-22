import Foundation
import Testing

@testable import AppifierCore

@Suite struct ManifestTests {
    /// Written by the builder's tests, so both sides have to agree.
    static func golden() throws -> Manifest {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..")
        return try Manifest.load(from: root.appending(path: "testdata/manifest.golden.json"))
    }

    @Test func readsWhatTheBuilderWrites() throws {
        let manifest = try Self.golden()
        #expect(manifest.services.map(\.name) == ["broker", "db", "webserver"])
        #expect(manifest.frontend.port == 8000)
        #expect(manifest.diskSync == .full)
        #expect(manifest.internetAccess == false)
        #expect(manifest.services[2].healthcheck?.retries == 5)
    }

    @Test func fillsInSecrets() throws {
        let service = try Self.golden().services[2].resolving(secrets: ["PAPERLESS_SECRET_KEY": "abc"])
        #expect(service.environment["PAPERLESS_SECRET_KEY"] == "abc")
    }
}
