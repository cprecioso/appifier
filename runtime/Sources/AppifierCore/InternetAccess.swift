import Containerization
import ContainerizationExtras

/// Whether services can reach the internet. This file is the only place that
/// decides it, so the way it works can be replaced.
struct InternetAccess: Sendable {
    let interfaces: [any Interface]
    let dns: DNS?
    /// The network has to exist for as long as the virtual machine uses it.
    private let network: (any Sendable)?

    /// No network card at all: services only reach each other.
    static let none = InternetAccess(interfaces: [], dns: nil, network: nil)

    /// Shares the Mac's connection. Known cost: while such a document is open,
    /// macOS itself listens on port 53 of every interface.
    static func shared() throws -> InternetAccess {
        var network = try VmnetNetwork(mode: .VMNET_SHARED_MODE)
        guard let interface = try network.createInterface("appifier") else {
            throw UserFacingError("The app could not get internet access.")
        }
        return InternetAccess(
            interfaces: [interface],
            dns: DNS(nameservers: [network.ipv4Gateway.description]),
            network: network
        )
    }
}
