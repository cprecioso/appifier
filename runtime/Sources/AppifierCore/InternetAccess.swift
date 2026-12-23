import Containerization
import ContainerizationExtras
import Foundation
import Synchronization

/// The connection of a virtual machine to the internet, shared with the Mac.
///
/// The virtual machine has an address that the Mac can reach, so it needs its
/// firewall (cmd/appifier-guest/firewall.go). A known cost is that macOS listens
/// on port 53 while such a network exists, to answer the services' DNS queries.
final class InternetAccess: Sendable {
    /// The network has to exist for as long as the virtual machine uses it.
    private let network: Mutex<VmnetNetwork>
    let interfaces: [any Interface]
    let dns: DNS

    init() throws {
        var network = try Self.network()
        interfaces = [try Self.interface(on: &network)]
        dns = DNS(nameservers: [network.ipv4Gateway.description])
        self.network = Mutex(network)
    }

    /// macOS picks from about 60 subnets, and does not take back those of apps that
    /// crashed until it restarts. When it has none left, this picks one elsewhere.
    /// macOS refuses those that the Mac is already using.
    private static func network() throws -> VmnetNetwork {
        do {
            return try VmnetNetwork(mode: .VMNET_SHARED_MODE)
        } catch {
            for _ in 0..<10 {
                let address = try IPv4Address("10.\(Int.random(in: 64..<256)).\(Int.random(in: 0..<256)).0")
                if let network = try? VmnetNetwork(mode: .VMNET_SHARED_MODE, subnet: CIDRv4(address, prefix: .ipv4(24)!)) { return network }
            }
            throw error
        }
    }

    /// A card for another virtual machine on the same network. For tests.
    func neighbour() throws -> any Interface { try network.withLock { try Self.interface(on: &$0) } }

    private static func interface(on network: inout VmnetNetwork) throws -> any Interface {
        guard let interface = try network.createInterface(UUID().uuidString) else {
            throw UserFacingError("The app could not set up its network.")
        }
        return interface
    }
}
