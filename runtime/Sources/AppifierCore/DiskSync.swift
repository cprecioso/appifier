import Containerization

/// How far a flush by a database inside the virtual machine reaches.
package enum DiskSync: String, Codable, Sendable {
    /// To the drive's permanent storage. Survives power loss.
    case full
    /// To the drive, which may keep it in its cache for a while. Survives
    /// crashes of the app and of macOS, but maybe not power loss.
    case fsync
}

/// Applies sync modes to the disks of a virtual machine.
///
/// `LinuxPod` has no setting for it, but the framework's lower layer does. The
/// pod asks this manager for its virtual machine, and this passes the request
/// on with the option added. That avoids patching the framework.
struct DiskSyncVirtualMachineManager: VirtualMachineManager {
    let base: any VirtualMachineManager
    /// By the path of the disk image. "none" is for disks that nobody needs again.
    let modes: [String: String]

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        var found = Set<String>()
        configuration.mountsByID = configuration.mountsByID.mapValues { mounts in
            mounts.map { mount in
                guard let mode = modes[mount.source], case .virtioblk(let options) = mount.runtimeOptions else { return mount }
                found.insert(mount.source)
                return .block(
                    format: mount.type,
                    source: mount.source,
                    destination: mount.destination,
                    options: mount.options,
                    runtimeOptions: options + ["vzDiskImageSynchronizationMode=\(mode)"]
                )
            }
        }
        // Without this, a change in the framework could silently weaken the mode.
        guard found.count == modes.count else {
            throw UserFacingError("The library's disk could not be attached safely.", detail: "The sync mode was not applied.")
        }
        return try await base.create(config: StandardVMConfig(configuration: configuration))
    }
}
