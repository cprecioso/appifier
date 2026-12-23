import Containerization
import Foundation

/// The runtime's half of the conversation with cmd/appifier-guest/supervise.go.
enum Supervision {
    static let toolsDirectory = "/.appifier/bin"
    static let guestProgram = "\(toolsDirectory)/appifier-guest"

    /// What the supervisor needs to know about its service.
    struct Configuration: Encodable {
        struct Mount: Encodable {
            var target: String
            var staging = ""
            var readOnly = false
            var copyFromImage = false
            var options: [String] = []
        }
        struct File: Encodable {
            var target: String
            var content: Data
        }
        var arguments: [String]
        var user: String
        var workingDirectory: String
        var noNewPrivileges: Bool
        var useInit: Bool
        var stopSignal: String
        var stopGraceSeconds: Double
        var restart: Manifest.Restart
        var mounts: [Mount]
        var files: [File]

        init(_ service: Manifest.Service) {
            arguments = service.arguments
            user = service.user
            workingDirectory = service.workingDirectory
            noNewPrivileges = service.noNewPrivileges
            useInit = service.useInit
            stopSignal = service.stopSignal
            stopGraceSeconds = service.stopGraceSeconds
            restart = service.restart
            mounts = service.tmpfs.map { Mount(target: $0.target, options: $0.options) }
            mounts += service.volumes.map {
                Mount(target: $0.target, staging: Supervision.staging($0), readOnly: $0.readOnly, copyFromImage: $0.copyFromImage)
            }
            files = service.hostFiles.map { File(target: $0.target, content: Self.content(of: $0.kind)) }
        }

        private static func content(of kind: Manifest.HostFile.Kind) -> Data {
            switch kind {
            // macOS and Linux use the same format. An empty file means UTC.
            case .localtime: (try? Data(contentsOf: URL(filePath: "/etc/localtime"))) ?? Data()
            case .timezone: Data("\(TimeZone.current.identifier)\n".utf8)
            }
        }
    }

    /// Where a volume is mounted until the supervisor moves it into place.
    static func staging(_ volume: Manifest.Volume) -> String { "/.appifier/volumes/\(volume.key)" }

    /// One line on the supervisor's standard error.
    struct Event: Decodable {
        enum Kind: String, Decodable { case started, exited, finished, stopped, failed }
        var event: Kind
        var pid: Int32?
        var code: Int32
        var message: String?
        var restartInSeconds: Double?
    }
}

/// What is known about one service right now.
package struct ServiceStatus: Sendable {
    package enum Phase: Sendable, Equatable {
        case waiting
        case running(pid: Int32)
        /// It ended and will be started again.
        case restarting
        /// It ended for good.
        case finished(code: Int32)
    }
    package enum Health: String, Sendable { case unknown, starting, healthy, unhealthy }

    package internal(set) var phase = Phase.waiting
    package internal(set) var health = Health.unknown
    /// How many times it ended although it should be running.
    package internal(set) var restarts = 0

    mutating func apply(_ event: Supervision.Event) {
        switch event.event {
        case .started: phase = .running(pid: event.pid ?? 0)
        case .exited:
            phase = .restarting
            restarts += 1
        case .finished, .stopped: phase = .finished(code: event.code)
        case .failed: break  // Followed by one of the above, or by the end of the container.
        }
    }
}
