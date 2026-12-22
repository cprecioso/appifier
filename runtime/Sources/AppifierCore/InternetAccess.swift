import Containerization
import ContainerizationExtras
import Foundation
import Synchronization

/// Whether services can reach the internet. This file is the only place that
/// decides it, so the way it works can be replaced.
final class InternetAccess: Sendable {
    private final class Network: Sendable {
        let value: Mutex<VmnetNetwork>
        init(_ value: VmnetNetwork) { self.value = Mutex(value) }
    }

    /// The network has to exist for as long as the virtual machine uses it.
    private let network: Network?
    let interfaces: [any Interface]
    let dns: DNS?

    private init(network: Network?, interfaces: [any Interface], dns: DNS?) {
        self.network = network
        self.interfaces = interfaces
        self.dns = dns
    }

    /// No network card at all: services only reach each other.
    static func none() -> InternetAccess { InternetAccess(network: nil, interfaces: [], dns: nil) }

    /// Shares the Mac's connection. The virtual machine then has an address that
    /// the Mac can reach, so it needs its firewall (cmd/appifier-guest/firewall.go).
    ///
    /// Known cost: while such a document is open, macOS answers DNS on port 53.
    static func shared() throws -> InternetAccess {
        var network = try VmnetNetwork(mode: .VMNET_SHARED_MODE)
        let interface = try interface(on: &network)
        let dns = DNS(nameservers: [network.ipv4Gateway.description])
        return InternetAccess(network: Network(network), interfaces: [interface], dns: dns)
    }

    /// A card for another virtual machine on the same network. For tests.
    func neighbour() throws -> any Interface {
        guard let network else { throw UserFacingError("There is no network.") }
        return try network.value.withLock { try Self.interface(on: &$0) }
    }

    private static func interface(on network: inout VmnetNetwork) throws -> any Interface {
        guard let interface = try network.createInterface(UUID().uuidString) else {
            throw UserFacingError("The app could not get internet access.")
        }
        return interface
    }
}
