/// What the app shows and runs. The project of an app passes it in.
public struct AppConfiguration: Sendable {
    package var frontend: Frontend
    package var encryption: Encryption
    var virtualMachine: VirtualMachine
    var services: String
    package var automation: Bool

    /// - Parameters:
    ///   - services: The resource with the services. The builder makes it from the
    ///     compose file, and `Manifest` reads it.
    ///   - automation: Lets scripts control the app. Never for real data.
    public init(
        frontend: Frontend, encryption: Encryption = .never, virtualMachine: VirtualMachine = .init(), services: String = "services.json",
        automation: Bool = false
    ) {
        (self.frontend, self.encryption, self.virtualMachine) = (frontend, encryption, virtualMachine)
        (self.services, self.automation) = (services, automation)
    }

    /// The service that serves the page.
    public struct Frontend: Sendable {
        package var service: String
        package var port: Int
        /// How the page is addressed: `http://<host>`. Only the app can reach it.
        var host: String

        public init(service: String, port: Int, host: String) { (self.service, self.port, self.host) = (service, port, host) }
    }

    /// Whether new libraries are encrypted. With `optional`, people can choose.
    /// Existing ones stay as they are, and always open.
    public enum Encryption: Sendable { case never, optional, always }

    public struct VirtualMachine: Sendable {
        /// How far a flush of a service reaches: to permanent storage, or, with
        /// `fsync`, only to the drive. That is faster, but a power cut can lose data.
        public enum DiskSync: String, Sendable { case full, fsync }

        var cpus: Int
        var memoryMiB: Int
        var diskSync: DiskSync

        public init(cpus: Int = 4, memoryMiB: Int = 2048, diskSync: DiskSync = .full) {
            (self.cpus, self.memoryMiB, self.diskSync) = (cpus, memoryMiB, diskSync)
        }
    }
}
