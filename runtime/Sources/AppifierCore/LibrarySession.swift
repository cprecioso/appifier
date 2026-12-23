import Foundation
import os

/// Runs the services of one open document, from opening to closing.
package actor LibrarySession {
    package enum State: Sendable {
        /// Getting ready. `fraction` is nil when the end cannot be predicted.
        case starting(message: String, detail: String, fraction: Double?)
        case running(any FrontendTransport)
        case failed(UserFacingError)
        case stopping
        case stopped
    }

    /// First-time setup of a big app can take minutes, but not this long.
    private static let startLimit = Duration.seconds(15 * 60)

    private let resources: AppResources
    private let paths: AppPaths
    private let images: ImageLibrary
    private let library: LibraryPackage
    private let logger: Logger

    private nonisolated let observedState = Observed(State.starting(message: "Opening…", detail: "", fraction: nil))
    private var work: Task<Void, Never>?
    private var pod: ServicePod?
    private var transport: (any FrontendTransport)?
    private var scratch: ScratchDirectory?
    private var isStopping = false
    /// Of the run that ended last, for encrypted documents.
    private var lastLogs = ""

    package init(library: LibraryPackage, resources: AppResources, paths: AppPaths, images: ImageLibrary) {
        self.library = library
        self.resources = resources
        self.paths = paths
        self.images = images
        logger = Logger(subsystem: resources.manifest.app.identifier, category: "session")
    }

    package nonisolated var state: State { observedState.value }
    package nonisolated var states: AsyncStream<State> { observedState.values() }

    /// Log files of this document's services. Nil if it is encrypted: then its logs
    /// are inside it, see `logText`.
    package nonisolated var logDirectory: URL? { library.isEncrypted ? nil : paths.logs.appending(path: library.info.id.uuidString) }

    /// The logs of an encrypted document.
    package func logText() async -> String {
        if let pod, let text = try? await pod.libraryLogText() { return text }
        return pod?.recentLogText ?? lastLogs
    }

    // MARK: Start

    /// Starts the services. Also starts them again after a failure.
    package func start() {
        guard work == nil, !isStopping else { return }
        work = Task {
            do {
                try await launch()
            } catch {
                await tearDown()
                if !isStopping {
                    let error = UserFacingError("\(resources.manifest.app.name) could not open this library.", cause: error)
                    logger.error("start failed: \(error.message) \(error.detail)")
                    set(.failed(error))
                }
            }
            work = nil
        }
    }

    private func launch() async throws {
        let manifest = resources.manifest
        if let logDirectory { try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true) }
        set(.starting(message: "Opening…", detail: "", fraction: nil))
        let prepared = try await images.prepare(manifest) { [observedState] progress in
            observedState.update { $0 = Self.describe(progress) }
        }
        try Task.checkCancellation()

        set(.starting(message: "Starting…", detail: "", fraction: nil))
        let scratch = try ScratchDirectory(in: paths.support.appending(path: "running"))
        self.scratch = scratch
        let pod = try await ServicePod.boot(resources: resources, images: prepared, library: library, scratch: scratch.url, logs: logDirectory)
        self.pod = pod

        let host = manifest.configuration.frontend.host
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { [observedState] in
                try await pod.startServices { service in
                    observedState.update { $0 = .starting(message: "Starting…", detail: service.name, fraction: nil) }
                }
                try await FrontendProbe.waitUntilReady(host: host, dial: pod.dial)
                return true
            }
            group.addTask {
                try await pod.watchForFailures()
                return false
            }
            group.addTask {
                await pod.waitUntilGone()
                try Task.checkCancellation()
                throw Self.goneError
            }
            group.addTask {
                try await Task.sleep(for: Self.startLimit)
                throw UserFacingError("The page did not appear.", detail: "“\(manifest.configuration.frontend.service)” did not answer on port \(manifest.configuration.frontend.port).")
            }
            while let ready = try await group.next(), !ready {}
            group.cancelAll()
        }

        let transport = try await LoopbackProxy.start(host: host, dial: pod.dial)
        self.transport = transport
        try? library.record(images: Dictionary(uniqueKeysWithValues: manifest.composition.services.map { ($0.name, $0.image.reference) }))
        logger.info("running")
        set(.running(transport))
        Task { await self.noticeUnexpectedEnd(of: pod) }
    }

    private static let goneError = UserFacingError(
        "The virtual machine stopped unexpectedly.", detail: "Your data is safe up to the last completed change. Try opening the library again.")

    private func noticeUnexpectedEnd(of pod: ServicePod) async {
        await pod.waitUntilGone()
        guard self.pod === pod, !isStopping else { return }
        logger.error("the virtual machine is gone")
        await tearDown()
        if !isStopping { set(.failed(Self.goneError)) }
    }

    private static func describe(_ progress: ImageLibrary.Progress) -> State {
        switch progress.step {
        case .unpacking:
            return .starting(message: "Setting up for the first time…", detail: "Unpacking \(progress.image ?? "")", fraction: nil)
        case .downloading where progress.totalBytes == 0:
            return .starting(message: "Downloading…", detail: "", fraction: nil)
        case .downloading:
            let completed = progress.completedBytes.formatted(.byteCount(style: .file))
            let total = progress.totalBytes.formatted(.byteCount(style: .file))
            return .starting(
                message: "Downloading…", detail: "\(completed) of \(total). This is only needed once.",
                fraction: Double(progress.completedBytes) / Double(progress.totalBytes))
        }
    }

    // MARK: Create

    /// Makes a new document, encrypted if there is a password. See `LibraryPackage`.
    package static func createLibrary(
        at url: URL, password: String?, resources: AppResources, paths: AppPaths, images: ImageLibrary, progress: @escaping @Sendable (State) -> Void
    ) async throws -> (key: LibraryKey?, isRemembered: Bool) {
        guard let password else { return try await LibraryPackage.create(at: url, resources: resources) }
        // The disk is formatted in a virtual machine, because only that sees inside.
        let guestSystem = try await images.prepareGuestSystem(resources.manifest) { progress(describe($0)) }
        progress(.starting(message: "Creating the library…", detail: "", fraction: nil))
        let scratch = try ScratchDirectory(in: paths.support.appending(path: "running"))
        defer { withExtendedLifetime(scratch) {} }
        return try await LibraryPackage.create(
            at: url, resources: resources, encryption: .init(password: password, guestSystem: guestSystem, scratch: scratch.url))
    }

    // MARK: Stop

    /// Shuts the services down and releases the document. Safe to call at any time.
    package func stop() async {
        guard !isStopping else {
            _ = try? await observedState.first { if case .stopped = $0 { true } else { false } }
            return
        }
        isStopping = true
        set(.stopping)
        work?.cancel()
        await work?.value
        await tearDown()
        logger.info("stopped")
        set(.stopped)
    }

    private func tearDown() async {
        let (pod, transport) = (pod, transport)
        self.pod = nil
        self.transport = nil
        await transport?.stop()
        do {
            try await pod?.stop()
        } catch {
            logger.error("stop failed: \(error)")
        }
        if library.isEncrypted, let pod { lastLogs = pod.recentLogText }
        scratch = nil
    }

    private func set(_ state: State) { observedState.update { $0 = state } }

    // MARK: Diagnosis

    package var serviceStatuses: [String: ServiceStatus] { pod?.statuses ?? [:] }

    /// For automated tests only.
    package func crash(service: String) async throws { try await pod?.crash(service) }

    /// For automated tests only: as if the virtual machine had failed, and the user
    /// tries again.
    package func restart() async {
        guard !isStopping, work == nil else { return }
        await tearDown()
        start()
    }

    /// For automated tests only. See `NetworkNeighbour`.
    package func neighbour() async throws -> NetworkNeighbour {
        guard let pod, let scratch else { throw UserFacingError("The library is not running.") }
        let system = try await images.prepare(resources.manifest) { _ in }.guestSystem
        return try await NetworkNeighbour.boot(resources: resources, guestSystem: system, internet: pod.internet, scratch: scratch.url)
    }

    /// For automated tests only. Runs a command and passes on what it prints.
    package func run(_ command: [String], in service: String, timeout: Double) async throws -> (status: Int32, output: String) {
        guard let pod else { throw UserFacingError("The library is not running.") }
        let lines = Observed<[String]>([])
        let writer = LineWriter { line in lines.update { $0.append(line) } }
        let status = try await pod.run(command, in: service, timeout: timeout, output: writer, asRoot: true)
        writer.close()
        return (status, lines.value.joined(separator: "\n"))
    }
}

/// Disks of running containers. Removed when closed, and after a crash by the
/// next launch.
private final class ScratchDirectory: Sendable {
    let url: URL
    private let lock: FileLock

    init(in parent: URL) throws {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        Self.removeAbandoned(in: parent)
        url = parent.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard let lock = try FileLock(at: url.appending(path: "lock")) else { throw CocoaError(.fileLocking) }
        self.lock = lock
    }

    private static func removeAbandoned(in parent: URL) {
        let entries = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where (try? FileLock(at: entry.appending(path: "lock"))) != nil {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
