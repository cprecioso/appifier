import Containerization
import ContainerizationEXT4
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import SystemPackage

/// The virtual machine of one open document, with every service in it.
///
/// Services share the machine's loopback interface and find each other by name
/// there. The Mac reaches the web page through one vsock port, which is not a
/// network port and cannot be reached by other programs.
final class ServicePod: Sendable {
    private static let bridge = "appifier-bridge"
    private static let bridgePort: UInt32 = 5000
    private static let dataVolume = EncryptedDisk.dataVolume
    private static let toolsVolume = EncryptedDisk.toolsVolume
    /// Folder on the document's disk, and in the bridge. Only used when encrypted.
    private static let logsFolder = "logs"

    private let pod: LinuxPod
    private let services: [Manifest.Service]
    private let status: [String: Observed<ServiceStatus>]
    private let logs: [String: ServiceLog]
    /// Set when the document is encrypted.
    private let libraryLogs: LibraryLogs?
    private let logWriter: Observed<LinuxProcess?> = Observed(nil)
    let internet: InternetAccess
    private let healthChecks: Observed<[Task<Void, Never>]> = Observed([])

    private init(pod: LinuxPod, services: [Manifest.Service], logs: [String: ServiceLog], libraryLogs: LibraryLogs?, internet: InternetAccess) {
        self.pod = pod
        self.services = services
        self.logs = logs
        self.libraryLogs = libraryLogs
        self.internet = internet
        status = Dictionary(uniqueKeysWithValues: services.map { ($0.name, Observed(ServiceStatus())) })
    }

    // MARK: Boot

    static func boot(
        resources: AppResources, images: ImageLibrary.Prepared, library: LibraryPackage, scratch: URL, logs directory: URL?
    ) async throws -> ServicePod {
        let manifest = resources.manifest
        let services = manifest.composition.services.map { $0.resolving(secrets: library.info.secrets) }
        let memory = UInt64(manifest.configuration.virtualMachine.memoryMiB) << 20
        let internet = try InternetAccess()
        let libraryDisk = try library.disk(), disk = libraryDisk.path(percentEncoded: false)

        let tools = scratch.appending(path: "tools.ext4")
        let bridgeRoot = scratch.appending(path: "bridge.ext4")
        var volumes: [LinuxPod.PodVolume] = [
            .init(name: toolsVolume, source: .diskImage(path: tools, readOnly: true), format: "ext4"),
            .init(name: dataVolume, source: .diskImage(path: libraryDisk), format: "ext4"),
        ]
        var modes = [disk: manifest.configuration.virtualMachine.diskSync.rawValue]
        var base: any VirtualMachineManager = manager(resources: resources, guestSystem: images.guestSystem)
        if let key = library.key {
            base = UnlockingVirtualMachineManager(base: base, disk: EncryptedDisk(key: key.diskKey))
            let changes = scratch.appending(path: "scratch.img")
            try makeSparseFile(at: changes, size: EncryptedDisk.scratchSize)
            modes[changes.path(percentEncoded: false)] = "none"
            volumes.insert(.init(name: EncryptedDisk.scratchVolume, source: .diskImage(path: changes), format: "ext4"), at: 1)
        }
        let manager = DiskSyncVirtualMachineManager(base: base, modes: modes), podVolumes = volumes
        try makeToolsDisk(at: tools, resources: resources)
        try FileManager.default.copyItem(at: tools, to: bridgeRoot)

        // Without a folder on the Mac, logs go into the document.
        let libraryLogs = directory == nil ? LibraryLogs() : nil
        func log(_ name: String) -> ServiceLog {
            guard let directory else { return ServiceLog { libraryLogs?.append($0, of: name) } }
            let file = LogFile(url: directory.appending(path: "\(name).log"))
            return ServiceLog(write: file.append)
        }
        let bootLog: BootLog = if let directory { .file(path: directory.appending(path: "system.log"), append: false) } else { .fileHandle(lines(to: log("system"))) }

        // The pod's name must differ from every service's: the framework keeps
        // the disks of both in one table.
        let pod = try LinuxPod("appifier-pod", vmm: manager, vm: VMResources(cpus: manifest.configuration.virtualMachine.cpus, memoryInBytes: memory)) { pod in
            pod.interfaces = internet.interfaces
            pod.dns = internet.dns
            pod.volumes = podVolumes
            pod.hosts = Hosts(entries: [
                .localHostIPV4(), .init(ipAddress: "127.0.0.1", hostnames: Array(Set(services.flatMap(\.hostnames))).sorted()),
            ])
            pod.bootLog = bootLog
        }

        let logs = Dictionary(uniqueKeysWithValues: services.map { ($0.name, log($0.name)) })
        let result = ServicePod(pod: pod, services: services, logs: logs, libraryLogs: libraryLogs, internet: internet)

        try await pod.addContainer(bridge, rootfs: disposable(bridgeRoot)) { container in
            container.process.arguments = ["/appifier-guest", "forward", "\(bridgePort)=127.0.0.1:\(manifest.configuration.frontend.port)"]
            container.memoryInBytes = 64 << 20
            container.readonlyPaths = []  // The firewall changes network settings.
            if libraryLogs != nil { container.mounts.append(.sharedMount(name: dataVolume, destination: "/\(logsFolder)", subpath: logsFolder)) }
        }
        for service in services {
            guard let image = images.images[service.image.reference] else { continue }
            let root = scratch.appending(path: "\(service.name).ext4")
            _ = try await images.snapshots.clone(image, to: root)
            try await result.add(service, root: root, memory: memory, cpus: manifest.configuration.virtualMachine.cpus)
        }
        try await pod.create()
        do {
            try await pod.startContainer(bridge)
            // Before any service starts, and no service starts without it.
            if let mode = firewallMode(manifest) { try await result.setUpFirewall(mode) }
            if let libraryLogs { try await result.startWriting(libraryLogs) }
        } catch {
            try? await pod.stop()
            throw error
        }
        return result
    }

    static func manager(resources: AppResources, guestSystem: URL) -> VZVirtualMachineManager {
        VZVirtualMachineManager(
            kernel: Kernel(path: resources.kernel, platform: .linuxArm),
            initialFilesystem: .block(format: "ext4", source: guestSystem.path(percentEncoded: false), destination: "/", options: ["ro"]))
    }

    private static func makeSparseFile(at url: URL, size: off_t) throws {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]), truncate(path, size) == 0
        else { throw POSIXError.current }
    }

    private func setUpFirewall(_ mode: String) async throws {
        let output = Observed("")
        let process = try await pod.execInContainer(Self.bridge, processID: "firewall") { process in
            process.arguments = ["/appifier-guest", "firewall", mode]
            process.capabilities = .allCapabilities
            process.stderr = LineWriter { line in output.update { $0 += line } }
        }
        try await process.start()
        let status = try await process.wait(timeoutInSeconds: 10)
        try? await process.delete()
        guard status.exitCode == 0 else {
            throw UserFacingError("The services could not be protected from the network.", detail: output.value)
        }
    }

    /// Always "install", except in tests. Those also prove that the firewall matters
    /// by running without it (nil), and block the way out as if the Mac was offline.
    private static func firewallMode(_ manifest: Manifest) -> String? {
        let mode = manifest.configuration.automation ? ProcessInfo.processInfo.environment["APPIFIER_FIREWALL"] : nil
        return mode == "off" ? nil : mode ?? "install"
    }

    /// Container file systems start fresh every time, so flushing them is waste.
    private static func disposable(_ disk: URL) -> Containerization.Mount {
        .block(
            format: "ext4", source: disk.path(percentEncoded: false), destination: "/",
            runtimeOptions: ["vzDiskImageSynchronizationMode=none"])
    }

    /// A small disk with the guest programs. It doubles as the bridge's root.
    static func makeToolsDisk(at url: URL, resources: AppResources) throws {
        let disk = try EXT4.Formatter(FilePath(url.path(percentEncoded: false)), minDiskSize: 16 << 20)
        for (name, file) in ["appifier-guest": resources.guestProgram, "mke2fs": resources.diskFormatter] {
            guard let program = InputStream(url: file) else { throw CocoaError(.fileReadNoSuchFile) }
            program.open()
            defer { program.close() }
            try disk.create(path: FilePath("/\(name)"), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: program)
        }
        for directory in ["/dev", "/etc", "/proc", "/sys"] {
            try disk.create(path: FilePath(directory), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }
        try disk.close()
    }

    private func add(_ service: Manifest.Service, root: URL, memory: UInt64, cpus: Int) async throws {
        let configuration = String(decoding: try JSONEncoder().encode(Supervision.Configuration(service)), as: UTF8.self)
        guard let log = logs[service.name], let status = status[service.name] else { return }

        try await pod.addContainer(service.name, rootfs: Self.disposable(root)) { container in
            container.hostname = service.hostname
            container.memoryInBytes = memory
            container.cpus = cpus
            container.process.arguments = [Supervision.guestProgram, "supervise", configuration]
            container.process.environmentVariables = service.environment.map { "\($0.key)=\($0.value)" }
            // Only the supervisor has these. It takes them away from the service.
            container.process.capabilities = .allCapabilities
            container.process.rlimits = [LinuxRLimit(kind: .openFiles, hard: 524_288, soft: 1024)]
            container.process.stdout = LineWriter(log.append)
            container.process.stderr = LineWriter { line in
                guard let event = try? JSONDecoder().decode(Supervision.Event.self, from: Data(line.utf8)) else {
                    return log.append(line)
                }
                log.append(Self.describe(event))
                status.update { $0.apply(event) }
            }
            if let index = container.mounts.firstIndex(where: { $0.destination == "/dev/shm" }) {
                container.mounts[index].options = ["nosuid", "noexec", "nodev", "mode=1777", "size=\(service.sharedMemoryMiB)m"]
            }
            container.mounts.append(.sharedMount(name: Self.toolsVolume, destination: Supervision.toolsDirectory, options: ["ro"]))
            for key in Set(service.volumes.map(\.key)).sorted() {
                guard let volume = service.volumes.first(where: { $0.key == key }) else { continue }
                container.mounts.append(.sharedMount(name: Self.dataVolume, destination: Supervision.staging(volume), subpath: "volumes/\(key)"))
            }
        }
    }

    private static func describe(_ event: Supervision.Event) -> String {
        switch event.event {
        case .started: "[appifier] started"
        case .exited: "[appifier] ended with code \(event.code), starting again in \(event.restartInSeconds ?? 0) s"
        case .finished: "[appifier] ended with code \(event.code)"
        case .stopped: "[appifier] stopped with code \(event.code)"
        case .failed: "[appifier] \(event.message ?? "failed")"
        }
    }

    // MARK: Services

    /// Starts every service once the ones it depends on are far enough.
    func startServices(starting: @Sendable (Manifest.Service) -> Void) async throws {
        for service in services {
            for dependency in service.dependsOn { try await wait(for: dependency, of: service) }
            starting(service)
            do {
                try await pod.startContainer(service.name)
            } catch {
                throw UserFacingError("The service “\(service.name)” could not be started.", cause: error)
            }
            if let check = service.healthcheck {
                let task = Task { await self.monitorHealth(of: service, check) }
                healthChecks.update { $0.append(task) }
            }
        }
    }

    private func wait(for dependency: Manifest.Dependency, of service: Manifest.Service) async throws {
        guard let status = status[dependency.service] else { return }
        try await status.first { current in
            if current.restarts >= Self.tooManyRestarts { throw failure(of: dependency.service) }
            switch (dependency.condition, current.phase) {
            case (.completed, .finished(code: 0)): return true
            case (.started, .running), (.started, .finished(code: 0)): return true
            case (_, .finished): throw failure(of: dependency.service)
            case (.healthy, _) where current.health == .unhealthy:
                throw UserFacingError(
                    "The service “\(dependency.service)” is not working correctly.",
                    detail: "“\(service.name)” needs it, but its healthcheck keeps failing.\n\n\(recentLog(of: dependency.service))")
            case (.healthy, _): return current.health == .healthy
            default: return false
            }
        }
    }

    /// Services that end this often before the page works are given up on.
    private static let tooManyRestarts = 6

    /// Throws when a service will clearly not come up. Never returns otherwise.
    func watchForFailures() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for service in services {
                guard let status = status[service.name] else { continue }
                group.addTask {
                    try await status.first { current in
                        if case .finished(let code) = current.phase, code != 0 { throw self.failure(of: service.name) }
                        if current.restarts >= Self.tooManyRestarts { throw self.failure(of: service.name) }
                        return false
                    }
                }
            }
            // Not waitForAll, which only throws once every task has ended.
            for try await _ in group {}
        }
    }

    private func failure(of service: String) -> UserFacingError {
        let isRetrying = (status[service]?.value.restarts ?? 0) > 0
        return UserFacingError("The service “\(service)” \(isRetrying ? "keeps stopping" : "failed").", detail: recentLog(of: service))
    }

    private func recentLog(of service: String) -> String {
        (logs[service]?.recentLines ?? []).suffix(12).joined(separator: "\n")
    }

    // MARK: Logs of encrypted documents

    /// A handle that passes every line written to it on to a log.
    private static func lines(to log: ServiceLog) -> FileHandle {
        let pipe = Pipe(), writer = LineWriter(log.append)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { writer.write(data) }
        }
        return pipe.fileHandleForWriting
    }

    private func startWriting(_ logs: LibraryLogs) async throws {
        let process = try await pod.execInContainer(Self.bridge, processID: "logs") { process in
            process.arguments = ["/appifier-guest", "write-logs", "/\(Self.logsFolder)"]
            process.stdin = logs
        }
        try await process.start()
        logWriter.update { $0 = process }
    }

    /// The logs of this run and the one before, from the document's disk.
    func libraryLogText() async throws -> String {
        let text = Observed<[String]>([])
        let output = LineWriter { line in text.update { $0.append(line) } }
        let process = try await pod.execInContainer(Self.bridge, processID: UUID().uuidString) { process in
            process.arguments = ["/appifier-guest", "show-logs", "/\(Self.logsFolder)"]
            process.stdout = output
        }
        try await process.start()
        _ = try await process.wait(timeoutInSeconds: 30)
        try? await process.delete()
        output.close()
        return text.value.joined(separator: "\n")
    }

    /// What is still in memory, for when the virtual machine is gone.
    var recentLogText: String {
        logs.sorted { $0.key < $1.key }.map { "===== \($0.key) =====\n\($0.value.recentLines.joined(separator: "\n"))\n" }.joined(separator: "\n")
    }

    var statuses: [String: ServiceStatus] { status.mapValues(\.value) }

    // MARK: Health

    /// Checks at the image's pace once a service is healthy, but every second
    /// before that, because others may be waiting. The time a service gets to
    /// become healthy is the same as in Docker.
    private func monitorHealth(of service: Manifest.Service, _ check: Manifest.Healthcheck) async {
        guard let status = status[service.name] else { return }
        status.update { $0.health = .starting }
        let deadline = ContinuousClock.now + .seconds(check.startPeriodSeconds + Double(check.retries) * check.intervalSeconds)
        var failures = 0
        while !Task.isCancelled {
            let healthy = await passes(check, for: service)
            if Task.isCancelled { return }
            failures = healthy ? 0 : failures + 1
            let wasHealthy = status.value.health == .healthy
            if healthy {
                if !wasHealthy { report(.healthy, for: service) }
            } else if wasHealthy ? failures >= check.retries : ContinuousClock.now > deadline {
                if status.value.health != .unhealthy { report(.unhealthy, for: service) }
            }
            try? await Task.sleep(for: .seconds(status.value.health == .starting ? min(1, check.intervalSeconds) : check.intervalSeconds))
        }
    }

    private func report(_ health: ServiceStatus.Health, for service: Manifest.Service) {
        logs[service.name]?.append("[appifier] \(health.rawValue)")
        status[service.name]?.update { $0.health = health }
    }

    private func passes(_ check: Manifest.Healthcheck, for service: Manifest.Service) async -> Bool {
        guard case .running = status[service.name]?.value.phase else { return false }
        return (try? await run(check.command, in: service.name, timeout: check.timeoutSeconds)) == 0
    }

    /// Runs a command next to a service, with the service's own rights.
    func run(_ command: [String], in name: String, timeout: Double, output: (any Writer)? = nil, asRoot: Bool = false) async throws -> Int32 {
        guard let service = services.first(where: { $0.name == name }) else { throw UserFacingError("There is no service “\(name)”.") }
        let process = try await pod.execInContainer(name, processID: UUID().uuidString) { process in
            process.arguments = command
            process.workingDirectory = service.workingDirectory
            process.user = asRoot || service.user.isEmpty ? .init() : .init(username: service.user)
            process.capabilities = .defaultOCICapabilities
            process.noNewPrivileges = service.noNewPrivileges
            process.stdout = output
            process.stderr = output
        }
        do {
            try await process.start()
            let status = try await process.wait(timeoutInSeconds: Int64(max(1, timeout.rounded(.up))))
            try? await process.delete()
            return status.exitCode
        } catch {
            try? await process.kill(.kill)
            try? await process.delete()
            throw error
        }
    }

    /// Ends a service the hard way, to test that it comes back.
    func crash(_ name: String) async throws {
        guard case .running(let pid) = status[name]?.value.phase else { throw UserFacingError("“\(name)” is not running.") }
        _ = try await run([Supervision.guestProgram, "kill", "\(pid)"], in: name, timeout: 10, asRoot: true)
    }

    // MARK: Access

    /// Opens a connection to the web page's port.
    func dial() async throws -> FileHandle {
        try await pod.dialVsock(port: Self.bridgePort)
    }

    /// Returns when the virtual machine is gone, for whatever reason.
    func waitUntilGone() async {
        _ = try? await pod.waitContainer(Self.bridge)
    }

    // MARK: Stop

    /// Stops services in reverse order, each with the time it asks for, then
    /// unmounts the document's disk and turns the machine off.
    func stop() async throws {
        for task in healthChecks.value { task.cancel() }
        // Gives space that was freed inside back to the Mac. `UnlockingAgent` does it
        // for encrypted documents.
        try? await pod.filesystemOperation(volume: Self.dataVolume, operation: .trim)
        for service in services.reversed() {
            guard (try? await pod.killContainer(service.name, signal: .term)) != nil else { continue }
            _ = try? await pod.waitContainer(service.name, timeoutInSeconds: Int64(service.stopGraceSeconds.rounded(.up)) + 5)
        }
        libraryLogs?.finish()
        _ = try? await logWriter.value?.wait(timeoutInSeconds: 5)
        try? await pod.killContainer(Self.bridge, signal: .term)
        _ = try? await pod.waitContainer(Self.bridge, timeoutInSeconds: 10)
        try await pod.stop()
    }
}
