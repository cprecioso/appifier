import Containerization
import Foundation

/// A second virtual machine on the network of an open document, for automated
/// tests of the firewall. Unlike a test script on the Mac, it needs no Local
/// Network permission to reach the document's virtual machine.
public final class NetworkNeighbour: Sendable {
    private static let container = "neighbour"
    private let pod: LinuxPod

    private init(pod: LinuxPod) { self.pod = pod }

    static func boot(resources: AppResources, guestSystem: URL, internet: InternetAccess, scratch: URL) async throws -> NetworkNeighbour {
        let root = scratch.appending(path: "neighbour.ext4")
        try ServicePod.makeToolsDisk(at: root, guestProgram: resources.guestProgram)
        let manager = VZVirtualMachineManager(
            kernel: Kernel(path: resources.kernel, platform: .linuxArm),
            initialFilesystem: .block(format: "ext4", source: guestSystem.path(percentEncoded: false), destination: "/", options: ["ro"])
        )
        let interface = try internet.neighbour()
        let pod = try LinuxPod("neighbour-pod", vmm: manager, vm: VMResources(cpus: 1, memoryInBytes: 512 << 20)) { $0.interfaces = [interface] }
        try await pod.addContainer(container, rootfs: .block(format: "ext4", source: root.path(percentEncoded: false), destination: "/")) {
            // Any program that stays; this one waits for connections that never come.
            $0.process.arguments = ["/appifier-guest", "forward", "1=127.0.0.1:1"]
        }
        try await pod.create()
        try await pod.startContainer(container)
        return NetworkNeighbour(pod: pod)
    }

    /// Returns "connected", or why not.
    public func connect(to address: String) async throws -> String {
        let output = Observed("")
        let process = try await pod.execInContainer(Self.container, processID: UUID().uuidString) { process in
            process.arguments = ["/appifier-guest", "dial", address]
            process.stderr = LineWriter { line in output.update { $0 += line } }
        }
        try await process.start()
        let status = try await process.wait(timeoutInSeconds: 15)
        try? await process.delete()
        return status.exitCode == 0 ? "connected" : output.value
    }

    public func stop() async { try? await pod.stop() }
}
