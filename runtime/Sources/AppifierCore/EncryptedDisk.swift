import Containerization
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import CryptoKit
import Foundation
import Synchronization

/// Unlocks the disk of an encrypted document inside the virtual machine.
///
/// The Mac only ever sees the encrypted disk. `LinuxPod` mounts disks through the
/// machine's agent, so wrapping that agent is enough to unlock them first, and the
/// framework stays unpatched. cmd/appifier-guest/disk.go is the other half.
struct EncryptedDisk: Sendable {
    enum Action: String { case open, format, scratch }

    static let toolsVolume = "tools"
    static let dataVolume = "data"
    static let scratchVolume = "scratch"
    /// Takes no space until it is used, and is deleted when the document closes.
    static let scratchSize: off_t = 64 << 30

    let key: SymmetricKey
    /// New disks are formatted. Existing ones never are, whatever is wrong with them.
    var isNew = false

    /// Where `LinuxPod` mounts a volume.
    static func path(of volume: String) -> String { "/run/volumes/\(volume)" }

    /// Makes the file system of a new document.
    static func format(_ disk: URL, key: SymmetricKey, resources: AppResources, guestSystem: URL, scratch: URL) async throws {
        let tools = scratch.appending(path: "tools.ext4")
        try ServicePod.makeToolsDisk(at: tools, resources: resources)
        let path = disk.path(percentEncoded: false)
        let manager = DiskSyncVirtualMachineManager(
            base: UnlockingVirtualMachineManager(base: ServicePod.manager(resources: resources, guestSystem: guestSystem), disk: .init(key: key, isNew: true)),
            modes: [path: DiskSync.full.rawValue])
        let pod = try LinuxPod("appifier-format", vmm: manager, vm: VMResources(cpus: 1, memoryInBytes: 512 << 20)) { pod in
            pod.volumes = [
                .init(name: toolsVolume, source: .diskImage(path: tools, readOnly: true), format: "ext4"),
                .init(name: dataVolume, source: .diskImage(path: disk), format: "ext4"),
            ]
        }
        try await pod.create()
        try await pod.stop()
    }
}

struct UnlockingVirtualMachineManager: VirtualMachineManager {
    let base: any VirtualMachineManager
    let disk: EncryptedDisk

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        guard let machine = try await base.create(config: config) as? VZVirtualMachineInstance else {
            throw UserFacingError("The library could not be unlocked.", detail: "Unexpected type of virtual machine.")
        }
        return UnlockingVirtualMachine(base: machine, disk: disk)
    }
}

final class UnlockingVirtualMachine: VirtualMachineInstance {
    private let base: VZVirtualMachineInstance
    private let disk: EncryptedDisk
    /// Mounts that have to wait for the scratch disk.
    private let waiting = Mutex<[ContainerizationOCI.Mount]>([])

    init(base: VZVirtualMachineInstance, disk: EncryptedDisk) {
        self.base = base
        self.disk = disk
    }

    func dialAgent() async throws -> UnlockingAgent { UnlockingAgent(base: try await base.dialAgent(), machine: self) }

    var state: VirtualMachineInstanceState { base.state }
    var mounts: [String: [AttachedFilesystem]] { base.mounts }
    func dial(_ port: UInt32) async throws -> FileHandle { try await base.dial(port) }
    func listen(_ port: UInt32) throws -> VsockListener { try base.listen(port) }
    func start() async throws { try await base.start() }
    func stop() async throws { try await base.stop() }

    // MARK: Mounting

    fileprivate func mount(_ mount: ContainerizationOCI.Mount, agent: Vminitd) async throws {
        var mount = mount
        switch mount.destination {
        case EncryptedDisk.path(of: EncryptedDisk.dataVolume):
            mount.source = try await unlock(mount.source, disk.isNew ? .format : .open, port: 5001, agent)
            // Otherwise ext4 fills its unused tables with encrypted zeros: 4 GiB for 256.
            mount.options.append("noinit_itable")
            do {
                try await agent.mount(mount)
            } catch {
                throw UserFacingError("The data in this library is damaged.", detail: "Restore the library from a backup.\n\n\(error)")
            }
        case EncryptedDisk.path(of: EncryptedDisk.scratchVolume):
            mount.source = try await unlock(mount.source, .scratch, port: 5002, agent)
            mount.options.append("noinit_itable")
            try await agent.mount(mount)
            for root in waiting.withLock({ $0 }) { try await mountLayered(root, agent) }
        case let path where path.hasPrefix("/run/container/") && path.hasSuffix("/rootfs"):
            // `LinuxPod` mounts these before any volume.
            waiting.withLock { $0.append(mount) }
        default:
            try await agent.mount(mount)
        }
    }

    /// Mounts the root of a container read-only, and puts what the container changes
    /// on the scratch disk. Otherwise it would be readable on the Mac.
    private func mountLayered(_ root: ContainerizationOCI.Mount, _ agent: Vminitd) async throws {
        let name = root.destination.split(separator: "/")[2]  // /run/container/<name>/rootfs
        let scratch = "\(EncryptedDisk.path(of: EncryptedDisk.scratchVolume))/\(name)"
        let (lower, upper, work) = ("/run/lower/\(name)", "\(scratch)/upper", "\(scratch)/work")
        var image = root
        image.destination = lower
        image.options = ["ro"]
        try await agent.mount(image)
        for directory in [upper, work, root.destination] { try await agent.mkdir(path: directory, all: true, perms: 0o755) }
        try await agent.mount(
            .init(type: "overlay", source: "overlay", destination: root.destination, options: ["lowerdir=\(lower)", "upperdir=\(upper)", "workdir=\(work)"]))
    }

    // MARK: Unlocking

    /// Returns the device to mount instead of `device`.
    private func unlock(_ device: String, _ action: EncryptedDisk.Action, port: UInt32, _ agent: Vminitd) async throws -> String {
        // Runs in the machine's root, outside any container.
        let id = "disk-\(action.rawValue)"
        var process = ContainerizationOCI.Process()
        process.args = ["\(EncryptedDisk.path(of: EncryptedDisk.toolsVolume))/appifier-guest", "disk", action.rawValue, "\(port)", device]
        process.cwd = "/"
        let needed = ["CAP_SYS_ADMIN", "CAP_IPC_LOCK", "CAP_DAC_OVERRIDE", "CAP_SYS_RESOURCE", "CAP_MKNOD"]
        process.capabilities = .init(bounding: needed, effective: needed, permitted: needed)
        try await agent.createProcess(
            id: id, containerID: nil, stdinPort: nil, stdoutPort: nil, stderrPort: nil, ociRuntimePath: nil,
            configuration: Spec(process: process), options: nil)
        _ = try await agent.startProcess(id: id, containerID: nil)

        let connection = try await dialWhenReady(port)
        defer { try? connection.close() }
        if action != .scratch {
            try disk.key.withUnsafeBytes { bytes in
                guard write(connection.fileDescriptor, bytes.baseAddress, bytes.count) == bytes.count else { throw POSIXError.current }
            }
        }
        let answer = try await Task.detached { String(decoding: try connection.readToEnd() ?? Data(), as: UTF8.self) }.value
        _ = try? await agent.waitProcess(id: id, containerID: nil, timeoutInSeconds: 5)
        try? await agent.deleteProcess(id: id, containerID: nil)
        guard answer.hasPrefix("/dev/") else { throw UserFacingError("The library could not be unlocked.", detail: answer) }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The program needs a few milliseconds before it listens.
    private func dialWhenReady(_ port: UInt32) async throws -> FileHandle {
        for _ in 0..<400 {
            if let connection = try? await base.dial(port) { return connection }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try await base.dial(port)
    }
}

/// Passes everything on to the framework's agent, except for mounts.
struct UnlockingAgent: VirtualMachineAgent {
    let base: Vminitd
    let machine: UnlockingVirtualMachine

    func mount(_ mount: ContainerizationOCI.Mount) async throws { try await machine.mount(mount, agent: base) }

    func umount(path: String, flags: Int32) async throws {
        if path == EncryptedDisk.path(of: EncryptedDisk.dataVolume) {
            // Gives space that was freed inside back to the Mac. `LinuxPod` can only do
            // that with the framework's own agent.
            try? await base.sync()
            try? await base.filesystemOperation(operation: .trim, path: path, containerID: nil)
        }
        try await base.umount(path: path, flags: flags)
    }

    func standardSetup() async throws { try await base.standardSetup() }
    func close() async throws { try await base.close() }
    func filesystemOperation(operation: FilesystemOperation, path: String, containerID: String?) async throws {
        try await base.filesystemOperation(operation: operation, path: path, containerID: containerID)
    }
    func getenv(key: String) async throws -> String { try await base.getenv(key: key) }
    func setenv(key: String, value: String) async throws { try await base.setenv(key: key, value: value) }
    func mkdir(path: String, all: Bool, perms: UInt32) async throws { try await base.mkdir(path: path, all: all, perms: perms) }
    func kill(pid: Int32, signal: Int32) async throws -> Int32 { try await base.kill(pid: pid, signal: signal) }
    func sync() async throws { try await base.sync() }
    func writeFile(path: String, data: Data, flags: WriteFileFlags, mode: UInt32) async throws {
        try await base.writeFile(path: path, data: data, flags: flags, mode: mode)
    }
    func createProcess(
        id: String, containerID: String?, stdinPort: UInt32?, stdoutPort: UInt32?, stderrPort: UInt32?, ociRuntimePath: String?,
        configuration: Spec, options: Data?
    ) async throws {
        try await base.createProcess(
            id: id, containerID: containerID, stdinPort: stdinPort, stdoutPort: stdoutPort, stderrPort: stderrPort,
            ociRuntimePath: ociRuntimePath, configuration: configuration, options: options)
    }
    func startProcess(id: String, containerID: String?) async throws -> Int32 { try await base.startProcess(id: id, containerID: containerID) }
    func signalProcess(id: String, containerID: String?, signal: Int32) async throws {
        try await base.signalProcess(id: id, containerID: containerID, signal: signal)
    }
    func resizeProcess(id: String, containerID: String?, columns: UInt32, rows: UInt32) async throws {
        try await base.resizeProcess(id: id, containerID: containerID, columns: columns, rows: rows)
    }
    func waitProcess(id: String, containerID: String?, timeoutInSeconds: Int64?) async throws -> ExitStatus {
        try await base.waitProcess(id: id, containerID: containerID, timeoutInSeconds: timeoutInSeconds)
    }
    func deleteProcess(id: String, containerID: String?) async throws { try await base.deleteProcess(id: id, containerID: containerID) }
    func closeProcessStdin(id: String, containerID: String?) async throws { try await base.closeProcessStdin(id: id, containerID: containerID) }
    func up(name: String, mtu: UInt32?) async throws { try await base.up(name: name, mtu: mtu) }
    func down(name: String) async throws { try await base.down(name: name) }
    func addressAdd(name: String, address: InterfaceAddress) async throws { try await base.addressAdd(name: name, address: address) }
    func routeAddLink(name: String, route: LinkRoute) async throws { try await base.routeAddLink(name: name, route: route) }
    func routeAddDefault(name: String, route: DefaultRoute) async throws { try await base.routeAddDefault(name: name, route: route) }
    func configureDNS(config: DNS, location: String) async throws { try await base.configureDNS(config: config, location: location) }
    func configureHosts(config: Hosts, location: String) async throws { try await base.configureHosts(config: config, location: location) }
    func containerStatistics(containerIDs: [String], categories: StatCategory) async throws -> [ContainerStatistics] {
        try await base.containerStatistics(containerIDs: containerIDs, categories: categories)
    }
}
