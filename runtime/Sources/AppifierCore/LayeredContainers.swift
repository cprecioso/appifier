import Containerization
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import Synchronization

/// Keeps what containers of an encrypted document change off the Mac's own disk.
///
/// `LinuxPod` mounts the root of every container from a copy on the Mac, which anyone
/// could read. It does that through the machine's agent, so wrapping that agent is
/// enough to put an encrypted scratch disk on top, and the framework stays unpatched.
struct LayeringVirtualMachineManager: VirtualMachineManager {
    static let dataVolume = "data"
    static let scratchVolume = "scratch"
    /// Where `LinuxPod` mounts a volume.
    static func path(of volume: String) -> String { "/run/volumes/\(volume)" }

    let base: any VirtualMachineManager

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        guard let machine = try await base.create(config: config) as? VZVirtualMachineInstance else {
            throw UserFacingError("The library could not be opened.", detail: "Unexpected type of virtual machine.")
        }
        return LayeringVirtualMachine(base: machine)
    }
}

final class LayeringVirtualMachine: VirtualMachineInstance {
    private let base: VZVirtualMachineInstance
    /// Mounts that have to wait for the scratch disk.
    private let waiting = Mutex<[ContainerizationOCI.Mount]>([])

    init(base: VZVirtualMachineInstance) { self.base = base }

    func dialAgent() async throws -> LayeringAgent { LayeringAgent(base: try await base.dialAgent(), machine: self) }

    var state: VirtualMachineInstanceState { base.state }
    var mounts: [String: [AttachedFilesystem]] { base.mounts }
    func dial(_ port: UInt32) async throws -> FileHandle { try await base.dial(port) }
    func listen(_ port: UInt32) throws -> VsockListener { try base.listen(port) }
    func start() async throws { try await base.start() }
    func stop() async throws { try await base.stop() }

    fileprivate func mount(_ mount: ContainerizationOCI.Mount, agent: Vminitd) async throws {
        switch mount.destination {
        case LayeringVirtualMachineManager.path(of: LayeringVirtualMachineManager.dataVolume):
            do {
                try await agent.mount(mount)
            } catch {
                throw UserFacingError("The data in this library is damaged.", detail: "Restore the library from a backup.\n\n\(error)")
            }
        case LayeringVirtualMachineManager.path(of: LayeringVirtualMachineManager.scratchVolume):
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
        let scratch = "\(LayeringVirtualMachineManager.path(of: LayeringVirtualMachineManager.scratchVolume))/\(name)"
        let (lower, upper, work) = ("/run/lower/\(name)", "\(scratch)/upper", "\(scratch)/work")
        var image = root
        image.destination = lower
        image.options = ["ro"]
        try await agent.mount(image)
        for directory in [upper, work, root.destination] { try await agent.mkdir(path: directory, all: true, perms: 0o755) }
        try await agent.mount(
            .init(type: "overlay", source: "overlay", destination: root.destination, options: ["lowerdir=\(lower)", "upperdir=\(upper)", "workdir=\(work)"]))
    }
}

/// Passes everything on to the framework's agent, except for mounts.
struct LayeringAgent: VirtualMachineAgent {
    let base: Vminitd
    let machine: LayeringVirtualMachine

    func mount(_ mount: ContainerizationOCI.Mount) async throws { try await machine.mount(mount, agent: base) }

    func umount(path: String, flags: Int32) async throws {
        if path == LayeringVirtualMachineManager.path(of: LayeringVirtualMachineManager.dataVolume) {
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
