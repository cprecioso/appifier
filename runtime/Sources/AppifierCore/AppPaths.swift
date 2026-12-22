import Foundation

/// Where one generated app keeps things outside its documents. Everything here
/// can be deleted while the app is closed; it is downloaded or made again.
public struct AppPaths: Sendable {
    /// Images, and scratch files of open documents.
    public let support: URL
    public let logs: URL

    public init(support: URL, logs: URL) {
        self.support = support
        self.logs = logs
    }

    public init(app: Manifest.App) {
        self.init(
            support: .applicationSupportDirectory.appending(path: app.identifier),
            logs: .libraryDirectory.appending(path: "Logs/\(app.name)")
        )
    }
}

/// The prebuilt files inside the app bundle.
public struct AppResources: Sendable {
    public let manifest: Manifest
    let kernel: URL
    let guestProgram: URL
    let blankDisk: URL

    public init(directory: URL) throws {
        manifest = try Manifest.load(from: directory.appending(path: "manifest.json"))
        kernel = directory.appending(path: "vmlinux")
        guestProgram = directory.appending(path: "appifier-guest")
        blankDisk = directory.appending(path: "blank.asif")
    }
}
