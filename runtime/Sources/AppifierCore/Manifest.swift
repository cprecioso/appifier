import Foundation

/// Everything that is particular to this app.
package struct Manifest: Sendable {
    package var app: App
    package var configuration: AppConfiguration
    package var composition: Composition

    /// From `Info.plist`, where macOS needs it too.
    package struct App: Sendable {
        package var name: String
        package var identifier: String
        package var documentExtension: String
        package var documentTypeName: String

        package init(name: String, identifier: String, documentExtension: String, documentTypeName: String) {
            (self.name, self.identifier) = (name, identifier)
            (self.documentExtension, self.documentTypeName) = (documentExtension, documentTypeName)
        }

        init(bundle: Bundle) throws {
            guard let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, let identifier = bundle.bundleIdentifier,
                let type = (bundle.object(forInfoDictionaryKey: "UTExportedTypeDeclarations") as? [[String: Any]])?.first,
                let typeName = type["UTTypeDescription"] as? String,
                let fileExtension = ((type["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String])?.first
            else { throw CocoaError(.propertyListReadCorrupt) }
            self.init(name: name, identifier: identifier, documentExtension: fileExtension, documentTypeName: typeName)
        }
    }

    /// What the builder read from the compose file and the images. Its side, with
    /// comments on every field, is internal/manifest/manifest.go.
    package struct Composition: Codable, Sendable {
        package var initImage: String
        package var secrets: [String]
        /// In start order.
        package var services: [Service]
    }

    package struct Service: Codable, Sendable {
        package var name: String
        package var image: Image
        package var hostname: String
        package var hostnames: [String]
        package var arguments: [String]
        package var environment: [String: String]
        package var user: String
        package var workingDirectory: String
        package var noNewPrivileges: Bool
        package var useInit: Bool
        package var sharedMemoryMiB: Int
        package var stopSignal: String
        package var stopGraceSeconds: Double
        package var restart: Restart
        package var healthcheck: Healthcheck?
        package var dependsOn: [Dependency]
        package var volumes: [Volume]
        package var tmpfs: [Tmpfs]
        package var hostFiles: [HostFile]
    }

    package struct Image: Codable, Sendable, Hashable {
        package var reference: String
        package var source: String
    }

    package struct Restart: Codable, Sendable {
        package enum Policy: String, Codable, Sendable {
            case no
            case always
            case onFailure = "on-failure"
        }
        package var policy: Policy
        package var maxRetries: Int
    }

    package struct Healthcheck: Codable, Sendable {
        package var command: [String]
        package var intervalSeconds: Double
        package var timeoutSeconds: Double
        package var startPeriodSeconds: Double
        package var retries: Int
    }

    package struct Dependency: Codable, Sendable {
        package enum Condition: String, Codable, Sendable {
            case started, healthy, completed
        }
        package var service: String
        package var condition: Condition
    }

    package struct Volume: Codable, Sendable {
        package var key: String
        package var target: String
        package var readOnly: Bool
        package var copyFromImage: Bool
    }

    package struct HostFile: Codable, Sendable {
        package enum Kind: String, Codable, Sendable { case localtime, timezone }
        package var target: String
        package var kind: Kind
    }

    package struct Tmpfs: Codable, Sendable {
        package var target: String
        package var options: [String]
    }

    /// Images the app needs, without repetitions.
    package var images: [Image] {
        var seen = Set<String>()
        return composition.services.map(\.image).filter { seen.insert($0.reference).inserted }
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
