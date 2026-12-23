import Foundation
import WebKit

/// How the web view gets to the page inside the virtual machine.
///
/// Everything about that choice is behind this protocol, so another way in can
/// replace the one in LoopbackProxy.swift without touching the rest of the app.
package protocol FrontendTransport: Sendable {
    /// The address of the page.
    var url: URL { get }
    /// Makes a web view that uses this store go through the transport. Has to
    /// happen before the first load.
    @MainActor func configure(_ store: WKWebsiteDataStore)
    func stop() async
}

/// Opens a new connection to the page's port in the virtual machine.
package typealias FrontendDialer = @Sendable () async throws -> FileHandle
