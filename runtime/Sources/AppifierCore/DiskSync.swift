import Containerization
import ContainerizationExtras
import Foundation
import Virtualization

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
    /// Attached disks, by the path of the empty file that stands in for each. They
    /// always flush to permanent storage, because the only other choice is never.
    var devices: [String: (disk: FileHandle, isDisposable: Bool)] = [:]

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
        if !devices.isEmpty { configuration.extensions.append(Devices(devices: devices)) }
        return try await base.create(config: StandardVMConfig(configuration: configuration))
    }

    private struct Devices: VZInstanceExtension {
        let devices: [String: (disk: FileHandle, isDisposable: Bool)]

        func configureVZ(
            _ config: inout VZVirtualMachineConfiguration, allocator: any AddressAllocator<Character>, storageDeviceCount: Int,
            mountsByID: [String: [Containerization.Mount]]
        ) throws {
            var missing = devices
            config.storageDevices = try config.storageDevices.map { storage in
                guard let file = storage.attachment as? VZDiskImageStorageDeviceAttachment,
                    let device = missing.removeValue(forKey: file.url.path(percentEncoded: false))
                else { return storage }
                return VZVirtioBlockDeviceConfiguration(
                    attachment: try VZDiskBlockDeviceStorageDeviceAttachment(
                        fileHandle: device.disk, readOnly: false, synchronizationMode: device.isDisposable ? .none : .full))
            }
            guard missing.isEmpty else { throw UserFacingError("The library's disk could not be attached.") }
        }
    }
}
