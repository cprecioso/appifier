import Foundation

/// What the builder decided about this app. The builder's side, with comments
/// on every field, is internal/manifest/manifest.go.
public struct Manifest: Codable, Sendable {
    public static let supportedSchemaVersion = 1

    public var schemaVersion: Int
    public var app: App
    public var frontend: Frontend
    public var vm: VM
    public var diskSync: DiskSync
    public var initImage: String
    public var secrets: [Secret]
    /// In start order.
    public var services: [Service]
    public var automation: Bool

    public struct App: Codable, Sendable {
        public var name: String
        public var identifier: String
        public var slug: String
        public var documentExtension: String
        public var documentTypeName: String
    }

    public struct Frontend: Codable, Sendable {
        public var service: String
        public var port: Int
    }

    public struct VM: Codable, Sendable {
        public var cpus: Int
        public var memoryMiB: Int
    }

    public struct Service: Codable, Sendable {
        public var name: String
        public var image: Image
        public var hostname: String
        public var hostnames: [String]
        public var arguments: [String]
        public var environment: [String: String]
        public var user: String
        public var workingDirectory: String
        public var noNewPrivileges: Bool
        public var useInit: Bool
        public var sharedMemoryMiB: Int
        public var stopSignal: String
        public var stopGraceSeconds: Double
        public var restart: Restart
        public var healthcheck: Healthcheck?
        public var dependsOn: [Dependency]
        public var volumes: [Volume]
        public var tmpfs: [Tmpfs]
        public var hostFiles: [HostFile]
    }

    public struct Image: Codable, Sendable, Hashable {
        public var reference: String
        public var source: String
    }

    public struct Restart: Codable, Sendable {
        public enum Policy: String, Codable, Sendable {
            case no
            case always
            case onFailure = "on-failure"
        }
        public var policy: Policy
        public var maxRetries: Int
    }

    public struct Healthcheck: Codable, Sendable {
        public var command: [String]
        public var intervalSeconds: Double
        public var timeoutSeconds: Double
        public var startPeriodSeconds: Double
        public var retries: Int
    }

    public struct Dependency: Codable, Sendable {
        public enum Condition: String, Codable, Sendable {
            case started, healthy, completed
        }
        public var service: String
        public var condition: Condition
    }

    public struct Volume: Codable, Sendable {
        public var key: String
        public var target: String
        public var readOnly: Bool
        public var copyFromImage: Bool
    }

    public struct Secret: Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case password, username }
        public var name: String
        public var kind: Kind
        /// For documents from before the app had this secret. Random if empty.
        public var olderDocuments: String
    }

    public struct HostFile: Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case localtime, timezone }
        public var target: String
        public var kind: Kind
    }

    public struct Tmpfs: Codable, Sendable {
        public var target: String
        public var options: [String]
    }

    public static func load(from url: URL) throws -> Manifest {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        guard manifest.schemaVersion == supportedSchemaVersion else {
            throw UserFacingError("This app was built incorrectly.", detail: "Manifest version \(manifest.schemaVersion) is not supported.")
        }
        return manifest
    }

    /// Images the app needs, without repetitions.
    public var images: [Image] {
        var seen = Set<String>()
        return services.map(\.image).filter { seen.insert($0.reference).inserted }
    }
}

extension Manifest.Service {
    /// Puts a document's own secrets where the builder left placeholders.
    func resolving(secrets: [String: String]) -> Self {
        func resolve(_ text: String) -> String {
            secrets.reduce(text) { $0.replacingOccurrences(of: "@@appifier-secret:\($1.key)@@", with: $1.value) }
        }
        var copy = self
        copy.arguments = arguments.map(resolve)
        copy.environment = environment.mapValues(resolve)
        return copy
    }
}
