import Containerization

/// How far a flush by a database inside the virtual machine reaches.
public enum DiskSync: String, Codable, Sendable {
    /// To the drive's permanent storage. Survives power loss.
    case full
    /// To the drive, which may keep it in its cache for a while. Survives
    /// crashes of the app and of macOS, but maybe not power loss.
    case fsync
}

/// Applies the sync mode to the document's disk.
///
/// `LinuxPod` has no setting for it, but the framework's lower layer does. The
/// pod asks this manager for its virtual machine, and this passes the request
/// on with the option added. That avoids patching the framework.
struct DiskSyncVirtualMachineManager: VirtualMachineManager {
    let base: any VirtualMachineManager
    /// Path of the disk image the mode applies to.
    let disk: String
    let mode: DiskSync

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        var found = false
        configuration.mountsByID = configuration.mountsByID.mapValues { mounts in
            mounts.map { mount in
                guard mount.source == disk, case .virtioblk(let options) = mount.runtimeOptions else { return mount }
                found = true
                return .block(
                    format: mount.type,
                    source: mount.source,
                    destination: mount.destination,
                    options: mount.options,
                    runtimeOptions: options + ["vzDiskImageSynchronizationMode=\(mode.rawValue)"]
                )
            }
        }
        // Without this, a change in the framework could silently weaken the mode.
        guard found else {
            throw UserFacingError("The library's disk could not be attached safely.", detail: "The sync mode was not applied.")
        }
        return try await base.create(config: StandardVMConfig(configuration: configuration))
    }
}
