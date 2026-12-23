import Foundation
import Testing

@testable import AppifierCore

@Suite struct ManifestTests {
    static let app = Manifest.App(
        name: "Paperless", identifier: "local.appifier.paperless", documentExtension: "paperlesslib", documentTypeName: "Paperless Library")
    static let configuration = AppConfiguration(
        frontend: .init(service: "webserver", port: 8000, host: "paperless.localhost"), encryption: .always, services: "services.golden.json")

    /// Written by the builder's tests, so both sides have to agree.
    static func golden() throws -> Manifest {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..")
        return try AppResources(app: app, configuration: configuration, directory: root.appending(path: "testdata")).manifest
    }

    @Test func readsWhatTheBuilderWrites() throws {
        let manifest = try Self.golden()
        #expect(manifest.composition.services.map(\.name) == ["broker", "db", "webserver"])
        #expect(manifest.composition.services[2].healthcheck?.retries == 5)
    }

    @Test func fillsInSecrets() throws {
        let service = try Self.golden().composition.services[2].resolving(secrets: ["PAPERLESS_SECRET_KEY": "abc"])
        #expect(service.environment["PAPERLESS_SECRET_KEY"] == "abc")
    }
}
